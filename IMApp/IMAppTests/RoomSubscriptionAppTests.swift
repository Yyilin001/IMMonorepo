import Foundation
import os
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

actor AppSubscriptionWire: ClientGroupEventSubscriptionTransport, ClientLiveActivityTransport, GroupEventAvailabilityHintSource, LiveActivityEventSource {
    private var calls: [String] = []
    private var observers: [(String, Int, CheckedContinuation<Void, Never>)] = []
    private var groupWaiter: (UUID, CheckedContinuation<GroupEventAvailabilityHint, Error>)?
    private var activityWaiter: (UUID, CheckedContinuation<LiveActivityEvent, Error>)?
    private var pendingGroups: [GroupEventAvailabilityHint] = []
    private var pendingActivities: [LiveActivityEvent] = []
    private var failFirstRoomSubscription: Bool
    init(failFirstRoomSubscription: Bool = false) { self.failFirstRoomSubscription = failFirstRoomSubscription }
    private func record(_ name: String) {
        calls.append(name)
        let ready = observers.filter { $0.0 == name && count(name) >= $0.1 }
        observers.removeAll { $0.0 == name && count(name) >= $0.1 }
        for observer in ready { observer.2.resume() }
    }
    func count(_ name: String) -> Int { calls.filter { $0 == name }.count }
    func waitFor(_ name: String, count expected: Int) async {
        if count(name) >= expected { return }
        await withCheckedContinuation { observers.append((name, expected, $0)) }
    }
    func subscribeToGroupEvents(roomID: RoomID, afterRoomSequence: UInt64) throws -> ClientGroupEventSubscription {
        record("subscribe-room")
        record("subscribe-room:" + roomID.rawValue)
        if failFirstRoomSubscription { failFirstRoomSubscription = false; throw TLSFrameConnectionError.connectionFailed }
        return try .init(roomID: roomID, highWatermark: 4)
    }
    func unsubscribeFromGroupEvents(roomID: RoomID) { record("unsubscribe-room"); record("unsubscribe-room:" + roomID.rawValue) }
    func subscribeTyping(roomID: RoomID) { record("subscribe-typing") }
    func unsubscribeTyping(roomID: RoomID) { record("unsubscribe-typing") }
    func setTyping(roomID: RoomID, isTyping: Bool) { record("set-typing") }
    func subscribePresence(roomID: RoomID) throws -> PresenceState {
        record("subscribe-presence")
        return .init(roomID: roomID, targetUserID: try .init("peer"), isOnline: true, expiresAt: Date().addingTimeInterval(60))
    }
    func unsubscribePresence(roomID: RoomID) { record("unsubscribe-presence") }
    func liveActivityPreferences() throws -> LiveActivityPreferences { throw CancellationError() }

    func nextGroupEventAvailabilityHint() async throws -> GroupEventAvailabilityHint {
        try Task.checkCancellation()
        if !pendingGroups.isEmpty { return pendingGroups.removeFirst() }
        let id = UUID()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if groupWaiter != nil { continuation.resume(throwing: TLSFrameConnectionError.concurrentAvailabilityConsumer) }
                else { groupWaiter = (id, continuation) }
            }
        }, onCancel: { Task { await self.cancelGroup(id) } })
    }
    func nextLiveActivityEvent() async throws -> LiveActivityEvent {
        try Task.checkCancellation()
        if !pendingActivities.isEmpty { return pendingActivities.removeFirst() }
        let id = UUID()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if activityWaiter != nil { continuation.resume(throwing: TLSFrameConnectionError.concurrentAvailabilityConsumer) }
                else { activityWaiter = (id, continuation) }
            }
        }, onCancel: { Task { await self.cancelActivity(id) } })
    }
    private func cancelGroup(_ id: UUID) { if groupWaiter?.0 == id { groupWaiter?.1.resume(throwing: CancellationError()); groupWaiter = nil } }
    private func cancelActivity(_ id: UUID) { if activityWaiter?.0 == id { activityWaiter?.1.resume(throwing: CancellationError()); activityWaiter = nil } }
    func emitGroup(room: RoomID, watermark: UInt64, events: [ClientGroupEvent] = []) {
        let hint = GroupEventAvailabilityHint(roomID: room, highWatermark: watermark, liveEvents: events)
        if let waiter = groupWaiter { groupWaiter = nil; waiter.1.resume(returning: hint) }
        else { pendingGroups.append(hint) }
    }
    func emitTyping(room: RoomID) throws {
        let event = LiveActivityEvent.typing(.init(roomID: room, userID: try .init("peer"), isTyping: true, expiresAt: Date().addingTimeInterval(60)))
        if let waiter = activityWaiter { activityWaiter = nil; waiter.1.resume(returning: event) }
        else { pendingActivities.append(event) }
    }
}

