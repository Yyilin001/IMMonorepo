import Foundation
import IMClientKit
import IMCore
import Observation

/// Owns profile-avatar authorization, refresh, invalidation and expiry state.
/// The View only chooses the appearance and renders the authorized snapshot.
@MainActor
@Observable
final class AuthorizedProfileModel {
    private(set) var snapshot: AvatarPipeline.Snapshot?
    private(set) var isVisible = false
    private(set) var refresh: UInt64 = 0

    private var snapshotGeneration: UInt64 = 0
    private var snapshotRefresh: UInt64 = 0
    private var subscription: InvalidationSubscription?
    private var snapshotActivation: ProfilePageActivation?
    private var snapshotPageRevision: UUID?

    var invalidationActivation: ProfilePageActivation? { subscription?.activation }
    var deadline: ContinuousClock.Instant? { snapshot?.deadline }

    func displayed(pipeline: AvatarPipeline?, pageScope: AuthorPresentationPageScope?,
                   key: ProfileViewLookupKey, requestedPixels: Int?) -> AvatarPipeline.Snapshot? {
        guard let pipeline, !pipeline.isSuspending else { return nil }
        if let sharedPage = sharedPage(pageScope, key: key) {
            if let cached = sharedPage.cachedSnapshot(key: key, pixels: requestedPixels, pipeline: pipeline) { return cached }
            guard sharedPage.activation != nil, snapshotActivation == sharedPage.activation,
                  snapshotPageRevision == sharedPage.revision(for: key) else { return nil }
        }
        guard isVisible, snapshotGeneration == pipeline.generation, snapshotRefresh == refresh,
              let snapshot, snapshot.key == key, snapshot.deadline > .now else { return nil }
        return snapshot
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        if !visible { snapshot = nil }
    }

    func clearSnapshot() {
        snapshot = nil
    }

    func invalidate() {
        snapshot = nil
        refresh &+= 1
    }

    func invalidateIfExpired() {
        if snapshot.map({ $0.deadline <= .now }) ?? true { refresh &+= 1 }
    }

    func clearIfExpired(_ deadline: ContinuousClock.Instant) {
        if snapshot?.deadline == deadline { snapshot = nil }
    }

    func invalidationUpdates() -> AsyncStream<Void>? { subscription?.updates }

    @discardableResult
    func consumeInvalidation(_ activation: ProfilePageActivation) -> Bool {
        guard subscription?.activation == activation else { return false }
        snapshot = nil
        refresh &+= 1
        return true
    }

    func load(pipeline: AvatarPipeline, key: ProfileViewLookupKey, requestedPixels: Int?,
              pageScope: AuthorPresentationPageScope?, isActive: Bool) async {
        guard isActive else { return }
        let activeGeneration = pipeline.generation, activeRefresh = refresh
        let page = sharedPage(pageScope, key: key), pageRevision = page?.revision(for: key)
        let activation: ProfilePageActivation
        let interest: ProfileVisibleInterest?
        if let page {
            guard let borrowed = try? await page.retain(key, pipeline: pipeline) else { return }
            activation = borrowed.0; interest = borrowed.1
        } else {
            activation = await pipeline.profiles.activate(); interest = nil
            do {
                subscription = try await .init(activation: activation, updates: pipeline.profiles.invalidations(for: activation))
            } catch {
                await pipeline.profiles.deactivate(activation)
                return
            }
        }
        var failures = 0, avatarRetries = AvatarRetrySchedule()
        while !Task.isCancelled && failures < 5 {
            do {
                let value: AvatarPipeline.Snapshot?
                if let page {
                    value = try await page.snapshot(key: key, activation: activation, pipeline: pipeline, pixels: requestedPixels)
                } else {
                    value = try await pipeline.snapshot(key: key, activation: activation, pixels: requestedPixels)
                }
                try Task.checkCancellation()
                guard activeGeneration == pipeline.generation, activeRefresh == refresh,
                      page == nil || (page?.activation == activation && page?.revision(for: key) == pageRevision) else { break }
                snapshotGeneration = activeGeneration; snapshotRefresh = activeRefresh
                snapshotActivation = page == nil ? nil : activation; snapshotPageRevision = pageRevision
                snapshot = value; failures = 0
                if let deadline = value?.deadline {
                    if let retry = avatarRetries.next(retryAt: value?.avatarRetryAt, deadline: deadline), retry < deadline {
                        try await ContinuousClock().sleep(until: retry)
                        continue
                    }
                    try await ContinuousClock().sleep(until: deadline)
                    avatarRetries = .init()
                } else {
                    try await Task.sleep(for: .seconds(30))
                }
                snapshot = nil
            } catch is CancellationError {
                break
            } catch ProfilePresentationError.inactive {
                snapshot = nil
                break
            } catch ProfilePresentationError.throttled(let retryAfter) {
                snapshot = nil
                let delay = retryAfter.isFinite ? min(315_576_000, max(0.1, retryAfter)) : 1
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { break }
            } catch {
                snapshot = nil
                failures += 1
                do { try await Task.sleep(for: .seconds(min(30, 1 << failures))) }
                catch { break }
            }
        }
        if let interest { await pipeline.profiles.releaseVisibleInterest(interest) }
        else { await pipeline.profiles.deactivate(activation) }
        if subscription?.activation == activation { subscription = nil }
    }

    private func sharedPage(_ pageScope: AuthorPresentationPageScope?, key: ProfileViewLookupKey) -> AuthorPresentationPageScope? {
        guard let pageScope, pageScope.accepts(key) else { return nil }
        return pageScope
    }

    private struct InvalidationSubscription {
        let activation: ProfilePageActivation
        let updates: AsyncStream<Void>
    }
}
