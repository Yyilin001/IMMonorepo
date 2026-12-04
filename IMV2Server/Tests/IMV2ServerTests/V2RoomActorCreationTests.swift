@testable import IMV2ServerApplication
@testable import IMV2ServerContracts
import FluentKit
import FluentPostgresDriver
import Foundation
import IMV2ActorContracts
import IMV2Core
@testable import IMV2Server
@testable import IMV2ServerInfrastructure
import SQLKit
import Testing

extension PostgresV2RoomWriteStoreIntegrationTests {
    @Test("D4 bootstrap replays fixed room ID and recovers staged finalize",
          .enabled(if: ProcessInfo.processInfo.environment["IMV2_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func v2RoomActorCreationFixedIdentityAndFinalizeRecovery() async throws {
        try await withRoomWriteSchema(maxConnectionsPerEventLoop: 4) { resources, sql in
            let database = resources.database(.psql)
            let actor = UserID(uuid: UUID()), member = UserID(uuid: UUID())
            try await sql.raw("""
                INSERT INTO im_v2.public_user_profiles
                    (user_id, public_handle, display_name, created_at, updated_at)
                VALUES (\(bind: actor.uuidValue!), 'd4_actor', 'D4 Actor', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP),
                       (\(bind: member.uuidValue!), 'd4_member', 'D4 Member', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
                """).run()
            try await sql.raw("""
                INSERT INTO im_v2.shard_admission_pools
                    (room_shard_id, capacity_profile_id, lease_id, generation, valid_until, command_window_limit)
                VALUES ('rooms-01', 'standard', \(bind: UUID()), 1,
                        CURRENT_TIMESTAMP + INTERVAL '1 hour', 1000)
                """).run()
            let profile = try V2CapacityProfile(id: "standard", limits: .init(
                maxEligibleMembers: 100, maxCommandsPerWindow: 1000, retryAfterSeconds: 1))
            let bootstrap = try V2RoomBootstrapDomainExecutor(shardID: "rooms-01",
                direct: PostgresV2DirectMessagingStore(database: database, identityReader: PostgresV2DirectRoomIdentityReader(database: database),
                    projectionDelivery: V2DiscardingUserShardProjectionDelivery()),
                group: PostgresV2GroupMessagingStore(database: database),
                capacityProfile: profile)
            let drop = D4BootstrapResponseDrop()
            let port = V2ActorCreationBootstrapPort(execute: { command, _ in
                let result = try await bootstrap.execute(command)
                if await drop.consume() { throw D4SimulatedResponseLoss() }
                return result
            }, stage: { intent, page, _ in
                try await bootstrap.stage(intent: intent, page: page)
            })
            let fixedNow = Date()
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            let groups = try PostgresV2GroupCreationOperationStore(database: database,
                roomShardID: "rooms-01", bootstrap: port, capacityProfile: profile)
            func groupIntent(title: String) throws -> V2GroupCreationIntent {
                try .init(identity: .init(accountID: actor, scope: .account(actor), operation: .groupRoom(.init(uuid: UUID()))),
                    title: title, capacityClass: .standard, initialMemberCount: 1,
                    audienceDigest: V2GroupCreationAudience.digest([member]), firstSubmissionDeadlineMilliseconds: UInt64(fixedNow.timeIntervalSince1970 * 1_000) + 600_000)
            }
            let group = try groupIntent(title: "Recovery Group")
            _ = try await groups.begin(group, now: fixedNow)
            _ = try await groups.append(.init(intent: group, offset: 0, memberUserIDs: [member]), now: fixedNow)
            await drop.arm()
            await #expect(throws: D4SimulatedResponseLoss.self) {
                _ = try await groups.finalize(group, now: fixedNow, deadline: deadline)
            }
            #expect(try await sql.raw("SELECT count(*)::bigint AS value FROM im_v2.rooms")
                .first(decoding: D4CountRow.self)?.value == 1)
            guard case .receipt(let recovered) = try await groups.recover(.init(intent: group, action: .query), now: fixedNow),
                  case .created(let recoveredRoom, _, _, _) = recovered.outcome else { throw V2GroupRoomCreationIntentStoreError.routeConflict }
            #expect(recovered.validates(intent: group))
            #expect(try await sql.raw("SELECT count(*)::bigint AS value FROM im_v2.rooms WHERE room_id = \(bind: recoveredRoom.uuidValue!)")
                .first(decoding: D4CountRow.self)?.value == 1)
            let direct = try PostgresV2DirectRoomOperationStore(database: database,
                routes: V2PostgresRoomShardRouter(database: database), roomShardID: "rooms-01", bootstrap: port)
            let command = try V2DirectRoomOperationCommand(actorUserID: actor, operationID: .init(uuid: UUID()),
                targetUserID: member, firstSubmissionDeadlineMilliseconds: UInt64(fixedNow.timeIntervalSince1970 * 1_000) + 600_000)
            let first = try await direct.submit(command, now: fixedNow, deadline: deadline)
            guard case .receipt(let opened) = first, case .opened = opened.outcome else { throw V2GroupRoomCreationIntentStoreError.routeConflict }
            #expect(opened.validates(command: command))
            #expect(try await direct.submit(command, now: fixedNow, deadline: deadline) == first)
            let staged = try groupIntent(title: "Staged Recovery")
            _ = try await groups.begin(staged, now: fixedNow)
            _ = try await groups.append(.init(intent: staged, offset: 0, memberUserIDs: [member]), now: fixedNow)
            await drop.arm()
            await #expect(throws: D4SimulatedResponseLoss.self) {
                _ = try await groups.finalize(staged, now: fixedNow, deadline: deadline)
            }
            // Recovery progresses the already frozen owner operation after its
            // original admission expires, rather than creating a new identity.
            guard case .receipt(let resumed) = try await groups.recover(.init(intent: staged, action: .closeIfAbsent), now: fixedNow.addingTimeInterval(601)),
                  case .created = resumed.outcome else { throw V2GroupRoomCreationIntentStoreError.routeConflict }
            #expect(resumed.validates(intent: staged))
            #expect(try await sql.raw("SELECT count(*)::bigint AS value FROM im_v2.rooms")
                .first(decoding: D4CountRow.self)?.value == 3)
        }
    }
}

private struct D4CountRow: Decodable { let value: Int64 }
private struct D4SimulatedResponseLoss: Error {}
private actor D4BootstrapResponseDrop {
    private var armed = false
    func arm() { armed = true }
    func consume() -> Bool { defer { armed = false }; return armed }
}
