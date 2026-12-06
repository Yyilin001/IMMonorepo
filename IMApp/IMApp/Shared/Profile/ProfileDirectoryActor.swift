import Foundation
import IMClientKit
import IMCore
import SwiftUI

/// 展示资料的授权上下文。同一用户在不同上下文中的备注、群昵称和授权结果不同。
enum ProfileAudience: Hashable, Sendable {
    case selfProfile
    case contact
    case directPeer
    case room(RoomID)
    case joinReview(RoomID)
}

/// 列表创建时批量解析的展示目标。
enum ProfileSubject: Hashable, Sendable {
    case user(UserID, ProfileAudience)
    case group(RoomID)
}

/// 列表项直接持有的展示快照；视图不再按行发起资料请求。
struct ProfileDisplay: Sendable {
    let id = UUID()
    let name: String?
    let handle: String?
    let identity: PublicIdentity?
    let avatar: ResourceKey?
    let expiresAt: ContinuousClock.Instant?
}

struct ProfileDirectoryUpdate: Sendable {
    let displays: [ProfileSubject: ProfileDisplay]
    let removed: Set<ProfileSubject>
}

struct ProfileDirectorySubscription: Sendable {
    let id: UUID
    let updates: AsyncStream<ProfileDirectoryUpdate>
}