@Suite("App room subscription ownership", .timeLimit(.minutes(1)))
struct RoomSubscriptionAppTests {
    @MainActor @Test("cold launch stays preparing until both required notification scopes are ready", arguments: [false, true])
    func coldLaunchCoverageDoesNotFlashDisconnectedOrPrematureReady(directoryFirst: Bool) throws {
        let coverage = AppRealtimeCoverage()
        let account = UserID(uuid: UUID()), physical = UUID(), loop = UUID()
        var transitions = [coverage.state]
        func receive(_ scope: IMRealtimeCoverage.Scope, _ status: IMRealtimeCoverage.State,
                     revision: UInt64, reason: IMRealtimeCoverage.Reason) throws {
            var wire = IMRealtimeCoverage()
            wire.scope = scope; wire.state = status; wire.revision = revision
            wire.scopeGeneration = 1; wire.scopeID = try account.requireWireBytes()
            wire.connectionEpoch = physical.wireBytes; wire.reason = reason
            coverage.receive(try RealtimeCoverageState(wire: wire, generation: physical), loop: loop, account: account)
            if transitions.last != coverage.state { transitions.append(coverage.state) }
        }
        #expect(coverage.reason == .installing)
        #expect(coverage.connectionState == .connecting)
        coverage.begin(loop)
        #expect(coverage.connectionState == .connected)
        #expect(coverage.syncPhase == .establishingCoverage)
        let first: IMRealtimeCoverage.Scope = directoryFirst ? .directory : .account
        let second: IMRealtimeCoverage.Scope = directoryFirst ? .account : .directory
        try receive(first, .ready, revision: 1, reason: .unspecified)
        #expect(coverage.state == .recovering && coverage.reason == .installing)
        try receive(second, .recovering, revision: 2, reason: .installing)
        #expect(coverage.state == .recovering)
        try receive(second, .ready, revision: 3, reason: .unspecified)
        #expect(transitions == [.recovering, .ready])
        #expect(coverage.connectionState == .connected)
        // Subscription Ready must not imply that durable catch-up is done.
        #expect(coverage.syncPhase == .establishingCoverage)
        coverage.updateSyncPhase(.catchingUp, loop: loop)
        #expect(coverage.syncPhase == .catchingUp)

        // Losing required directory coverage must immediately revoke Ready,
        // including Ended, which cannot be treated as an optional unsubscribe.
        try receive(.directory, .recovering, revision: 4, reason: .coverageLost)
        #expect(coverage.state == .recovering && coverage.reason == .coverageLost)
        try receive(.directory, .ready, revision: 5, reason: .unspecified)
        try receive(.directory, .ended, revision: 6, reason: .cancelled)
        #expect(coverage.state == .recovering && coverage.reason == .cancelled)
        #expect(coverage.connectionState == .connected)
        coverage.end(loop)
        #expect(coverage.state == .disconnected)
        #expect(coverage.connectionState == .disconnected)
        let successor = UUID()
        coverage.begin(successor)
        coverage.updateSyncPhase(.live, loop: loop)
        coverage.end(loop)
        #expect(coverage.connectionState == .connected)
        #expect(coverage.syncPhase == .establishingCoverage)
        coverage.end(successor)
    }

