import Foundation
import SwiftUI
import Observation
import IMClientKit
import IMCore

@MainActor @Observable
final class AvatarPipeline {
    private(set) var isClosed = false
    struct Snapshot: Sendable {
        let key: ProfileViewLookupKey
        let name: String
        let identity: PublicIdentity?
        let image: SendableImage?
        let deadline: ContinuousClock.Instant
        var avatarRetryAt: ContinuousClock.Instant?
    }
    let localImages: LocalAvatarImages
    let profiles: ProfilePresentationRepository
    let groups: GroupAvatarPresentationRepository
    let authors: AuthorPresentationPageCoordinator?
    private let files: ForegroundConversationMediaDownloader
    private let thumbnails: LocalMediaThumbnailCache
    private let readNow: @Sendable () -> ContinuousClock.Instant
    init(profiles: ProfilePresentationRepository, groups: GroupAvatarPresentationRepository,
         files: ForegroundConversationMediaDownloader, thumbnails: LocalMediaThumbnailCache,
         authors: AuthorPresentationPageCoordinator? = nil, localStore: GRDBLocalSyncStore? = nil,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.localImages = LocalAvatarImages(store: localStore)
        self.profiles = profiles; self.groups = groups; self.files = files; self.thumbnails = thumbnails
        self.authors = authors
        self.readNow = now
    }
    let users = UserDirectory()
    private(set) var localDisplayRevision: UInt64 = 0
    @ObservationIgnored private(set) var localDisplay: LocalProfileDisplaySnapshot? {
        didSet {
            localDisplayRevision &+= 1
            users.updateDisplay()
        }
    }
    @ObservationIgnored private var localDisplayTask: Task<Void, Never>?
    private var groupMedia: [RoomID: MediaID] = [:]
    private var groupRevision: UInt64 = 0

    func cachedGroupImage(_ room: RoomID) -> SendableImage? {
        guard !isClosed, let id = groupMedia[room] else { return nil }
        return localImages.cached(id)
    }

    func updateGroupImage(_ room: RoomID, id: MediaID?) {
        guard !isClosed else { return }
        groupRevision &+= 1
        // 相同媒体也可能刚完成首次解码，所有页面都要看到这次发布。
        groupMedia[room] = id
    }

    private func reloadGroupImages() async throws {
        while !Task.isCancelled {
            let revision = groupRevision
            guard let ids = try await localImages.groupIDs(), !isClosed else { return }
            guard revision == groupRevision else { continue }
            if groupMedia != ids { groupMedia = ids }
            return
        }
    }

    func prepareLocalDisplay() async throws {
        try await localImages.prepare()
        try await reloadGroupImages()
        localDisplay = try await profiles.restoreLocalDisplay()
        let updates = try await profiles.localDisplayUpdates()
        localDisplayTask?.cancel()
        // The account pipeline owns this observer, independently of page/row
        // task cancellation. close() cancels and drains it before store close.
        localDisplayTask = Task { [weak self] in
            for await value in updates {
                guard !Task.isCancelled, let self, !self.isClosed else { return }
                self.localDisplay = value
            }
        }
    }
    func reloadLocalDisplay() async throws {
        guard !isClosed else { return }
        guard localDisplayTask != nil else { return try await prepareLocalDisplay() }
        // 按仓库发布顺序消费，避免较早的恢复结果覆盖随后收到的撤权。
        _ = try await profiles.restoreLocalDisplay()
    }

