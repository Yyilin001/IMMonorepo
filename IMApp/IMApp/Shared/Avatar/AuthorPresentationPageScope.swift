import Foundation
import Observation
import SwiftUI
import IMClientKit
import IMCore

/// Each page owns authority; visible rows only borrow interests. A complete
/// per-key revision snapshot survives coalesced repository notifications.
@MainActor @Observable
final class AuthorPresentationPageScope {
    enum Context: Hashable {
        case group(RoomID)
        case direct(roomID: RoomID, actorUserID: UserID, peerUserID: UserID)
        /// A selector contributes complete keys without a room-message subscription.
        case list(UUID)

        func key(for userID: UserID) -> ProfileViewLookupKey? {
            switch self {
            case .group(let roomID):
                return .init(userID: userID, context: .room(roomID))
            case .direct(let roomID, let actorUserID, let peerUserID):
                guard userID == actorUserID || userID == peerUserID else { return nil }
                return .init(userID: userID, context: .room(roomID))
            case .list: return nil
            }
        }

        func accepts(_ key: ProfileViewLookupKey) -> Bool {
            if case .list = self { return true }
            return self.key(for: key.userID) == key
        }

        var authorRoomID: RoomID? {
            switch self {
            case .group(let roomID), .direct(let roomID, _, _): roomID
            case .list: nil
            }
        }
    }

    let context: Context
    let directoryID = UUID()
    private(set) var activation: ProfilePageActivation?
    @ObservationIgnored private var revisions: [ProfileViewLookupKey: UUID] = [:]
    @ObservationIgnored private weak var owner: AvatarPipeline?
    private var runID: UUID?
    private struct SnapshotKey: Hashable {
        let profile: ProfileViewLookupKey
        let pixels: Int?

        init(profile: ProfileViewLookupKey, pixels: Int?) {
            self.profile = profile
            // 列表、标题和气泡共用同一缩略图，覆盖 3x 下的常用尺寸。
            self.pixels = pixels.map { max(192, $0) }
        }
    }
    // SDK 可能在登记返回主线程之前就收回缓存额度。
    @MainActor private final class Admission { var evicted = false }
    private struct CachedSnapshot {
        let admission: Admission
        let value: AvatarPipeline.Snapshot
        let revision: UUID?
        let interest: ProfileVisibleInterest
    }
    @ObservationIgnored private var snapshots: [SnapshotKey: CachedSnapshot] = [:]

    init(context: Context) { self.context = context }
    func accepts(_ key: ProfileViewLookupKey) -> Bool { context.accepts(key) }
    func revision(for key: ProfileViewLookupKey) -> UUID? { revisions[key] }
    let groupDirectory = GroupAvatarDirectory()

    func hide() {
        activation = nil
        revisions = [:]
        snapshots = [:]
        owner?.users.invalidate(scope: directoryID)
        groupDirectory.clear()
    }

    /// Synchronous reuse is restricted to this active page and the original
    /// authorization deadline. It never persists a private name or extends a lease.
    func cachedSnapshot(key: ProfileViewLookupKey, pixels: Int?, pipeline: AvatarPipeline) -> AvatarPipeline.Snapshot? {
        guard owner === pipeline, activation != nil, accepts(key), !pipeline.isClosed,
              let cached = snapshots[SnapshotKey(profile: key, pixels: pixels)],
              cached.revision == revisions[key],
              cached.value.deadline > .now else { return nil }
        return cached.value
    }

    func initialSnapshot(key: ProfileViewLookupKey, pixels: Int?, pipeline: AvatarPipeline) -> AvatarPipeline.Snapshot? {
        // 标题和消息行可能先后出现。只在同一完整资料键内复用有效图片。
        let thumbnail = cachedSnapshot(key: key, pixels: 192, pipeline: pipeline)
        if pixels == nil, thumbnail?.image != nil { return thumbnail }
        return cachedSnapshot(key: key, pixels: pixels, pipeline: pipeline)
            ?? thumbnail ?? cachedSnapshot(key: key, pixels: nil, pipeline: pipeline)
    }

