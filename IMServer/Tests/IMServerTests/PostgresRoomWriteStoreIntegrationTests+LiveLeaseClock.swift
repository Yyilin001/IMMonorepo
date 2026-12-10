import Foundation
import FluentKit
import IMCore
import SQLKit
import Synchronization
import Testing
@testable import IMServerContracts
@testable import IMServerInfrastructure

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("merged presence admission enforces concurrent user limits, expired replacement and privacy")
    func mergedPresenceAdmissionPreservesLimits() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(), device = UUID()
            try await sql.raw("INSERT INTO im.auth_devices (user_id,device_id,created_at,last_active_at) VALUES (\(bind:senderUUID),\(bind:device),\(bind:now),\(bind:now))").run()
            try await sql.raw("INSERT INTO im.user_live_activity_preferences (user_id,allows_online_presence,allows_typing_indicators,updated_at) VALUES (\(bind:senderUUID),FALSE,TRUE,\(bind:now))").run()
            let identity = AuthenticatedConnection(userID: senderID, deviceID: .init(uuid: device), capabilityProfile: "base")
            let store = try PostgresLiveActivityStore(database: database)
            let policy = AuthenticatedConnectionAdmissionPolicy(maximumConnectionsPerDevice: 2, maximumConnectionsPerUser: 2)
            let accepted = try await withThrowingTaskGroup(of: Bool.self, returning: Int.self) { group in
                for _ in 0..<32 {
                    group.addTask {
                        let refresh = try await store.admitConnectionRefresh(identity: identity, connectionID: UUID(),
                            publicationSuppressed: false, policy: policy, now: now)
                        guard case .accepted = refresh.outcome else { return false }
                        #expect(!refresh.allowsOnlinePresence)
                        return true
                    }
                }
                var count = 0
                for try await admitted in group where admitted { count += 1 }
                return count
            }
            #expect(accepted == 2)
            try store.presenceLeases.updateUserLeasesExpiryForTesting(
                userID: senderID,
                expiresAt: Date().addingTimeInterval(-1)
            )
            let replacement = UUID()
            for _ in 0..<2 {
                let refresh = try await store.admitConnectionRefresh(identity: identity, connectionID: replacement,
                    publicationSuppressed: true, policy: policy, now: now)
                guard case .accepted = refresh.outcome else { Issue.record("replacement must be accepted"); return }
                #expect(!refresh.allowsOnlinePresence)
            }
            #expect(store.presenceLeases.leaseSnapshotsForTesting(userID: senderID).count == 1)
        }
    }

    @Test("Presence renewal samples server time under stripe lock and never revives expired leases")
    func liveLeaseUsesLockedDatabaseClockAndConfirmedRemaining() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(), device = UUID(), connection = UUID()
            let clock = Mutex(now)
            try await sql.raw("INSERT INTO im.auth_devices (user_id,device_id,created_at,last_active_at) VALUES (\(bind:senderUUID),\(bind:device),\(bind:now),\(bind:now))").run()
            let identity = AuthenticatedConnection(userID: senderID, deviceID: .init(uuid: device), capabilityProfile: "base")
            let presenceLeases = try InMemoryLivePresenceStore(onlineLease: 90, clock: { clock.withLock { $0 } })
            let store = try PostgresLiveActivityStore(database: database, onlineLease: 90, presenceLeases: presenceLeases)
            let admitted = try await store.admitConnectionRefresh(identity: identity, connectionID: connection,
                publicationSuppressed: false, policy: .init(maximumConnectionsPerDevice: 2, maximumConnectionsPerUser: 8),
                now: now.addingTimeInterval(-3_600))
            let remaining = try #require(admitted.remainingLeaseSeconds)
            #expect(remaining > 89 && remaining <= 90.001)
            guard case .accepted(let expiry) = admitted.outcome else { Issue.record("Expected confirmed admission"); return }
            #expect(expiry > now.addingTimeInterval(80)) // Input wall clock is not the authority.

            // Advance authoritative server clock past expiry while caller still supplies a stale historical timestamp.
            clock.withLock { $0 = expiry.addingTimeInterval(1) }
            let result = try await store.renewConnections([
                .init(identity: identity, connectionID: connection, now: now.addingTimeInterval(-3_600))
            ])
            #expect(result[connection]?.outcome == .rejected)
            #expect(result[connection]?.remainingLeaseSeconds == nil)
            let snapshot = try #require(presenceLeases.leaseSnapshotsForTesting(userID: senderID).first { $0.connectionID == connection })
            let currentMicros = try PersistenceTimestamp(date: clock.withLock { $0 }).microseconds
            #expect(snapshot.expiresAtMicroseconds < currentMicros)

            let replacement = try await store.admitConnectionRefresh(identity: identity, connectionID: UUID(),
                publicationSuppressed: false, policy: .init(maximumConnectionsPerDevice: 2, maximumConnectionsPerUser: 8), now: now)
            #expect((replacement.remainingLeaseSeconds ?? 0) > 89)
        }
    }
}
