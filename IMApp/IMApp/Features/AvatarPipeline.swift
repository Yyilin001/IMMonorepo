import Foundation
import SwiftUI
import Observation
import IMClientKit
import IMCore

@MainActor @Observable
final class AvatarPipeline {
    private(set) var generation: UInt64 = 0
    private(set) var isSuspending = false
    private var isClosed = false
    struct Snapshot: Sendable {
        let key: ProfileViewLookupKey
        let name: String
        let identity: PublicIdentity?
        let image: SendableImage?
        let deadline: ContinuousClock.Instant
        var avatarRetryAt: ContinuousClock.Instant?
    }
    let profiles: ProfilePresentationRepository
    let groups: GroupAvatarPresentationRepository
    let authors: AuthorPresentationPageCoordinator?
    private let files: ForegroundConversationMediaDownloader
    private let thumbnails: LocalMediaThumbnailCache
    private let readNow: @Sendable () -> ContinuousClock.Instant
    init(profiles: ProfilePresentationRepository, groups: GroupAvatarPresentationRepository,
         files: ForegroundConversationMediaDownloader, thumbnails: LocalMediaThumbnailCache,
         authors: AuthorPresentationPageCoordinator? = nil,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.profiles = profiles; self.groups = groups; self.files = files; self.thumbnails = thumbnails
        self.authors = authors
        self.readNow = now
    }
    private(set) var localDisplay: LocalProfileDisplaySnapshot?
    @ObservationIgnored private var localDisplayTask: Task<Void, Never>?
    func prepareLocalDisplay() async throws {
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
        let value = try await profiles.restoreLocalDisplay()
        guard !isClosed else { return }
        localDisplay = value
    }

