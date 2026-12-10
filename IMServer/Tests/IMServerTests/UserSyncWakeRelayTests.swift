@testable import IMServerApplication
@testable import IMServerContracts
@testable import IMServerInfrastructure
import Foundation
import IMCore
import SQLKit
import Testing

@Suite("User sync wake relay")
struct UserSyncWakeRelayTests {
    @Test("personal sync wake shares typed capacity retry without changing generic backoff",
          arguments: [false, true])
    func userSyncWakeSharesTypedBackpressurePolicy(backpressure: Bool) async throws {
        let userID = "00000000-0000-0000-0000-000000000d44"
        let store = UserSyncWakeStoreFake(userID: userID, attempt: 6)
        let relay = UserSyncWakeRelay(store: store,
            publisher: ControlledUserSyncWakePublisher(backpressure: backpressure),
            now: { Date(timeIntervalSince1970: 1_000) })
        #expect(try await relay.runOnce(limit: 1) == .init(claimed: 1, published: 0, retryScheduled: 1))
        let delay = try #require(await store.retryDate()).timeIntervalSince1970 - 1_000
        #expect(backpressure ? (delay >= 1 && delay <= 2) : delay == 30)
        #expect(await store.publicationCount() == 0)
    }

}

private enum UserSyncWakePublisherError: Error { case unavailable }

private actor UserSyncWakeStoreFake: UserSyncWakeStore {
    private let lease: UserSyncWakeLease
    private var retryAt: Date?
    private var published = 0
    init(userID: String, attempt: Int) {
        lease = .init(wake: .init(userID: userID, highWatermark: 12),
            revision: 1, claimToken: UUID(), attempt: attempt)
    }
    func claimPending(now: Date, leaseDuration: TimeInterval, limit: Int) -> [UserSyncWakeLease] { [lease] }
    func markPublished(_ leases: [UserSyncWakeLease]) { published += leases.count }
    func scheduleRetry(_ lease: UserSyncWakeLease, nextAttemptAt: Date) { retryAt = nextAttemptAt }
    func retryDate() -> Date? { retryAt }
    func publicationCount() -> Int { published }
}

private struct ControlledUserSyncWakePublisher: UserSyncWakePublishing {
    let backpressure: Bool
    func publish(_: UserSyncWake) async throws {
        if backpressure { throw RealtimePublicationBackpressure.peerRPCs }
        throw UserSyncWakePublisherError.unavailable
    }
}

extension UserSyncWakeRelayTests {
    @Test("relay confirms bounded cohorts and never confirms failed publications")
    func boundedConfirmationCohorts() async throws {
        let fixture = WakeCohortFixture()
        let report = try await UserSyncWakeRelay(store: fixture, publisher: fixture).runOnce(limit: 513)
        #expect(report == .init(claimed: 513, published: 512, retryScheduled: 1))
        #expect(await fixture.batchSizes == [255, 256, 1])
        #expect(await fixture.confirmed == Set((0..<513).filter { $0 != 2 }.map(String.init)))
    }

    @Test("PostgresUserSyncWakeStore claims pending and expired-leased rows and batch-deletes published wakes",
          .enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func postgresUserSyncWakeStoreUnionClaimAndBatchMarkPublished() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let store = try PostgresUserSyncWakeStore(database: database, schema: schema)
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let u1 = UUID(), u2 = UUID(), u3 = UUID(), uMissing = UUID()
            for (u, seq) in [(u1, 10), (u2, 25), (u3, 40)] {
                try await sql.raw("INSERT INTO \(unsafeRaw: schema).user_sync_sequences(user_id, next_sequence) VALUES (\(bind: u), \(bind: seq))").run()
            }
            try await sql.raw("""
                INSERT INTO \(unsafeRaw: schema).user_sync_wake_outbox
                    (user_id, target_user_sequence, revision, state, lease_token, lease_expires_at, attempt_count, next_attempt_at, updated_at)
                VALUES
                    (\(bind: u1), 9, 1, 'pending', NULL, NULL, 0, \(bind: now.addingTimeInterval(-5)), \(bind: now.addingTimeInterval(-5))),
                    (\(bind: u2), 20, 3, 'leased', \(bind: UUID()), \(bind: now.addingTimeInterval(-1)), 1, \(bind: now.addingTimeInterval(-20)), \(bind: now.addingTimeInterval(-20))),
                    (\(bind: u3), 40, 2, 'leased', \(bind: UUID()), \(bind: now.addingTimeInterval(30)), 1, \(bind: now), \(bind: now))
                """).run()

            let watermarks = try await store.highWatermarks(userIDs: [UserID(uuid: u1), UserID(uuid: u2), UserID(uuid: uMissing)])
            #expect(watermarks[UserID(uuid: u1)] == 10)
            #expect(watermarks[UserID(uuid: u2)] == 25)
            #expect(watermarks[UserID(uuid: uMissing)] == 0)

            let claimed = try await store.claimPending(now: now, leaseDuration: 15, limit: 8)
            #expect(claimed.count == 2)
            #expect(Set(claimed.map(\.wake.userID)) == [u1.uuidString.lowercased(), u2.uuidString.lowercased()])
            #expect(claimed.first { $0.wake.userID == u1.uuidString.lowercased() }?.wake.highWatermark == 10)
            #expect(claimed.first { $0.wake.userID == u2.uuidString.lowercased() }?.wake.highWatermark == 25)

            try await store.markPublished(claimed)
            struct RemainingCount: Decodable { let count: Int }
            let remaining = try #require(try await sql.raw("SELECT COUNT(*)::int AS count FROM \(unsafeRaw: schema).user_sync_wake_outbox").first(decoding: RemainingCount.self))
            #expect(remaining.count == 1)
        }
    }
}

private actor WakeCohortFixture: UserSyncWakeStore, UserSyncWakePublishing {
    var batchSizes: [Int] = []
    var confirmed = Set<String>()
    func claimPending(now: Date, leaseDuration: TimeInterval, limit: Int) -> [UserSyncWakeLease] {
        (0..<513).map { .init(wake: .init(userID: String($0), highWatermark: 1), revision: 1, claimToken: UUID(), attempt: 1) }
    }
    func publish(_ wake: UserSyncWake) throws {
        if wake.userID == "2" { throw UserSyncWakePublisherError.unavailable }
    }
    func markPublished(_ leases: [UserSyncWakeLease]) {
        batchSizes.append(leases.count)
        confirmed.formUnion(leases.map(\.wake.userID))
    }
    func scheduleRetry(_ lease: UserSyncWakeLease, nextAttemptAt: Date) {}
}