    func run(pipeline: AvatarPipeline, useAuthorStream: Bool = true) async {
        let id = UUID(); runID = id
        let authors = useAuthorStream ? pipeline.authors : nil
        let active = await pipeline.profiles.activateVisiblePage(delivery: authors == nil ? .http : .authorStream)
        do {
            try Task.checkCancellation()
            let updates = try await pipeline.profiles.invalidations(for: active)
            guard runID == id, !Task.isCancelled else { throw CancellationError() }
            owner = pipeline
            activation = active; revisions = [:]; snapshots = [:]
            await withTaskGroup(of: Void.self) { group in
                if let authors {
                    let roomID = context.authorRoomID
                    group.addTask { try? await authors.run(messageRoomID: roomID, activation: active) }
                }
                for await _ in updates {
                    if Task.isCancelled || runID != id { break }
                    guard let next = try? await pipeline.profiles.invalidationRevisions(for: active),
                          !Task.isCancelled, runID == id, activation == active else { break }
                    // Retained snapshots observe revocations while admitted.
                    // Their bounded cache interests yield to actual visible rows.
                    let previous = revisions
                    revisions = next
                    let obsolete = snapshots.filter { next[$0.key.profile] != $0.value.revision }
                    for key in obsolete.keys { snapshots.removeValue(forKey: key) }
                    pipeline.users.invalidate(scope: directoryID) { previous[$0] != next[$0] }
                    for entry in obsolete.values {
                        await pipeline.profiles.releaseVisibleInterest(entry.interest)
                    }
                }
                group.cancelAll()
            }
        } catch { }
        if runID == id { hide(); runID = nil }
        await pipeline.profiles.deactivate(active)
    }

    func retain(_ key: ProfileViewLookupKey, pipeline: AvatarPipeline) async throws -> (ProfilePageActivation, ProfileVisibleInterest) {
        try Task.checkCancellation()
        guard accepts(key), let activation, let runID else { throw ProfilePresentationError.inactive }
        let interest = try await pipeline.profiles.retainVisibleInterest(for: key, activation: activation)
        guard self.activation == activation, self.runID == runID, !Task.isCancelled else {
            await pipeline.profiles.releaseVisibleInterest(interest)
            throw ProfilePresentationError.inactive
        }
        return (activation, interest)
    }

    func snapshot(key: ProfileViewLookupKey, activation: ProfilePageActivation,
                  pipeline: AvatarPipeline, pixels: Int?) async throws -> AvatarPipeline.Snapshot? {
        guard accepts(key), self.activation == activation, let runID else { throw ProfilePresentationError.inactive }
        // 仅剩标题可见时不下载图片，也不把已授权的缩略图替换成空值。
        if pixels == nil, let current = cachedSnapshot(key: key, pixels: 192, pipeline: pipeline),
           current.image != nil { return current }
        if let current = cachedSnapshot(key: key, pixels: pixels, pipeline: pipeline),
           current.avatarRetryAt == nil { return current }
        let revision = revisions[key]
        let cacheKey = SnapshotKey(profile: key, pixels: pixels)
        let value = try await pipeline.snapshot(key: key, activation: activation, pixels: cacheKey.pixels)
        guard self.activation == activation, self.runID == runID, revisions[key] == revision else { return nil }
        if let value {
            let cachedInterest: ProfileVisibleInterest?
            let admission = Admission()
            do {
                cachedInterest = try await pipeline.profiles.retainCachedVisibleInterest(for: key, activation: activation) { [weak self] in
                    Task { @MainActor in
                        admission.evicted = true
                        guard let self, self.snapshots[cacheKey]?.admission === admission else { return }
                        self.snapshots.removeValue(forKey: cacheKey)
                        self.owner?.users.refreshIdle(key, scope: self)
                    }
                }
            }
            catch ProfilePresentationError.overloaded { cachedInterest = nil }
            guard self.activation == activation, self.runID == runID, revisions[key] == revision,
                  !Task.isCancelled else {
                if let cachedInterest { await pipeline.profiles.releaseVisibleInterest(cachedInterest) }
                return nil
            }
            guard let interest = cachedInterest, !admission.evicted else { return value }
            var removed: [ProfileVisibleInterest] = []
            for (key, cached) in snapshots where cached.value.deadline <= .now {
                removed.append(cached.interest)
                snapshots.removeValue(forKey: key)
            }
            if let previous = snapshots.removeValue(forKey: cacheKey) { removed.append(previous.interest) }
            if snapshots.count >= 128,
               let oldest = snapshots.min(by: { $0.value.value.deadline < $1.value.value.deadline })?.key,
               let evicted = snapshots.removeValue(forKey: oldest) { removed.append(evicted.interest) }
            snapshots[cacheKey] = .init(admission: admission, value: value, revision: revision, interest: interest)
            for token in removed { pipeline.users.refreshIdle(token.key, scope: self) }
            for token in removed { await pipeline.profiles.releaseVisibleInterest(token) }
        } else if let previous = snapshots.removeValue(forKey: cacheKey) {
            pipeline.users.refreshIdle(key, scope: self)
            await pipeline.profiles.releaseVisibleInterest(previous.interest)
        }
        return value
    }
}