    func snapshot(key: ProfileViewLookupKey, activation: ProfilePageActivation, pixels: Int?) async throws -> Snapshot? {
        guard !isClosed else { throw ProfilePresentationError.inactive }
        guard let presentation = try await profiles.presentation(for: key, activation: activation),
              let initial = await profiles.cachedSnapshot(for: key, activation: activation),
              initial.presentation == presentation else { return nil }
        var decoded: AuthorizedAvatarImage?, retryAt: ContinuousClock.Instant?
        if presentation.view.avatar != nil, let pixels {
            do {
                let original = await profiles.avatarReadGrant(for: key, activation: activation)
                decoded = try await avatarImage(original, pixels: pixels) {
                    try await self.profiles.refreshAvatarReadGrant(for: key, activation: activation, replacing: original?.avatar)
                }
                if decoded == nil { retryAt = avatarRetryDeadline() }
            } catch is CancellationError { throw CancellationError() }
            catch { decoded = nil; retryAt = avatarRetryDeadline(error) }
        }
        try Task.checkCancellation()
        let latest = await profiles.cachedSnapshot(for: key, activation: activation)
        guard !isClosed, let current = latest,
              current.presentation.view == initial.presentation.view,
              current.presentation.groupMember == initial.presentation.groupMember,
              current.presentation.contactAlias == initial.presentation.contactAlias,
              current.presentation.lease.contextRevision == initial.presentation.lease.contextRevision else { return nil }
        // The name can use a newly observed lease. Pixels retain the exact
        // grant used by the download/decode, including an explicit URL refresh.
        if let value = decoded, value.deadline <= readNow() || current.avatar?.hasSameContent(as: value.avatar) != true {
            decoded = nil; retryAt = avatarRetryDeadline()
        }
        if let decoded {
            localImages.remember(decoded.image, id: decoded.avatar.mediaID)
            users.imageAvailable(for: key)
        }
        return .init(key: key, name: current.presentation.contactAlias?.remarkName ?? current.presentation.groupMember?.groupNickname ?? current.presentation.view.publicIdentity?.displayName ?? "用户",
                     identity: current.presentation.view.publicIdentity, image: decoded?.image,
                     deadline: min(decoded?.deadline ?? current.deadline, current.deadline), avatarRetryAt: retryAt)
    }
    struct GroupSnapshot: Sendable {
        let image: SendableImage?
        let deadline: ContinuousClock.Instant
        var avatarRetryAt: ContinuousClock.Instant?
    }
    func groupSnapshot(activation: GroupAvatarActivation, pixels: Int) async throws -> GroupSnapshot {
        guard !isClosed else { throw GroupAvatarPresentationError.inactive }
        let presentation = try await groups.presentation(for: activation)
        var decoded: AuthorizedAvatarImage?, retryAt: ContinuousClock.Instant?
        if presentation.state.mediaID != nil {
            do {
                let original = try await groups.avatarReadGrant(for: activation)
                decoded = try await avatarImage(original, pixels: pixels) {
                    try await self.groups.refreshAvatarReadGrant(for: activation, replacing: original?.avatar)
                }
                if decoded == nil { retryAt = avatarRetryDeadline() }
            } catch is CancellationError { throw CancellationError() }
            catch { decoded = nil; retryAt = avatarRetryDeadline(error) }
        }
        try Task.checkCancellation()
        guard !isClosed,
              let current = try await groups.cachedPresentation(for: activation),
              current.state == presentation.state, current.resourceGeneration == presentation.resourceGeneration,
              current.membershipRevision == presentation.membershipRevision,
              let deadline = try await groups.authorizationDeadline(for: activation) else {
            throw GroupAvatarPresentationError.inactive
        }
        guard !isClosed else { throw GroupAvatarPresentationError.inactive }
        if let value = decoded, value.deadline <= readNow() || current.avatar?.hasSameContent(as: value.avatar) != true {
            decoded = nil; retryAt = avatarRetryDeadline()
        }
        if let decoded { localImages.remember(decoded.image, id: decoded.avatar.mediaID) }
        return .init(image: decoded?.image, deadline: min(decoded?.deadline ?? deadline, deadline), avatarRetryAt: retryAt)
    }

