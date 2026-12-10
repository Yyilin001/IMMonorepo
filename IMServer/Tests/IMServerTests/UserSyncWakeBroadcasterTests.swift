@testable import IMServerContracts
@testable import IMServerInfrastructure
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit
import Testing

@Suite("User sync wake broadcaster and sequence watermarks")
struct UserSyncWakeBroadcasterTests {
    @Test("broadcaster coalesces duplicate user wakes to max highWatermark and swallows best-effort failures")
    func broadcasterCoalescesAndSwallowsBestEffortErrors() async throws {
        let spy = RecordingWakePublisher()
        let broadcaster = UserSyncWakeBroadcaster(baseRetryDelay: .milliseconds(5))
        let u1 = UUID(uuidString: "00000000-0000-0000-0000-000000000A11")!
        let u2 = UUID(uuidString: "00000000-0000-0000-0000-000000000B22")!

        // Unbound broadcaster is a no-op.
        try await broadcaster.publish(UserSyncWake(userID: u1.uuidString.lowercased(), highWatermark: 3))
        #expect(await spy.snapshot().isEmpty)

        broadcaster.bind(spy)
        await broadcaster.notifyCommitted([
            UserSyncWake(userID: u1.uuidString.uppercased(), highWatermark: 4),
            UserSyncWake(userID: u2.uuidString.lowercased(), highWatermark: 9),
            UserSyncWake(userID: u1.uuidString.lowercased(), highWatermark: 12),
            UserSyncWake(userID: u1.uuidString.lowercased(), highWatermark: 7),
            UserSyncWake(userID: u2.uuidString.uppercased(), highWatermark: 0),
        ])
        await broadcaster.flush()

        let recorded = await spy.snapshot()
        #expect(recorded.count == 2)
        #expect(Dictionary(uniqueKeysWithValues: recorded.map { ($0.userID, $0.highWatermark) }) == [
            u1.uuidString.lowercased(): 12,
            u2.uuidString.lowercased(): 9,
        ])

        // Raw publish propagates transport/backpressure errors, while notifyCommitted never throws.
        let failing = FailingWakePublisher()
        broadcaster.bind(failing)
        await #expect(throws: RealtimePublicationBackpressure.peerRPCs) {
            try await broadcaster.publish(UserSyncWake(userID: u1.uuidString.lowercased(), highWatermark: 15))
        }
        await broadcaster.notifyCommitted(userID: UserID(uuid: u1), highWatermark: 16)
        await broadcaster.flush()
        #expect(broadcaster.metricsSnapshot().droppedCount == 1)

        broadcaster.bind(nil)
        try await broadcaster.publish(UserSyncWake(userID: u1.uuidString.lowercased(), highWatermark: 20))
    }

    @Test("broadcaster caps concurrent in-flight publishes to at most 4 across 60 simultaneous users and does not block callers")
    func broadcasterCapsConcurrencyToFourAndIsNonBlocking() async throws {
        let concurrencySpy = ConcurrencyTrackingWakePublisher(delay: .milliseconds(15))
        let broadcaster = UserSyncWakeBroadcaster(concurrencySpy)
        let wakes = (0..<60).map { index in
            UserSyncWake(userID: UUID().uuidString.lowercased(), highWatermark: UInt64(index + 1))
        }

        let started = ContinuousClock.now
        await broadcaster.notifyCommitted(wakes)
        let enqueueElapsed = started.duration(to: ContinuousClock.now)
        // notifyCommitted returns immediately without waiting for the 60 * 15ms / 4 (~225ms) drain.
        #expect(enqueueElapsed < .milliseconds(100))

        await broadcaster.flush()
        let stats = await concurrencySpy.stats()
        #expect(stats.totalCompleted == 60)
        #expect(stats.maxConcurrent <= 4)
        #expect(stats.maxConcurrent >= 2)
    }

    @Test("broadcaster retries transient publish failures with backoff and coalesces newer watermarks")
    func broadcasterRetriesTransientFailuresAndCoalescesNewerWatermark() async throws {
        let flaky = FlakyWakePublisher(failAttempts: 2)
        let broadcaster = UserSyncWakeBroadcaster(
            flaky,
            maxRetryAttempts: 3,
            baseRetryDelay: .milliseconds(10)
        )
        let userID = UUID()
        let canonical = userID.uuidString.lowercased()

        await broadcaster.notifyCommitted(userID: UserID(uuid: userID), highWatermark: 10)
        // Submit a higher watermark while retries are in progress; it should coalesce without dropping.
        try await Task.sleep(for: .milliseconds(5))
        await broadcaster.notifyCommitted(userID: UserID(uuid: userID), highWatermark: 25)
        await broadcaster.flush()

        let delivered = await flaky.deliveredWakes()
        let attempts = await flaky.totalAttempts()
        #expect(attempts >= 3)
        #expect(!delivered.isEmpty)
        #expect(delivered.map(\.highWatermark).max() == 25)
        #expect(delivered.allSatisfy { $0.userID == canonical })
        #expect(broadcaster.metricsSnapshot().retriedCount >= 2)
        #expect(broadcaster.metricsSnapshot().droppedCount == 0)
    }

    @Test("broadcaster evicts oldest pending users deterministically when maxPendingUsers is exceeded")
    func broadcasterEvictsOldestPendingWhenBoundedCapacityExceeded() async throws {
        let gate = GatedWakePublisher()
        let broadcaster = UserSyncWakeBroadcaster(
            gate,
            maxPendingUsers: 3,
            maxConcurrentPublishes: 1
        )
        let ids = (0..<6).map { _ in UUID().uuidString.lowercased() }

        // First wake occupies the single worker slot and blocks at the gate.
        await broadcaster.notifyCommitted([UserSyncWake(userID: ids[0], highWatermark: 1)])
        await gate.waitUntilEntered()

        // Enqueue 5 more distinct users while worker is blocked; pending capacity is 3,
        // so 2 oldest pending entries (ids[1], ids[2]) must be evicted deterministically.
        await broadcaster.notifyCommitted(
            ids.dropFirst().enumerated().map { offset, id in
                UserSyncWake(userID: id, highWatermark: UInt64(offset + 2))
            }
        )
        let metricsBeforeRelease = broadcaster.metricsSnapshot()
        #expect(metricsBeforeRelease.pendingUsers == 3)
        #expect(metricsBeforeRelease.evictedCount == 2)

        await gate.releaseAll()
        await broadcaster.flush()

        let deliveredIDs = await gate.deliveredUserIDs()
        #expect(deliveredIDs == [ids[0], ids[3], ids[4], ids[5]])
    }

    @Test("PostgresUserSyncWakeStore reads sequence highWatermarks and projector emits direct post-commit wakes",
          .enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func postgresUserSyncWakeStoreHighWatermarksAndDirectProjectorWake() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let store = try PostgresUserSyncWakeStore(database: database, schema: schema)
            let spy = RecordingWakePublisher()
            let broadcaster = UserSyncWakeBroadcaster(spy)
            let projector = try PostgresUserStateEventProjector(
                database: database,
                schema: schema,
                wakePublisher: broadcaster
            )

            let u1 = UUID(), u2 = UUID(), uMissing = UUID()
            for (u, seq) in [(u1, Int64(10)), (u2, Int64(25))] {
                try await sql.raw("""
                    INSERT INTO \(unsafeRaw: schema).user_sync_sequences(user_id, next_sequence)
                    VALUES (\(bind: u), \(bind: seq))
                    """).run()
            }

            let watermarks = try await store.highWatermarks(
                userIDs: [UserID(uuid: u1), UserID(uuid: u2), UserID(uuid: uMissing)]
            )
            #expect(watermarks[UserID(uuid: u1)] == 10)
            #expect(watermarks[UserID(uuid: u2)] == 25)
            #expect(watermarks[UserID(uuid: uMissing)] == 0)
            #expect(try await store.highWatermark(userID: UserID(uuid: u1)) == 10)
            #expect(try await store.highWatermark(userID: UserID(uuid: uMissing)) == 0)

            var wirePayload = IMPersonalSyncPayload()
            var head = IMPersonalRoomHeadPayload()
            head.roomID = UUID().wireBytes
            head.roomSequence = 7
            head.membershipRevision = 1
            wirePayload.roomHead = head
            let event = try UserStateEvent(
                sourceEventID: .init(uuid: UUID()),
                userID: UserID(uuid: u1),
                kind: .roomHead,
                wirePayload: wirePayload,
                createdAt: .init(microseconds: 1_000_000)
            )
            let committed = try await projector.project(event)
            #expect(committed == 11)
            #expect(try await store.highWatermark(userID: UserID(uuid: u1)) == 11)
            await broadcaster.flush()
            #expect(await spy.snapshot() == [
                UserSyncWake(userID: u1.uuidString.lowercased(), highWatermark: 11)
            ])

            // Idempotent replay returns original sequence without emitting a duplicate wake.
            let replayed = try await projector.project(event)
            #expect(replayed == 11)
            await broadcaster.flush()
            #expect(await spy.snapshot().count == 1)
        }
    }
}

