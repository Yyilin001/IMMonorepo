import Foundation
import IMClientKit
import IMCore
import Observation

/// Owns the group avatar authorization, refresh and expiring-snapshot state.
/// The View only decides where to render the current snapshot and starts the
/// load/invalidation tasks.
@MainActor
@Observable
final class GroupAvatarModel {
    private(set) var snapshot: AvatarPipeline.GroupSnapshot?
    private(set) var isVisible = false

    private var snapshotGeneration: UInt64 = 0
    private var snapshotRefresh: UInt64 = 0
    private(set) var refresh: UInt64 = 0
    private var subscription: InvalidationSubscription?

    var invalidationActivation: GroupAvatarActivation? { subscription?.activation }
    var deadline: ContinuousClock.Instant? { snapshot?.deadline }

    func displayed(pipeline: AvatarPipeline?, pageScope: AuthorPresentationPageScope?,
                   roomID: RoomID, pixels: Int) -> AvatarPipeline.GroupSnapshot? {
        guard let pipeline, !pipeline.isSuspending else { return nil }
        if isVisible, snapshotGeneration == pipeline.generation, snapshotRefresh == refresh,
           let snapshot, snapshot.image != nil, snapshot.deadline > .now { return snapshot }
        return pageScope?.cachedGroup(room: roomID, pixels: pixels, pipeline: pipeline)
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
    func consumeInvalidation(_ activation: GroupAvatarActivation) -> Bool {
        guard subscription?.activation == activation else { return false }
        snapshot = nil
        refresh &+= 1
        return true
    }

    func load(pipeline: AvatarPipeline, roomID: RoomID, pixels: Int, isActive: Bool,
              pageScope: AuthorPresentationPageScope?) async {
        guard isActive else { return }
        pageScope?.prepareGroup(room: roomID, pixels: pixels, pipeline: pipeline)
        let generation = pipeline.generation
        let activeRefresh = refresh
        let activation: GroupAvatarActivation
        do {
            activation = try await pipeline.groups.activate(roomID: roomID)
            subscription = try await .init(activation: activation, updates: pipeline.groups.invalidations(for: activation))
        } catch {
            return
        }
        var failures = 0, avatarRetries = AvatarRetrySchedule()
        while !Task.isCancelled && failures < 5 {
            guard isActive else { break }
            do {
                let value = try await pipeline.groupSnapshot(activation: activation, pixels: pixels)
                try Task.checkCancellation()
                guard generation == pipeline.generation, activeRefresh == refresh else { break }
                snapshotGeneration = generation; snapshotRefresh = activeRefresh; snapshot = value; failures = 0
                if let retry = avatarRetries.next(retryAt: value.avatarRetryAt, deadline: value.deadline), retry < value.deadline {
                    try await ContinuousClock().sleep(until: retry)
                    continue
                }
                try await ContinuousClock().sleep(until: value.deadline)
                avatarRetries = .init()
                snapshot = nil
            } catch is CancellationError {
                break
            } catch GroupAvatarPresentationError.inactive {
                snapshot = nil
                break
            } catch {
                snapshot = nil
                failures += 1
                do { try await Task.sleep(for: .seconds(min(30, 1 << failures))) }
                catch { break }
            }
        }
        await pipeline.groups.deactivate(activation)
        if subscription?.activation == activation { subscription = nil }
    }

    private struct InvalidationSubscription {
        let activation: GroupAvatarActivation
        let updates: AsyncStream<Void>
    }
}