/// 账号内唯一的头像/昵称目录。
///
/// 列表在创建或刷新时一次性提交全部目标；actor 负责授权、批量读取、
/// 头像下载与缓存，视图只读取返回值。授权过期后下一次解析会重新读取。
actor ProfileDirectoryActor {
    private let profiles: ProfilePresentationRepository
    private let groups: GroupAvatarPresentationRepository

    private var userActivation: ProfilePageActivation?
    private var groupActivations: [RoomID: GroupAvatarActivation] = [:]
    private var cache: [ProfileSubject: ProfileDisplay] = [:]
    private var inFlight: [ProfileSubject: Task<ProfileDisplay?, Never>] = [:]
    private struct Subscriber {
        let subjects: Set<ProfileSubject>
        let continuation: AsyncStream<ProfileDirectoryUpdate>.Continuation
    }
    private var subscribers: [UUID: Subscriber] = [:]
    private var invalidationTasks: [UUID: Task<Void, Never>] = [:]
    private var isClosed = false

    init(profiles: ProfilePresentationRepository,
         groups: GroupAvatarPresentationRepository) {
        self.profiles = profiles
        self.groups = groups
    }

    func resolve(_ subjects: Set<ProfileSubject>) async -> [ProfileSubject: ProfileDisplay] {
        guard !isClosed, !subjects.isEmpty else { return [:] }
        var result: [ProfileSubject: ProfileDisplay] = [:]
        await withTaskGroup(of: (ProfileSubject, ProfileDisplay?).self) { group in
            for subject in subjects {
                if let cached = cache[subject], cached.expiresAt.map({ $0 > .now }) ?? false {
                    result[subject] = cached
                    continue
                }
                if let task = inFlight[subject] {
                    group.addTask { (subject, await task.value) }
                    continue
                }
                let task = Task<ProfileDisplay?, Never> { [weak self] in
                    guard let self else { return nil }
                    return await self.load(subject)
                }
                inFlight[subject] = task
                group.addTask { (subject, await task.value) }
            }
            for await (subject, display) in group {
                inFlight[subject] = nil
                guard !isClosed else { continue }
                if let display {
                    cache[subject] = display
                    result[subject] = display
                }
            }
        }
        return result
    }

    func subscribe(to subjects: Set<ProfileSubject>) -> ProfileDirectorySubscription {
        let id = UUID()
        let channel = AsyncStream<ProfileDirectoryUpdate>.makeStream(bufferingPolicy: .bufferingNewest(8))
        if isClosed {
            channel.continuation.finish()
        } else {
            subscribers[id] = .init(subjects: subjects, continuation: channel.continuation)
            channel.continuation.onTermination = { [weak self] _ in
                Task { await self?.unsubscribe(id) }
            }
        }
        return .init(id: id, updates: channel.stream)
    }

    func unsubscribe(_ id: UUID) {
        subscribers.removeValue(forKey: id)?.continuation.finish()
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        for subscriber in subscribers.values { subscriber.continuation.finish() }
        subscribers.removeAll()
        for task in invalidationTasks.values { task.cancel() }
        invalidationTasks.removeAll()
        if let userActivation { await profiles.deactivate(userActivation) }
        for token in groupActivations.values { await groups.deactivate(token) }
        userActivation = nil
        groupActivations.removeAll()
        cache.removeAll()
        inFlight.removeAll()
    }

    private func load(_ subject: ProfileSubject) async -> ProfileDisplay? {
        switch subject {
        case .user(let userID, let audience):
            return await loadUser(userID, audience: audience)
        case .group(let roomID):
            return await loadGroup(roomID)
        }
    }

    private func loadUser(_ userID: UserID, audience: ProfileAudience) async -> ProfileDisplay? {
        guard let activation = await profileActivation() else { return nil }
        let key = ProfileViewLookupKey(userID: userID, context: context(for: audience))
        guard let presentation = try? await profiles.presentation(for: key, activation: activation) else { return nil }
        let resolved = ProfileResolver.resolve(
            userID: userID,
            profile: presentation.view,
            alias: presentation.contactAlias,
            groupMember: presentation.groupMember,
            surface: surface(for: audience)
        )
        let deadline = await profiles.cachedSnapshot(for: key, activation: activation)?.deadline
        let avatar = presentation.view.avatar.map {
            ResourceKey(home: .account(userID), mediaID: $0.mediaID)
        }
        return .init(
            name: resolved.displayName,
            handle: presentation.view.publicIdentity?.handle.description,
            identity: presentation.view.publicIdentity,
            avatar: avatar,
            expiresAt: deadline
        )
    }

    private func loadGroup(_ roomID: RoomID) async -> ProfileDisplay? {
        guard let token = try? await groupActivation(roomID) else { return nil }
        let presentation = try? await groups.presentation(for: token)
        let deadline = try? await groups.authorizationDeadline(for: token)
        let avatar = presentation?.state.mediaID.map {
            ResourceKey(home: .room(roomID), mediaID: $0)
        }
        return .init(name: nil, handle: nil, identity: nil, avatar: avatar, expiresAt: deadline)
    }

    private func startProfileInvalidation(_ activation: ProfilePageActivation) async {
        guard let stream = try? await profiles.invalidations(for: activation) else { return }
        let id = UUID()
        invalidationTasks[id] = Task { [weak self] in
            for await _ in stream {
                guard !Task.isCancelled, let self else { return }
                if await self.isClosed { return }
                await self.invalidateUserSubjects()
            }
        }
    }

    private func startGroupInvalidation(roomID: RoomID, token: GroupAvatarActivation) async {
        guard let stream = try? await groups.invalidations(for: token) else { return }
        let id = UUID()
        invalidationTasks[id] = Task { [weak self] in
            for await _ in stream {
                guard !Task.isCancelled, let self else { return }
                if await self.isClosed { return }
                await self.invalidateGroup(roomID)
            }
        }
    }

    private func invalidateUserSubjects() async {
        let subjects = subscriberSubjects.filter { if case .user = $0 { true } else { false } }
        guard !subjects.isEmpty else { return }
        for subject in subjects { cache.removeValue(forKey: subject) }
        await reloadAndBroadcast(subjects)
    }

    private func invalidateGroup(_ roomID: RoomID) async {
        let subject = ProfileSubject.group(roomID)
        cache.removeValue(forKey: subject)
        await reloadAndBroadcast([subject])
    }

    private var subscriberSubjects: Set<ProfileSubject> {
        subscribers.values.reduce(into: Set<ProfileSubject>()) { $0.formUnion($1.subjects) }
    }

    private func reloadAndBroadcast(_ subjects: Set<ProfileSubject>) async {
        var displays: [ProfileSubject: ProfileDisplay] = [:]
        for subject in subjects {
            if let display = await load(subject) {
                cache[subject] = display
                displays[subject] = display
            }
        }
        guard !isClosed else { return }
        let removed = subjects.subtracting(displays.keys)
        for subscriber in subscribers.values {
            let relevant = displays.filter { subscriber.subjects.contains($0.key) }
            let missing = removed.intersection(subscriber.subjects)
            guard !relevant.isEmpty || !missing.isEmpty else { continue }
            subscriber.continuation.yield(.init(displays: relevant, removed: missing))
        }
    }

    private func profileActivation() async -> ProfilePageActivation? {
        if let userActivation { return userActivation }
        guard !isClosed else { return nil }
        let activation = await profiles.activate()
        userActivation = activation
        await startProfileInvalidation(activation)
        return activation
    }

    private func groupActivation(_ roomID: RoomID) async throws -> GroupAvatarActivation {
        if let token = groupActivations[roomID] { return token }
        guard !isClosed else { throw GroupAvatarPresentationError.inactive }
        let token = try await groups.activate(roomID: roomID)
        groupActivations[roomID] = token
        await startGroupInvalidation(roomID: roomID, token: token)
        return token
    }

    private func context(for audience: ProfileAudience) -> ProfileViewContext {
        switch audience {
        case .selfProfile, .contact: .relationship
        case .directPeer: .directConversation
        case .room(let roomID): .room(roomID)
        case .joinReview(let roomID): .groupJoinReview(roomID)
        }
    }

    private func surface(for audience: ProfileAudience) -> ProfileDisplaySurface {
        switch audience {
        case .selfProfile, .contact, .directPeer: .directConversation
        case .room: .groupMemberList(allowsPrivateAlias: true)
        case .joinReview: .groupMemberList(allowsPrivateAlias: false)
        }
    }
}


private struct ProfileDirectoryEnvironmentKey: EnvironmentKey {
    static let defaultValue: ProfileDirectoryActor? = nil
}
extension EnvironmentValues {
    var profileDirectory: ProfileDirectoryActor? {
        get { self[ProfileDirectoryEnvironmentKey.self] }
        set { self[ProfileDirectoryEnvironmentKey.self] = newValue }
    }
}