    private struct AuthorizedAvatarImage {
        let image: SendableImage
        let avatar: ResourceAvatarAccess
        let deadline: ContinuousClock.Instant
    }
    private func avatarImage(_ original: AvatarReadGrant?, pixels: Int,
                             refresh: () async throws -> AvatarReadGrant?) async throws -> AuthorizedAvatarImage? {
        let authorization: AvatarReadGrant, file: ConversationMediaFileLease
        if let original {
            do {
                file = try await files.avatar(original)
                authorization = original
            } catch {
                switch error {
                case ClientMediaTransferError.targetExpired, ClientMediaTransferError.authorizationDenied,
                     ClientMediaTransferError.serverStatus(401), ClientMediaTransferError.serverStatus(403),
                     ClientMediaTransferError.serverStatus(404): break
                case let failure as HTTPFailure where [401, 403, 404].contains(failure.statusCode ?? 0): break
                default: throw error
                }
                guard let renewed = try await refresh() else { return nil }
                authorization = renewed; file = try await files.avatar(renewed)
            }
        } else {
            guard let renewed = try await refresh() else { return nil }
            authorization = renewed; file = try await files.avatar(renewed)
        }
        let image = await thumbnails.thumbnail(fileURL: file.fileURL, maximumPixelSize: pixels)
        await file.release()
        try await authorization.requireValid()
        return image.map { .init(image: $0, avatar: authorization.avatar, deadline: authorization.deadline) }
    }

    private func avatarRetryDeadline(_ error: (any Error)? = nil) -> ContinuousClock.Instant {
        let requested: TimeInterval
        if let error {
            switch error {
            case ProfilePresentationError.throttled(let delay), GroupAvatarReadError.throttled(let delay): requested = delay
            case let failure as HTTPFailure: requested = failure.retryAfter?.timeIntervalSinceNow ?? 0
            default: requested = 0
            }
        } else { requested = 0 }
        let bounded = requested.isFinite ? min(315_576_000, max(0, requested)) : 0
        return readNow() + .seconds(max(bounded, Double.random(in: 2.5...3.5)))
    }
    func projectionsChanged(_ changes: PresentationChanges = .all) async {
        guard !isClosed else { return }
        let renew = await profiles.invalidatePresentations(changes)
        await groups.invalidatePresentations(changes)
        if renew { await authors?.renewAuthorization() }
        do { try await reloadLocalDisplay() }
        catch { localDisplay = nil }
        do { try await reloadGroupImages() }
        catch { groupMedia.removeAll() }
    }

    func close() async {
        isClosed = true
        users.close()
        localDisplayTask?.cancel()
        await localDisplayTask?.value; localDisplayTask = nil; localDisplay = nil
        groupMedia.removeAll()
        await localImages.close()
        await authors?.close()
        await profiles.close()
        await groups.close()
    }
}

private struct AvatarPipelineKey: EnvironmentKey {
    static let defaultValue: AvatarPipeline? = nil
}
extension EnvironmentValues {
    var avatarPipeline: AvatarPipeline? {
        get { self[AvatarPipelineKey.self] }
        set { self[AvatarPipelineKey.self] = newValue }
    }
}