    @MainActor @Test("coverage presentation waits for every active scope and discards ended and old generations")
    func realtimeCoverageAggregatesRequestedScopes() throws {
        let coverage = AppRealtimeCoverage()
        let account = UserID(uuid: UUID()), room = UUID(), physical = UUID(), loop = UUID()
        func value(_ scope: IMRealtimeCoverage.Scope, _ status: IMRealtimeCoverage.State,
            revision: UInt64, generation: UInt64 = 1,
            reason: IMRealtimeCoverage.Reason = .unspecified) throws -> RealtimeCoverageState {
            var wire = IMRealtimeCoverage()
            wire.scope = scope; wire.state = status; wire.revision = revision; wire.scopeGeneration = generation
            wire.scopeID = scope == .account || scope == .directory ? try account.requireWireBytes() : room.wireBytes
            wire.connectionEpoch = UUID().wireBytes
            wire.highWatermark = 8
            wire.reason = reason
            return try RealtimeCoverageState(wire: wire, generation: physical)
        }
        coverage.begin(loop)
        coverage.receive(try value(.account, .ready, revision: 1), loop: loop, account: account)
        #expect(coverage.state == .recovering)
        coverage.receive(try value(.directory, .ready, revision: 1), loop: loop, account: account)
        #expect(coverage.state == .ready) // Optional presence/typing do not block.
        coverage.receive(try value(.room, .recovering, revision: 2, reason: .installing), loop: loop, account: account)
        coverage.receive(try value(.account, .ready, revision: 3), loop: loop, account: account)
        #expect(coverage.state == .recovering && coverage.reason == .installing)
        coverage.receive(try value(.typing, .ready, revision: 4), loop: loop, account: account)
        #expect(coverage.state == .recovering)
        coverage.receive(try value(.room, .ready, revision: 5), loop: loop, account: account)
        #expect(coverage.state == .ready)
        coverage.receive(try value(.room, .recovering, revision: 6, reason: .coverageLost), loop: loop, account: account)
        #expect(coverage.state == .recovering && coverage.reason == .coverageLost)
        coverage.receive(try value(.room, .ended, revision: 7, generation: 2, reason: .cancelled), loop: loop, account: account)
        #expect(coverage.state == .ready && coverage.scopes[.room] == nil)
        coverage.receive(try value(.room, .ready, revision: 8, generation: 1), loop: loop, account: account)
        coverage.receive(try value(.room, .recovering, revision: 9, generation: 2, reason: .installing), loop: loop, account: account)
        coverage.receive(try value(.room, .ready, revision: 10, generation: 2), loop: loop, account: account)
        #expect(coverage.state == .ready && coverage.scopes[.room] == nil)
        coverage.receive(try value(.room, .recovering, revision: 11, generation: 3, reason: .installing), loop: loop, account: account)
        #expect(coverage.state == .recovering && coverage.scopes[.room]?.scopeGeneration == 3)
        coverage.receive(try value(.room, .ready, revision: 12, generation: 3), loop: loop, account: account)
        #expect(coverage.state == .ready && coverage.scopes[.room]?.scopeGeneration == 3)
        let replacement = UUID()
        coverage.begin(replacement)
        coverage.receive(try value(.account, .ready, revision: 10), loop: loop, account: account)
        coverage.end(loop)
        #expect(coverage.state == .recovering)
        coverage.end(replacement)
        #expect(coverage.state == .disconnected)
    }

    @Test("cancelling one grace waiter keeps both scene leases alive")
    func graceCancellationDoesNotUnsubscribe() async throws {
        let wire = AppSubscriptionWire()
        let owner = makeAppSubscriptionOwner(wire)
        let room = try RoomID("grace-room")
        let base = AppSubscriptionSync()
        let first = ScopedActiveRoomSynchronizer(roomID: room, owner: owner, base: base)
        let second = ScopedActiveRoomSynchronizer(roomID: room, owner: owner, base: base)
        _ = try await first.subscribe(roomID: room.rawValue)
        _ = try await second.subscribe(roomID: room.rawValue)
        let run = Task { try await owner.run(connectionID: UUID()) }
        _ = try await first.nextWake()
        _ = try await second.nextWake()
        let waiting = Task { try await first.nextWake() }
        try await Task.sleep(for: .milliseconds(10))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        let event = try appSubscriptionEvent(8)
        await wire.emitGroup(room: room, watermark: 8, events: [event])
        let wake = try await first.nextWake()
        #expect(wake.liveEvents == [event])
        #expect(try await first.applyLiveEvent(wake))
        await first.close()
        await wire.emitGroup(room: room, watermark: 9)
        var survivorWake = try await second.nextWake()
        while survivorWake.highWatermark != 9 { survivorWake = try await second.nextWake() }
        #expect(await wire.count("unsubscribe-room") == 0)
        await second.close()
        await wire.waitFor("unsubscribe-room", count: 1)
        run.cancel()
        _ = await run.result
    }

    @Test("an open adapter survives reconnect and rejects the previous generation payload")
    func reconnectWithoutRecreatingAdapter() async throws {
        let wire = AppSubscriptionWire()
        let owner = makeAppSubscriptionOwner(wire)
        let room = try RoomID("reconnect-room")
        let base = AppSubscriptionSync()
        let adapter = ScopedActiveRoomSynchronizer(roomID: room, owner: owner, base: base)
        _ = try await adapter.subscribe(roomID: room.rawValue)
        let oldID = UUID()
        let firstRun = Task { try await owner.run(connectionID: oldID) }
        _ = try await adapter.nextWake()
        await wire.emitGroup(room: room, watermark: 8, events: [try appSubscriptionEvent(8)])
        let oldWake = try await adapter.nextWake()
        let newID = UUID()
        let secondRun = Task { try await owner.run(connectionID: newID) }
        _ = await firstRun.result
        let recovery = try await adapter.nextWake()
        #expect(recovery.connectionID == newID)
        #expect(recovery.liveEvents.isEmpty)
        #expect(try await !adapter.applyLiveEvent(oldWake))
        #expect(await wire.count("subscribe-room") == 2)
        await adapter.close()
        secondRun.cancel()
        _ = await secondRun.result
    }