private struct AuthorPresentationPageScopeKey: EnvironmentKey {
    static let defaultValue: AuthorPresentationPageScope? = nil
}
extension EnvironmentValues {
    var authorPresentationPageScope: AuthorPresentationPageScope? {
        get { self[AuthorPresentationPageScopeKey.self] }
        set { self[AuthorPresentationPageScopeKey.self] = newValue }
    }
}

private struct AuthorPresentationPageModifier: ViewModifier {
    @Environment(\.avatarPipeline) private var pipeline
    @Environment(\.authorPresentationPageScope) private var inheritedScope
    @Environment(\.scenePhase) private var phase
    let context: AuthorPresentationPageScope.Context
    @State private var scope: AuthorPresentationPageScope?
    @ViewBuilder
    func body(content: Content) -> some View {
        if let inheritedScope, case .list = inheritedScope.context {
            // 资料由前台账号持有。进入房间只增加消息订阅，返回时不销毁资料授权。
            if let room = context.authorRoomID {
                content.task(id: taskKey) {
                    guard phase != .background, let pipeline, !pipeline.isClosed,
                          let authors = pipeline.authors else { return }
                    let token = await pipeline.profiles.activateVisiblePage(delivery: .authorStream)
                    try? await authors.run(messageRoomID: room, activation: token)
                    await pipeline.profiles.deactivate(token)
                }
            } else {
                content
            }
        } else {
            content
                .environment(\.authorPresentationPageScope, scope)
                // 页面仍挂载时保留原授权期限。切后台只暂停传输和行读取。
                .task(id: pipeline.map(ObjectIdentifier.init)) {
                    let activeScope = scope ?? {
                        let created = AuthorPresentationPageScope(context: context)
                        scope = created
                        return created
                    }()
                    activeScope.hide()
                    guard let pipeline, !pipeline.isClosed else { return }
                    await activeScope.run(pipeline: pipeline)
                }
                .onDisappear { scope?.hide() }
        }
    }
    private var taskKey: TaskKey {
        TaskKey(pipeline: pipeline.map(ObjectIdentifier.init), phase: phase == .background ? .background : .active)
    }
    private struct TaskKey: Equatable { let pipeline: ObjectIdentifier?; let phase: ScenePhase }
}
extension View {
    @ViewBuilder
    func authorPresentationPage(context: AuthorPresentationPageScope.Context?) -> some View {
        if let context { modifier(AuthorPresentationPageModifier(context: context)).id(context) }
        else { self }
    }
}