/// 页面管理在线读取，首帧和后台均可直接使用账号本地资料。
struct AuthorizedAvatarView: View {
    let key: ProfileViewLookupKey
    var showsName = false
    var size: CGFloat = 36
    var body: some View {
        ProfilePresentationView(key: key, size: size) { profile in
            VStack(spacing: 3) {
                ProfileAvatar(user: profile, size: size)
                if showsName { Text(profile.name ?? "用户").font(.caption2).lineLimit(1) }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(profile.name ?? "用户")
        }
    }
}

struct AuthorizedProfileNameView: View {
    let key: ProfileViewLookupKey
    var placeholder = "用户"
    var body: some View {
        ProfilePresentationView(key: key) { profile in
            Text(profile.name ?? placeholder).fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
    }
}

struct AuthorizedPublicHandleView: View {
    let key: ProfileViewLookupKey
    var onIdentity: ((PublicIdentity?) -> Void)? = nil
    var body: some View {
        ProfilePresentationView(key: key) { profile in
            Text(profile.identity?.handle.description ?? "公开 ID 暂不可用")
                .accessibilityIdentifier("im.user.public-handle")
                .onChange(of: profile.identity, initial: true) { _, identity in onIdentity?(identity) }
        }
    }
}

/// 后台仅显示账号本地资料和已保存的缩略图。
@MainActor
struct UserPresentation {
    let node: UserNode?
    let background: Bool
    var name: String? { background ? node?.local?.name : node?.nickname }
    var identity: PublicIdentity? { background ? node?.local?.identity : node?.identity }
    var image: SendableImage? { background ? node?.localImage : node?.image }
}

struct ProfileAvatar: View {
    let user: UserPresentation
    let size: CGFloat
    var body: some View {
        ZStack {
            if let image = user.image { Image(platformImage: image.image).resizable().scaledToFill() }
            else { AvatarPlaceholder(title: user.name, size: size) }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.32))
        .accessibilityHidden(true)
    }
}

/// 视图仅声明展示需求。相同资料键的所有消息共享同一节点和加载任务。
struct ProfilePresentationView<Content: View>: View {
    let key: ProfileViewLookupKey
    var size: CGFloat? = nil
    var observesScrollVisibility: Bool = true
    @ViewBuilder let content: (UserPresentation) -> Content
    @Environment(\.avatarPipeline) private var pipeline
    @Environment(\.authorPresentationPageScope) private var pageScope
    @Environment(\.scenePhase) private var phase
    @Environment(\.displayScale) private var scale

    var body: some View {
        if let pipeline, !pipeline.isClosed {
            if let pageScope, pageScope.accepts(key) {
                row(pipeline, pageScope)
            } else {
                StandaloneUserScope(pipeline: pipeline) { scope in row(pipeline, scope) }
            }
        } else {
            content(.init(node: nil, background: true))
        }
    }

    private func row(_ pipeline: AvatarPipeline, _ scope: AuthorPresentationPageScope) -> some View {
        let pixels = size.map { min(512, max(1, Int($0 * scale))) }
        let node = pipeline.users.node(for: key, scope: scope, pipeline: pipeline, pixels: pixels)
        return UserNodeView(node: node, activation: scope.activation, pixels: pixels,
                            phase: phase, observesScrollVisibility: observesScrollVisibility, content: content)
    }
}

private struct UserNodeView<Content: View>: View {
    let node: UserNode
    let activation: ProfilePageActivation?
    let pixels: Int?
    let phase: ScenePhase
    let observesScrollVisibility: Bool
    let content: (UserPresentation) -> Content
    @State private var visible = false

    var body: some View {
        content(.init(node: node, background: phase == .background))
            .task(id: Demand(node: ObjectIdentifier(node), activation: activation,
                             pixels: pixels, active: visible && phase == .active)) {
                guard visible, phase == .active, activation != nil else { return }
                await node.observe(pixels: pixels)
            }
            .onAppear { visible = true }
            .modifier(OptionalScrollVisibilityModifier(enabled: observesScrollVisibility) { visible = $0 })
            .onDisappear { visible = false }
    }

    private struct Demand: Equatable {
        let node: ObjectIdentifier
        let activation: ProfilePageActivation?
        let pixels: Int?
        let active: Bool
    }
}

private struct OptionalScrollVisibilityModifier: ViewModifier {
    let enabled: Bool
    let action: (Bool) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.onPlatformScrollVisibilityChange(threshold: 0.1, action)
        } else {
            content
        }
    }
}

private struct StandaloneUserScope<Content: View>: View {
    let pipeline: AvatarPipeline
    let content: (AuthorPresentationPageScope) -> Content
    @State private var scope = AuthorPresentationPageScope(context: .list(UUID()))

    var body: some View {
        content(scope)
            .task(id: ObjectIdentifier(pipeline)) {
                scope.hide()
                await scope.run(pipeline: pipeline, useAuthorStream: false)
            }
            .onDisappear { scope.hide() }
    }
}