private actor RecordingWakePublisher: UserSyncWakePublishing {
    private var wakes: [UserSyncWake] = []

    func publish(_ wake: UserSyncWake) {
        wakes.append(wake)
    }

    func snapshot() -> [UserSyncWake] {
        wakes
    }
}

private struct FailingWakePublisher: UserSyncWakePublishing {
    func publish(_: UserSyncWake) async throws {
        throw RealtimePublicationBackpressure.peerRPCs
    }
}

private actor ConcurrencyTrackingWakePublisher: UserSyncWakePublishing {
    private let delay: Duration
    private var active = 0
    private var peak = 0
    private var completed = 0

    init(delay: Duration) {
        self.delay = delay
    }

    func publish(_: UserSyncWake) async throws {
        active += 1
        if active > peak { peak = active }
        defer {
            active -= 1
            completed += 1
        }
        try await Task.sleep(for: delay)
    }

    func stats() -> (maxConcurrent: Int, totalCompleted: Int) {
        (peak, completed)
    }
}

private actor FlakyWakePublisher: UserSyncWakePublishing {
    private let failAttempts: Int
    private var attempts = 0
    private var delivered: [UserSyncWake] = []

    init(failAttempts: Int) {
        self.failAttempts = failAttempts
    }

    func publish(_ wake: UserSyncWake) async throws {
        attempts += 1
        if attempts <= failAttempts {
            throw RealtimePublicationBackpressure.globalRPCs
        }
        delivered.append(wake)
    }

    func deliveredWakes() -> [UserSyncWake] {
        delivered
    }

    func totalAttempts() -> Int {
        attempts
    }
}

private actor GatedWakePublisher: UserSyncWakePublishing {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var delivered: [String] = []

    func publish(_ wake: UserSyncWake) async throws {
        if !entered {
            entered = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        if !released {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        delivered.append(wake.userID)
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func releaseAll() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func deliveredUserIDs() -> [String] {
        delivered
    }
}
