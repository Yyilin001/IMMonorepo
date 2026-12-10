@testable import IMServerInfrastructure
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import IMServerContracts
import SQLKit
import SwiftProtobuf
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("CDC accounts for historical audiences atomically, emits post-commit wakes, and replays without duplicates")
    func cdcRoomDispatchAccountDelivery() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { _, owner, _, sourceSQL, room in
            let now = Date(), roomID = try #require(room.uuidValue)
            try await sourceSQL.raw("""
                UPDATE im.room_memberships SET left_revision=2 WHERE room_id=\(bind: roomID) AND user_id=\(bind: memberTwoUUID)
                """).run()
            try await sourceSQL.raw("""
                INSERT INTO im.room_memberships(room_id,user_id,joined_revision) VALUES (\(bind: roomID),\(bind: memberTwoUUID),5)
                """).run()
            let fact = RoomDispatchFact(eventID: UUID(), messageID: UUID(), roomID: room, roomSequence: 1, membershipRevision: 3,
                senderID: .init(uuid: senderUUID), directRecipientID: nil, groupCapacityClass: .standard,
                mentionedUserIDs: [.init(uuid: memberThreeUUID)],
                mentionsEveryone: false, createdAtTimestamp: try .init(date: now))
            let wakeSpy = CDCTestWakeRecorder()
            let broadcaster = UserSyncWakeBroadcaster(wakeSpy)
            let delivery = try PostgresRoomCDCDelivery(database: owner, wakePublisher: broadcaster)
            try await sourceSQL.raw("ALTER TABLE im.account_notification_outbox ADD CONSTRAINT injected_cdc_failure CHECK (false) NOT VALID").run()
            await #expect(throws: (any Error).self) { try await delivery.persist([fact]) }
            #expect(try await count("im.room_dispatch_progress", on: sourceSQL) == 0)
            #expect(try await count("im.user_state_event_receipts", on: sourceSQL) == 0)
            #expect(await wakeSpy.snapshot().isEmpty)
            try await sourceSQL.raw("ALTER TABLE im.account_notification_outbox DROP CONSTRAINT injected_cdc_failure").run()

            try await sourceSQL.raw("ALTER TABLE im.room_dispatch_progress ADD CONSTRAINT injected_cdc_failure CHECK (false) NOT VALID").run()
            await #expect(throws: (any Error).self) { try await delivery.persist([fact]) }
            #expect(try await count("im.user_state_event_receipts", on: sourceSQL) == 0)
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 0)
            #expect(try await count("im.account_notification_outbox", on: sourceSQL) == 0)
            #expect(await wakeSpy.snapshot().isEmpty)
            try await sourceSQL.raw("ALTER TABLE im.room_dispatch_progress DROP CONSTRAINT injected_cdc_failure").run()
            try await delivery.persist([fact])
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 2)
            let alert = try #require(try await sourceSQL.raw("SELECT user_id, is_mention FROM im.account_notification_outbox")
                .first(decoding: CDCAlertRow.self))
            #expect(alert.user_id == memberThreeUUID && alert.is_mention)
            let committedWakes = await wakeSpy.snapshot()
            #expect(Set(committedWakes.map(\.userID)) == [
                senderUUID.uuidString.lowercased(),
                memberThreeUUID.uuidString.lowercased(),
            ])
            #expect(committedWakes.allSatisfy { $0.highWatermark == 1 })

            // Model loss of the source checkpoint after the account effect
            // was durably applied and a push worker already consumed the alert.
            try await sourceSQL.raw("DELETE FROM im.account_notification_outbox").run()
            try await sourceSQL.raw("DELETE FROM im.room_dispatch_progress").run()
            try await delivery.persist([fact])
            try await delivery.persist([fact])
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 2)
            #expect(try await count("im.account_notification_outbox", on: sourceSQL) == 0)
            #expect(await wakeSpy.snapshot().count == 2)
        }
    }

    @Test("CDC acknowledges large-group retention watermarks across @everyone paging and pure read-diffusion events")
    func cdcRoomDispatchPagedRetention() async throws {
        try await withForwardOwnerDatabases(mode: .large) { _, owner, _, sourceSQL, room in
            let roomID = try #require(room.uuidValue)
            try await sourceSQL.raw("""
                INSERT INTO im.room_memberships(room_id,user_id,joined_revision)
                SELECT \(bind: roomID),gen_random_uuid(),0 FROM generate_series(1,127)
                """).run()
            let now = Date(), timestamp = try PersistenceTimestamp(date: now)
            let everyoneEvent = UUID(), everyoneMessage = UUID(), controlEvent = UUID()
            try await sourceSQL.raw("""
                INSERT INTO im.message_send_completions
                    (room_id,sender_user_id,client_message_id,fingerprint_version,request_fingerprint,message_id,event_id,
                     room_sequence,timeline_sequence,accepted_membership_revision,group_capacity_class,dispatch_mentions_everyone,created_at)
                VALUES (\(bind: roomID),\(bind: senderUUID),gen_random_uuid(),3,decode(repeat('00',32),'hex'),
                        \(bind: everyoneMessage),\(bind: everyoneEvent),1,1,0,'large',true,\(bind: timestamp))
                """).run()
            try await sourceSQL.raw("""
                INSERT INTO im.room_events (event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at)
                VALUES (\(bind: controlEvent),\(bind: roomID),2,'membership_changed','\\x01'::bytea,0,\(bind: now))
                """).run()
            try await sourceSQL.raw("""
                UPDATE im.rooms SET room_sequence=3,log_trimmed_through_room_sequence=3 WHERE room_id=\(bind: roomID)
                """).run()
            let delivery = try PostgresRoomCDCDelivery(database: owner)
            let everyoneFact = RoomDispatchFact(eventID: everyoneEvent, messageID: everyoneMessage, roomID: room,
                roomSequence: 1, membershipRevision: 0, senderID: .init(uuid: senderUUID), directRecipientID: nil,
                groupCapacityClass: .large, mentionedUserIDs: [], mentionsEveryone: true, createdAtTimestamp: timestamp)
            let controlFact = RoomDispatchFact(eventID: controlEvent, messageID: nil, roomID: room,
                roomSequence: 2, membershipRevision: 0, senderID: nil, directRecipientID: nil,
                mentionedUserIDs: [], mentionsEveryone: false, createdAtTimestamp: timestamp)
            try await delivery.persist([everyoneFact, controlFact])
            #expect(try await count("im.room_dispatch_progress WHERE pending_through=2 AND delivered_through=0", on: sourceSQL) == 1)
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 0)

            @Sendable func trim(_ tx: any Database) async throws {
                let sql = try #require(tx as? any SQLDatabase)
                try await sql.raw("SET LOCAL im.retention_trim='on'").run()
                try await sql.raw("DELETE FROM im.room_events WHERE event_id=\(bind: controlEvent)").run()
            }
            await #expect(throws: (any Error).self) { try await owner.transaction { try await trim($0) } }
            // Page 1 (128 of 130 members) drains @everyone notifications with 0 user_sync_log writes.
            #expect(try await delivery.drainPendingPages(after: nil).completed == 1)
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 0)
            await #expect(throws: (any Error).self) { try await owner.transaction { try await trim($0) } }
            // Page 2 finishes @everyone (129 non-sender notifications total, 0 user_sync_log writes).
            #expect(try await delivery.drainPendingPages(after: nil).completed == 1)
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 0)
            #expect(try await count("im.account_notification_outbox", on: sourceSQL) == 129)
            await #expect(throws: (any Error).self) { try await owner.transaction { try await trim($0) } }
            // Next step fast-forwards the trailing non-message room_event in O(1) with 0 user_sync_log writes.
            #expect(try await delivery.drainPendingPages(after: nil).completed == 1)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=2 AND pending_through=2", on: sourceSQL) == 1)
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 0)
            #expect(try await count("im.account_notification_outbox", on: sourceSQL) == 129)
            try await owner.transaction { try await trim($0) }
            #expect(try await count("im.room_events", on: sourceSQL) == 0)
        }
    }

    @Test("mega-group pure read-diffusion skips room_head fanout for ordinary, control, and @everyone facts while delivering targeted @user mentions")
    func cdcRoomDispatchMegaGroupPureReadDiffusion() async throws {
        try await withForwardOwnerDatabases(mode: .large) { _, owner, _, sql, room in
            let roomID = try #require(room.uuidValue)
            let newMember = UUID()
            // Depart memberTwoUUID at revision 2 and populate >500 active members (523 active at rev >= 2).
            try await sql.raw("""
                UPDATE im.room_memberships SET left_revision=2
                WHERE room_id=\(bind: roomID) AND user_id=\(bind: memberTwoUUID)
                """).run()
            try await sql.raw("""
                INSERT INTO im.room_memberships(room_id,user_id,joined_revision)
                SELECT \(bind: roomID),gen_random_uuid(),0 FROM generate_series(1,520)
                UNION ALL SELECT \(bind: roomID),\(bind: newMember),2
                """).run()

            let wakeSpy = CDCTestWakeRecorder()
            let broadcaster = UserSyncWakeBroadcaster(wakeSpy)
            let delivery = try PostgresRoomCDCDelivery(database: owner, wakePublisher: broadcaster)
            let timestamp = try PersistenceTimestamp(date: .now)

            @discardableResult
            func append(_ sequences: ClosedRange<Int64>, revision: Int64, mentions: [UUID] = [],
                        everyone: Bool = false, observed: Bool = true) async throws -> [RoomDispatchFact] {
                var facts: [RoomDispatchFact] = []
                for sequence in sequences {
                    let event = UUID(), message = UUID()
                    try await sql.raw("""
                        INSERT INTO im.message_send_completions
                            (room_id,sender_user_id,client_message_id,fingerprint_version,request_fingerprint,message_id,event_id,
                             room_sequence,timeline_sequence,accepted_membership_revision,group_capacity_class,
                             dispatch_mentioned_user_ids,dispatch_mentions_everyone,created_at)
                        VALUES (\(bind: roomID),\(bind: senderUUID),gen_random_uuid(),3,decode(repeat('00',32),'hex'),
                                \(bind: message),\(bind: event),\(bind: sequence),\(bind: sequence),\(bind: revision),
                                'large',\(bind: mentions),\(bind: everyone),\(bind: timestamp))
                        """).run()
                    facts.append(.init(eventID: event, messageID: message, roomID: room, roomSequence: UInt64(sequence),
                        membershipRevision: UInt64(revision), senderID: .init(uuid: senderUUID), directRecipientID: nil,
                        groupCapacityClass: .large, mentionedUserIDs: Set(mentions.map(UserID.init(uuid:))),
                        mentionsEveryone: everyone, createdAtTimestamp: timestamp))
                }
                try await sql.raw("""
                    UPDATE im.rooms SET room_sequence=greatest(room_sequence,\(bind: sequences.upperBound))
                    WHERE room_id=\(bind: roomID)
                    """).run()
                if observed { try await delivery.persist(facts) }
                return facts
            }

            // 1. Ordinary message in a 520+ member .large group -> 0 user_sync_log rows, 0 notifications, delivered_through == 1 in 1 inline step.
            try await append(1...1, revision: 0, observed: true)
            #expect(try await count("im.user_sync_log WHERE projection_kind='room_head'", on: sql) == 0)
            #expect(try await count("im.account_notification_outbox", on: sql) == 0)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=1 AND pending_through=1 AND active_sequence IS NULL", on: sql) == 1)
            #expect(try await delivery.drainPendingPages(after: nil).completed == 0)
            #expect(await wakeSpy.snapshot().isEmpty)

            // Non-message room_events row in a .large group -> 0 user_sync_log rows, 0 notifications, delivered_through == 2 in 1 inline step.
            let controlEvent = UUID()
            try await sql.raw("""
                INSERT INTO im.room_events(event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at)
                VALUES(\(bind: controlEvent),\(bind: roomID),2,'membership_changed','\\x01'::bytea,2,\(bind: timestamp))
                """).run()
            try await sql.raw("UPDATE im.rooms SET room_sequence=2 WHERE room_id=\(bind: roomID)").run()
            let controlFact = RoomDispatchFact(eventID: controlEvent, messageID: nil, roomID: room, roomSequence: 2,
                membershipRevision: 2, senderID: nil, directRecipientID: nil, mentionedUserIDs: [],
                mentionsEveryone: false, createdAtTimestamp: timestamp)
            try await delivery.persist([controlFact])
            #expect(try await count("im.user_sync_log", on: sql) == 0)
            #expect(try await count("im.account_notification_outbox", on: sql) == 0)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=2 AND pending_through=2", on: sql) == 1)

            // Unobserved ordinary messages (3..4) fast-forward via discoverLargeRooms without paging 520+ members,
            // and stop cleanly before an uncommitted sequence gap (6 committed while 5 is still missing).
            try await append(3...4, revision: 2, observed: false)
            let sixth = try await append(6...6, revision: 2, observed: false)
            #expect(try await delivery.discoverLargeRooms(after: nil).scheduled == 0)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=4 AND pending_through=4", on: sql) == 1)
            #expect(try await count("im.user_sync_log", on: sql) == 0)

            // 2. Explicit @user mention in a 520+ member .large group (mentioning active memberThreeUUID and departed memberTwoUUID):
            // ONLY active memberThreeUUID gets room_head (isMention = true) + notification + post-commit UserSyncWake!
            let mention = try await append(5...5, revision: 2, mentions: [memberThreeUUID, memberTwoUUID], observed: true)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=5 AND pending_through=5", on: sql) == 1)
            #expect(try await count("im.user_sync_log", on: sql) == 1)
            struct CDCSyncPayloadRow: Decodable { let user_id: UUID; let payload: Data }
            let mentionLog = try #require(try await sql.raw("SELECT user_id, payload FROM im.user_sync_log").first(decoding: CDCSyncPayloadRow.self))
            let decodedHead = try IMPersonalSyncPayload(serializedBytes: mentionLog.payload).roomHead
            #expect(mentionLog.user_id == memberThreeUUID)
            #expect(decodedHead.roomSequence == 5 && decodedHead.isMention)
            let mentionAlerts = try await sql.raw("SELECT user_id, is_mention FROM im.account_notification_outbox").all(decoding: CDCAlertRow.self)
            #expect(mentionAlerts.count == 1 && mentionAlerts.first?.user_id == memberThreeUUID && mentionAlerts.first?.is_mention == true)
            #expect(await wakeSpy.snapshot() == [
                UserSyncWake(userID: memberThreeUUID.uuidString.lowercased(), highWatermark: 1)
            ])

            // Persist seq 6 (ordinary) -> advances delivered_through to 6 with 0 additional sync log or notification rows.
            try await delivery.persist(sixth)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=6 AND pending_through=6", on: sql) == 1)
            #expect(try await count("im.user_sync_log", on: sql) == 1)
            #expect(try await count("im.account_notification_outbox", on: sql) == 1)

            // 3. @everyone in a 523-member .large group (sender + memberThree + newMember + 520 generated = 523 active; 522 non-senders):
            // 0 'room_head' rows written to user_sync_log, while all 522 non-sender active members receive account_notification_outbox rows across 5 pages!
            let everyone = try await append(7...7, revision: 2, everyone: true, observed: true)
            let everyoneEvent = try #require(everyone.first?.eventID)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=6 AND pending_through=7", on: sql) == 1)
            var totalPages = 0
            while true {
                let pageResult = try await delivery.drainPendingPages(after: nil)
                if pageResult.completed == 0 { break }
                totalPages += pageResult.completed
            }
            #expect(totalPages == 5)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=7 AND pending_through=7 AND active_sequence IS NULL", on: sql) == 1)
            // Zero new user_sync_log or user_sync_sequences rows from @everyone across 523 members!
            #expect(try await count("im.user_sync_log", on: sql) == 1)
            #expect(try await count("im.user_sync_sequences", on: sql) == 1)
            #expect(try await count("im.account_notification_outbox WHERE source_event_id='\(everyoneEvent.uuidString)'::uuid AND is_mention", on: sql) == 522)
            #expect(await wakeSpy.snapshot().count == 1)

            // Replaying already-delivered facts (mention + @everyone) is completely idempotent.
            try await delivery.persist(mention + everyone)
            #expect(try await delivery.drainPendingPages(after: nil).completed == 0)
            #expect(try await count("im.user_sync_log", on: sql) == 1)
            #expect(try await count("im.account_notification_outbox WHERE source_event_id='\(everyoneEvent.uuidString)'::uuid", on: sql) == 522)
            #expect(await wakeSpy.snapshot().count == 1)
        }
    }

    @Test("readiness rejects missing CDC cursor index and broken notification lease shape")
    func roomDispatchSchemaContract() async throws {
        try await withSeededRoom { database, sql in
            try await SchemaReadiness.verify(database: database)
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let contract = try String(contentsOf: root.appending(path: "IM/scripts/current_schema_contract.sql"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ";"))
            #expect(try await sql.raw("SELECT * FROM (\(unsafeRaw: contract)) contract(ready)")
                .first(decoding: CDCReadyRow.self)?.ready == true)
            try await sql.raw("DROP INDEX im.room_dispatch_progress_pending_idx").run()
            await #expect(throws: SchemaReadinessError.unavailableTable("im.room_dispatch[contract]")) {
                try await SchemaReadiness.verify(database: database)
            }
            try await sql.raw("""
                CREATE INDEX room_dispatch_progress_pending_idx ON im.room_dispatch_progress (room_id)
                WHERE (pending_through,pending_event_id)>(delivered_through,delivered_event_id)
                """).run()
            try await SchemaReadiness.verify(database: database)
            try await sql.raw("ALTER TABLE im.account_notification_outbox DROP COLUMN claim_token CASCADE").run()
            await #expect(throws: SchemaReadinessError.unavailableTable("im.room_dispatch[contract]")) {
                try await SchemaReadiness.verify(database: database)
            }
        }
    }
}

private actor CDCTestWakeRecorder: UserSyncWakePublishing {
    private var wakes: [UserSyncWake] = []
    func publish(_ wake: UserSyncWake) { wakes.append(wake) }
    func snapshot() -> [UserSyncWake] { wakes }
}

private struct CDCAlertRow: Decodable { let user_id: UUID; let is_mention: Bool }
private struct CDCReadyRow: Decodable { let ready: Bool }
