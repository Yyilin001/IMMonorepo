import Foundation
import IMClientKit
import IMCore
import SwiftUI

/// 一个头像资源请求：只描述资源标识和授权上下文。
struct AvatarResourceRequest: Hashable, Sendable {
    let key: ResourceKey
    let roomID: RoomID?
    let audience: ProfileAudience?

    init(key: ResourceKey, roomID: RoomID? = nil, audience: ProfileAudience? = nil) {
        self.key = key
        self.roomID = roomID
        self.audience = audience
    }
}

protocol AvatarResourceAccessProviding: Sendable {
    func access(for request: AvatarResourceRequest) async -> AvatarReadGrant?
}

/// Transitional adapter: resolves a participant's avatar resource through the
/// existing profile presentation repository. Resource-center-owned access can
/// replace this without changing AvatarImageStore or its callers.
actor ProfileAvatarAccessProvider: AvatarResourceAccessProviding {
    private let profiles: ProfilePresentationRepository
    private let groups: GroupAvatarPresentationRepository?
    private var activation: ProfilePageActivation?
    private var groupActivations: [RoomID: GroupAvatarActivation] = [:]
    private var closed = false

    init(profiles: ProfilePresentationRepository,
         groups: GroupAvatarPresentationRepository? = nil) {
        self.profiles = profiles
        self.groups = groups
    }

    func access(for request: AvatarResourceRequest) async -> AvatarReadGrant? {
        guard !closed else { return nil }
        switch request.key.home {
        case .account(let userID):
            let activation: ProfilePageActivation
            if let existing = self.activation {
                activation = existing
            } else {
                activation = await profiles.activate()
                self.activation = activation
            }
            let context: ProfileViewContext
            if let audience = request.audience {
                switch audience {
                case .selfProfile, .contact: context = .relationship
                case .directPeer: context = .directConversation
                case .room(let roomID): context = .room(roomID)
                case .joinReview(let roomID): context = .groupJoinReview(roomID)
                }
            } else if let roomID = request.roomID { context = .room(roomID) } else { context = .directConversation }
            let key = ProfileViewLookupKey(userID: userID, context: context)
            guard let presentation = try? await profiles.presentation(for: key, activation: activation),
                  presentation.view.avatar?.mediaID == request.key.mediaID else { return nil }
            return await profiles.avatarReadGrant(for: key, activation: activation)
        case .room(let roomID):
            guard let groups, request.roomID == roomID || request.roomID == nil else { return nil }
            let token: GroupAvatarActivation
            if let existing = groupActivations[roomID] {
                token = existing
            } else if let created = try? await groups.activate(roomID: roomID) {
                groupActivations[roomID] = created
                token = created
            } else { return nil }
            guard let presentation = try? await groups.presentation(for: token),
                  presentation.state.mediaID == request.key.mediaID else { return nil }
            return try? await groups.avatarReadGrant(for: token)
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        if let activation { await profiles.deactivate(activation) }
        activation = nil
        for token in groupActivations.values { await groups?.deactivate(token) }
        groupActivations.removeAll()
    }
}

/// Loads avatar bytes for a ResourceKey. No profile/name logic.
actor AvatarImageStore {
    private struct CacheKey: Hashable {
        let key: ResourceKey
        let pixels: Int
    }
    private struct Entry {
        let image: SendableImage
        let deadline: ContinuousClock.Instant
    }
    private let access: any AvatarResourceAccessProviding
    private let files: ForegroundConversationMediaDownloader
    private let thumbnails: LocalMediaThumbnailCache
    private var cache: [CacheKey: Entry] = [:]
    private var inFlight: [CacheKey: Task<Entry?, Never>] = [:]
    private var closed = false

    init(access: any AvatarResourceAccessProviding,
         files: ForegroundConversationMediaDownloader,
         thumbnails: LocalMediaThumbnailCache) {
        self.access = access
        self.files = files
        self.thumbnails = thumbnails
    }

    func image(for request: AvatarResourceRequest, pixels: Int) async -> SendableImage? {
        guard !closed else { return nil }
        let key = CacheKey(key: request.key, pixels: pixels)
        if let cached = cache[key], cached.deadline > .now { return cached.image }
        if let task = inFlight[key] { return await task.value?.image }
        let task = Task<Entry?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.load(request, pixels: pixels)
        }
        inFlight[key] = task
        let entry = await task.value
        inFlight[key] = nil
        guard !closed, let entry else { return nil }
        cache[key] = entry
        return entry.image
    }

    func close() async {
        guard !closed else { return }
        closed = true
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        cache.removeAll()
    }

    private func load(_ request: AvatarResourceRequest, pixels: Int) async -> Entry? {
        guard !closed, let grant = await access.access(for: request) else { return nil }
        do {
            let file = try await files.avatar(grant)
            let image = await thumbnails.thumbnail(fileURL: file.fileURL, maximumPixelSize: pixels)
            await file.release()
            try await grant.requireValid()
            guard let image else { return nil }
            return .init(image: image, deadline: grant.deadline)
        } catch {
            return nil
        }
    }
}


private struct AvatarImageStoreEnvironmentKey: EnvironmentKey {
    static let defaultValue: AvatarImageStore? = nil
}
extension EnvironmentValues {
    var avatarImageStore: AvatarImageStore? {
        get { self[AvatarImageStoreEnvironmentKey.self] }
        set { self[AvatarImageStoreEnvironmentKey.self] = newValue }
    }
}