    func snapshot(key: ProfileViewLookupKey, activation: ProfilePageActivation, pixels: Int?) async throws -> Snapshot? {
        guard !isClosed, !isSuspending else { throw ProfilePresentationError.inactive }
        let startedGeneration = generation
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
        guard !isClosed, !isSuspending, generation == startedGeneration, let current = latest,
              current.presentation.view == initial.presentation.view,
              current.presentation.groupMember == initial.presentation.groupMember,
              current.presentation.contactAlias == initial.presentation.contactAlias,
              current.presentation.lease.contextRevision == initial.presentation.lease.contextRevision else { return nil }
        // The name can use a newly observed lease. Pixels retain the exact
        // grant used by the download/decode, including an explicit URL refresh.
        if let value = decoded, value.deadline <= readNow() || current.avatar?.hasSameContent(as: value.avatar) != true {
            decoded = nil; retryAt = avatarRetryDeadline()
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
        guard !isClosed, !isSuspending else { throw GroupAvatarPresentationError.inactive }
        let startedGeneration = generation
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
        guard !isClosed, !isSuspending, generation == startedGeneration,
              let current = try await groups.cachedPresentation(for: activation),
              current.state == presentation.state, current.resourceGeneration == presentation.resourceGeneration,
              current.membershipRevision == presentation.membershipRevision,
              let deadline = try await groups.authorizationDeadline(for: activation) else {
            throw GroupAvatarPresentationError.inactive
        }
        guard !isClosed, !isSuspending, generation == startedGeneration else { throw GroupAvatarPresentationError.inactive }
        if let value = decoded, value.deadline <= readNow() || current.avatar?.hasSameContent(as: value.avatar) != true {
            decoded = nil; retryAt = avatarRetryDeadline()
        }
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
    func suspend() async {
        guard !isClosed, !isSuspending else { return }
        isSuspending = true
        generation &+= 1
        await authors?.suspend()
        await profiles.endAllActivations()
        await groups.endAllActivations()
        guard !isClosed else { return }
        isSuspending = false
        generation &+= 1
    }
    func close() async {
        isClosed = true
        isSuspending = true
        generation &+= 1
        localDisplayTask?.cancel()
        await localDisplayTask?.value; localDisplayTask = nil; localDisplay = nil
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

/// Chat rows borrow their page activation; other rows own one. Leaving or
/// backgrounding hides protected pixels before asynchronous cleanup completes.
struct AuthorizedAvatarView: View {
    let key: ProfileViewLookupKey
    var showsName = false
    var size: CGFloat = 36
    var body: some View { AuthorizedProfileView(key: key, appearance: .avatar(size: size, showsName: showsName)) }
}

struct AuthorizedProfileNameView: View {
    let key: ProfileViewLookupKey
    var placeholder = "用户"
    var body: some View { AuthorizedProfileView(key: key, appearance: .name, placeholder: placeholder) }
}

struct AuthorizedPublicHandleView: View {
    let key: ProfileViewLookupKey
    var onIdentity: ((PublicIdentity?) -> Void)? = nil
    var body: some View { AuthorizedProfileView(key: key, appearance: .handle, placeholder: "公开 ID 暂不可用", onIdentity: onIdentity) }
}

private enum ProfileAppearance: Equatable {
    case avatar(size: CGFloat, showsName: Bool)
    case name
    case handle
}

private struct AuthorizedProfileView: View {
    let key: ProfileViewLookupKey
    let appearance: ProfileAppearance
    var placeholder = "用户"
    var onIdentity: ((PublicIdentity?) -> Void)? = nil
    @Environment(\.avatarPipeline) private var pipeline
    @Environment(\.scenePhase) private var phase
    @Environment(\.displayScale) private var scale
    @Environment(\.authorPresentationPageScope) private var pageScope
    @State private var snapshotGeneration: UInt64 = 0
    @State private var isVisible = false
    @State private var snapshot: AvatarPipeline.Snapshot?
    @State private var refresh: UInt64 = 0
    @State private var snapshotRefresh: UInt64 = 0
    @State private var subscription: InvalidationSubscription?
    @State private var snapshotActivation: ProfilePageActivation?
    @State private var snapshotPageRevision: UUID?

    private var sharedPage: AuthorPresentationPageScope? {
        guard let pageScope, pageScope.accepts(key) else { return nil }
        return pageScope
    }
    private var requestedPixels: Int? {
        if case .avatar(let size, _) = appearance { min(512, max(1, Int(size * scale))) }
        else { nil }
    }
    private var displaySnapshot: AvatarPipeline.Snapshot? {
        // Scene activity controls new I/O, not whether an unexpired grant may
        // render. Inactive scenes are also used to capture app-switcher cards.
        guard let pipeline, !pipeline.isSuspending else { return nil }
        if let sharedPage {
            if let cached = sharedPage.cachedSnapshot(key: key, pixels: requestedPixels, pipeline: pipeline) { return cached }
            guard sharedPage.activation != nil, snapshotActivation == sharedPage.activation,
                  snapshotPageRevision == sharedPage.revision(for: key) else { return nil }
        }
        guard isVisible, snapshotGeneration == pipeline.generation, snapshotRefresh == refresh,
              let snapshot, snapshot.key == key, snapshot.deadline > .now else { return nil }
        return snapshot
    }
    private var canDisplay: Bool { displaySnapshot != nil }

    var body: some View {
        VStack(spacing: 3) {
            switch appearance {
            case .avatar(let size, let showsName):
                Group {
                    if canDisplay, let image = displaySnapshot?.image { Image(uiImage: image.image).resizable().scaledToFill() }
                    else { AvatarPlaceholder(title: placeholderTitle, size: size) }
                }
                .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.32)).accessibilityHidden(true)
                if showsName { Text(displayName).font(.caption2).lineLimit(1) }
            case .handle:
                Text(displayHandle)
                    .accessibilityIdentifier("im.user.public-handle")
            case .name:
                Text(displayName).fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(appearance == .handle ? displayHandle : displayName)
        .task(id: TaskKey(pipeline: pipeline.map(ObjectIdentifier.init), key: key, phase: phase, generation: pipeline?.generation ?? 0, visible: isVisible, refresh: refresh,
                          activation: sharedPage?.activation, pageRevision: sharedPage?.revision(for: key), appearance: appearance)) {
            // A restarted task may still own a valid presentation. Do not blank
            // it while the replacement read is in flight; canDisplay continues
            // to enforce expiry, generation and page-revision boundaries.
            if !canDisplay { snapshot = nil }
            guard phase == .active, isVisible, let pipeline, !pipeline.isSuspending else { return }
            await load(pipeline)
        }
        .task(id: subscription?.activation) {
            guard let subscription else { return }
            for await _ in subscription.updates {
                guard !Task.isCancelled, self.subscription?.activation == subscription.activation else { return }
                snapshot = nil; refresh &+= 1
                return
            }
        }
        .task(id: snapshot?.deadline) {
            guard let deadline = snapshot?.deadline else { return }
            do {
                try await ContinuousClock().sleep(until: deadline)
                try Task.checkCancellation()
                if snapshot?.deadline == deadline { snapshot = nil }
            } catch { }
        }
        .onChange(of: localIdentity ?? (pipeline?.localDisplay == nil && canDisplay ? displaySnapshot?.identity : nil), initial: true) { _, identity in onIdentity?(identity) }
        .onAppear { isVisible = true }
        .avatarVisibility { isVisible = $0; if !$0 { snapshot = nil } }
        .onDisappear { isVisible = false; snapshot = nil }
    }
    private var placeholderTitle: String? {
        if let local = pipeline?.localDisplay { return local.value(for: key)?.name }
        return canDisplay ? displaySnapshot?.name : nil
    }
    private var displayHandle: String {
        if let local = pipeline?.localDisplay { return local.value(for: key)?.identity.handle.description ?? placeholder }
        return canDisplay ? displaySnapshot?.identity?.handle.description ?? placeholder : placeholder
    }
    private var localIdentity: PublicIdentity? { pipeline?.localDisplay?.value(for: key)?.identity }
    private var displayName: String {
        if let local = pipeline?.localDisplay { return local.value(for: key)?.name ?? placeholder }
        return canDisplay ? displaySnapshot?.name ?? placeholder : placeholder
    }
    private func load(_ pipeline: AvatarPipeline) async {
        let activeGeneration = pipeline.generation, activeRefresh = refresh
        let page = sharedPage, pageRevision = page?.revision(for: key)
        let activation: ProfilePageActivation
        let interest: ProfileVisibleInterest?
        if let page {
            guard let borrowed = try? await page.retain(key, pipeline: pipeline) else { return }
            activation = borrowed.0; interest = borrowed.1
        } else {
            activation = await pipeline.profiles.activate(); interest = nil
            do {
                subscription = try await .init(activation: activation, updates: pipeline.profiles.invalidations(for: activation))
            } catch { await pipeline.profiles.deactivate(activation); return }
        }
        var failures = 0, avatarRetries = AvatarRetrySchedule()
        while !Task.isCancelled && failures < 5 {
            do {
                let pixels: Int? = if case .avatar(let size, _) = appearance { min(512, max(1, Int(size * scale))) } else { nil }
                let value: AvatarPipeline.Snapshot?
                if let page { value = try await page.snapshot(key: key, activation: activation, pipeline: pipeline, pixels: pixels) }
                else { value = try await pipeline.snapshot(key: key, activation: activation, pixels: pixels) }
                try Task.checkCancellation()
                guard activeGeneration == pipeline.generation, activeRefresh == refresh,
                      page == nil || (page?.activation == activation && page?.revision(for: key) == pageRevision) else { break }
                snapshotGeneration = activeGeneration; snapshotRefresh = activeRefresh
                snapshotActivation = page == nil ? nil : activation; snapshotPageRevision = pageRevision
                snapshot = value; failures = 0
                if let deadline = value?.deadline {
                    if let retry = avatarRetries.next(retryAt: value?.avatarRetryAt, deadline: deadline), retry < deadline {
                        try await ContinuousClock().sleep(until: retry)
                        continue // Keep the independently authorized name visible.
                    }
                    try await ContinuousClock().sleep(until: deadline)
                    avatarRetries = .init()
                }
                else { try await Task.sleep(for: .seconds(30)) }
                snapshot = nil
            } catch is CancellationError { break }
            catch ProfilePresentationError.inactive { snapshot = nil; break }
            catch ProfilePresentationError.throttled(let retryAfter) {
                snapshot = nil
                let delay = retryAfter.isFinite ? min(315_576_000, max(0.1, retryAfter)) : 1
                do { try await Task.sleep(for: .seconds(delay)) } catch { break }
            }
            catch {
                snapshot = nil; failures += 1
                do { try await Task.sleep(for: .seconds(min(30, 1 << failures))) } catch { break }
            }
        }
        if let interest { await pipeline.profiles.releaseVisibleInterest(interest) }
        else { await pipeline.profiles.deactivate(activation) }
        if subscription?.activation == activation { subscription = nil }
    }
    private struct TaskKey: Equatable {
        let pipeline: ObjectIdentifier?
        let key: ProfileViewLookupKey; let phase: ScenePhase; let generation: UInt64; let visible: Bool; let refresh: UInt64
        let activation: ProfilePageActivation?; let pageRevision: UUID?
        let appearance: ProfileAppearance
    }
    private struct InvalidationSubscription {
        let activation: ProfilePageActivation
        let updates: AsyncStream<Void>
    }
}

extension View {
    @ViewBuilder func avatarVisibility(_ changed: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 18, *) { onScrollVisibilityChange(threshold: 0.1, changed) }
        else { self } // Row appearance and disappearance own the iOS 17 fallback.
    }
}