    @Test("membership revocation pauses an open adapter and rejoining restores it")
    func rejoinRetainsSceneIntent() async throws {
        let wire = AppSubscriptionWire()
        let authority = AppSubscriptionAuthority()
        let owner = RoomSubscriptionCoordinator(subscriptions: wire, activity: wire, groupEvents: wire, activityEvents: wire,
                                                   isAuthorized: { _ in await authority.allowed }, roomCursor: { _ in 3 })
        let room = try RoomID("rejoin-room")
        let base = AppSubscriptionSync()
        let adapter = ScopedActiveRoomSynchronizer(roomID: room, owner: owner, base: base)
        _ = try await adapter.subscribe(roomID: room.rawValue)
        let run = Task { try await owner.run(connectionID: UUID()) }
        _ = try await adapter.nextWake()
        await authority.set(false)
        await owner.authorityDidChange()
        _ = try await adapter.nextWake()
        #expect(try await adapter.synchronizeOnePage(roomID: room.rawValue) == .synchronized(appliedEventCount: 0, hasMore: false))
        #expect(await base.pulls() == 0)
        await authority.set(true)
        await owner.authorityDidChange()
        _ = try await adapter.nextWake()
        _ = try await adapter.synchronizeOnePage(roomID: room.rawValue)
        #expect(await base.pulls() == 1)
        #expect(await wire.count("subscribe-room") == 2)
        await adapter.close()
        run.cancel()
        _ = await run.result
    }

    @Test("activity expiry refresh does not replay applied room payloads or trigger a history pull")
    func activityRefreshDoesNotWakeHistory() async throws {
        let wire = AppSubscriptionWire()
        let cursorReads = OSAllocatedUnfairLock(initialState: 0)
        let owner = RoomSubscriptionCoordinator(subscriptions: wire, activity: wire,
            groupEvents: wire, activityEvents: wire, isAuthorized: { _ in true },
            roomCursor: { _ in cursorReads.withLock { $0 += 1 }; return 3 },
            retryDelay: .milliseconds(1), refreshInterval: .milliseconds(150))
        let room = try RoomID("periodic-room")
        let adapter = ScopedActiveRoomSynchronizer(roomID: room, owner: owner, base: AppSubscriptionSync())
        _ = try await adapter.subscribe(roomID: room.rawValue)
        let run = Task { try await owner.run(connectionID: UUID()) }
        defer { run.cancel() }
        _ = try await adapter.nextWake()
        await wire.emitGroup(room: room, watermark: 8, events: [try appSubscriptionEvent(8)])
        var live = try await adapter.nextWake()
        while live.liveEvents.isEmpty { live = try await adapter.nextWake() }
        #expect(try await adapter.applyLiveEvent(live))
        let readsBeforeRefresh = cursorReads.withLock { $0 }
        let received = OSAllocatedUnfairLock(initialState: false)
        let nextWake = Task {
            do { _ = try await adapter.nextWake(); received.withLock { $0 = true } }
            catch { }
        }
        defer { nextWake.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while cursorReads.withLock({ $0 }) < readsBeforeRefresh + 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(cursorReads.withLock { $0 } >= readsBeforeRefresh + 2)
        #expect(!received.withLock { $0 })
        nextWake.cancel()
        await nextWake.value
        await adapter.close()
        run.cancel()
        _ = await run.result
    }
}

func makeAppSubscriptionOwner(_ wire: AppSubscriptionWire, refreshInterval: Duration = .seconds(30)) -> RoomSubscriptionCoordinator {
    .init(subscriptions: wire, activity: wire, groupEvents: wire, activityEvents: wire,
          isAuthorized: { _ in true }, roomCursor: { _ in 3 }, retryDelay: .milliseconds(1), refreshInterval: refreshInterval)
}

func appSubscriptionEvent(_ sequence: UInt64) throws -> ClientGroupEvent {
    try .init(sourceEventID: try .init(UUID().uuidString), roomSequence: sequence, projectionKind: "message", payload: Data([1]))
}

private actor AppSubscriptionAuthority {
    private(set) var allowed = true
    func set(_ value: Bool) { allowed = value }
}

private actor AppSubscriptionSync: ActiveHybridGroupSynchronizing {
    private var count = 0
    func pulls() -> Int { count }
    func subscribe(roomID: String) -> ActiveHybridGroupSubscriptionOutcome { .subscribed(highWatermark: 0) }
    func synchronizeOnePage(roomID: String) -> ActiveHybridGroupSyncOutcome { count += 1; return .synchronized(appliedEventCount: 0, hasMore: false) }
    func applyLiveEvent(_ wake: ActiveHybridGroupWake) -> Bool { !wake.liveEvents.isEmpty }
    func nextWake() async throws -> ActiveHybridGroupWake { throw CancellationError() }
    func unsubscribe(roomID: String) {}
}
