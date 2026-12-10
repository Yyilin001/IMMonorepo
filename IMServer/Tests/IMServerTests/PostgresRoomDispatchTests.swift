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
    @Test("CDC accounts for historical audiences atomically and replays without duplicate notifications")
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
                senderID: .init(uuid: senderUUID), directRecipientID: nil, mentionedUserIDs: [.init(uuid: memberThreeUUID)],
                mentionsEveryone: false, createdAtTimestamp: try .init(date: now))
            let delivery = try PostgresRoomCDCDelivery(database: owner)
            try await sourceSQL.raw("ALTER TABLE im.account_notification_outbox ADD CONSTRAINT injected_cdc_failure CHECK (false) NOT VALID").run()
            await #expect(throws: (any Error).self) { try await delivery.persist([fact]) }
            #expect(try await count("im.room_dispatch_progress", on: sourceSQL) == 0)
            #expect(try await count("im.user_state_event_receipts", on: sourceSQL) == 0)
            try await sourceSQL.raw("ALTER TABLE im.account_notification_outbox DROP CONSTRAINT injected_cdc_failure").run()

            try await sourceSQL.raw("ALTER TABLE im.room_dispatch_progress ADD CONSTRAINT injected_cdc_failure CHECK (false) NOT VALID").run()
            await #expect(throws: (any Error).self) { try await delivery.persist([fact]) }
            #expect(try await count("im.user_state_event_receipts", on: sourceSQL) == 0)
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 0)
            #expect(try await count("im.account_notification_outbox", on: sourceSQL) == 0)
            try await sourceSQL.raw("ALTER TABLE im.room_dispatch_progress DROP CONSTRAINT injected_cdc_failure").run()
            try await delivery.persist([fact])
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 2)
            let alert = try #require(try await sourceSQL.raw("SELECT user_id, is_mention FROM im.account_notification_outbox")
                .first(decoding: CDCAlertRow.self))
            #expect(alert.user_id == memberThreeUUID && alert.is_mention)

            // Model loss of the source checkpoint after the account effect
            // was durably applied and a push worker already consumed the alert.
            try await sourceSQL.raw("DELETE FROM im.account_notification_outbox").run()
            try await sourceSQL.raw("DELETE FROM im.room_dispatch_progress").run()
            try await delivery.persist([fact])
            try await delivery.persist([fact])
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 2)
            #expect(try await count("im.account_notification_outbox", on: sourceSQL) == 0)
        }
    }

    @Test("CDC acknowledges large rooms by watermark while retaining unfinished events")
    func cdcRoomDispatchPagedRetention() async throws {
        try await withForwardOwnerDatabases(mode: .large) { _, owner, _, sourceSQL, room in
            let roomID = try #require(room.uuidValue)
            try await sourceSQL.raw("""
                INSERT INTO im.room_memberships(room_id,user_id,joined_revision)
                SELECT \(bind: roomID),gen_random_uuid(),0 FROM generate_series(1,127)
                """).run()
            let now = Date(), event = UUID()
            try await sourceSQL.raw("""
                INSERT INTO im.room_events (event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at)
                VALUES (\(bind: event),\(bind: roomID),1,'membership_changed','\\x01'::bytea,0,\(bind: now))
                """).run()
            try await sourceSQL.raw("""
                UPDATE im.rooms SET room_sequence=2,log_trimmed_through_room_sequence=2 WHERE room_id=\(bind: roomID)
                """).run()
            let delivery = try PostgresRoomCDCDelivery(database: owner)
            let fact = RoomDispatchFact(eventID: event, messageID: nil, roomID: room, roomSequence: 1, membershipRevision: 0,
                senderID: nil, directRecipientID: nil, mentionedUserIDs: [], mentionsEveryone: false,
                createdAtTimestamp: try .init(date: now))
            try await delivery.persist([fact])
            #expect(try await count("im.room_dispatch_progress WHERE pending_through=1 AND delivered_through=0", on: sourceSQL) == 1)
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 0)

            @Sendable func trim(_ tx: any Database) async throws {
                let sql = try #require(tx as? any SQLDatabase)
                try await sql.raw("SET LOCAL im.retention_trim='on'").run()
                try await sql.raw("DELETE FROM im.room_events WHERE event_id=\(bind: event)").run()
            }
            await #expect(throws: (any Error).self) { try await owner.transaction { try await trim($0) } }
            #expect(try await delivery.drainPendingPages(after: nil).completed == 1)
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 128)
            await #expect(throws: (any Error).self) { try await owner.transaction { try await trim($0) } }
            #expect(try await delivery.drainPendingPages(after: nil).completed == 1)
            #expect(try await count("im.user_sync_log", on: sourceSQL) == 130)
            #expect(try await count("im.account_notification_outbox", on: sourceSQL) == 0)
            try await owner.transaction { try await trim($0) }
            #expect(try await count("im.room_events", on: sourceSQL) == 0)
        }
    }

    @Test("large group folds ordinary sends without crossing pinned pages, mention or membership boundaries")
    func cdcRoomDispatchCoalescesLargeGroup() async throws {
        try await withForwardOwnerDatabases(mode: .large) { _, owner, _, sql, room in
            let roomID = try #require(room.uuidValue)
            let newMember = UUID()
            try await sql.raw("""
                UPDATE im.room_memberships SET left_revision=2
                WHERE room_id=\(bind: roomID) AND user_id=\(bind: memberTwoUUID)
                """).run()
            try await sql.raw("""
                INSERT INTO im.room_memberships(room_id,user_id,joined_revision)
                SELECT \(bind: roomID),gen_random_uuid(),0 FROM generate_series(1,127)
                UNION ALL SELECT \(bind: roomID),\(bind: newMember),2
                """).run()
            let delivery = try PostgresRoomCDCDelivery(database: owner)
            let timestamp = try PersistenceTimestamp(date: .now)
            @discardableResult
            func append(_ sequences: ClosedRange<Int64>, revision: Int64, mention: UUID? = nil,
                        observed: Bool = true) async throws -> [RoomDispatchFact] {
                var facts: [RoomDispatchFact] = []
                for sequence in sequences {
                    let event = UUID(), message = UUID()
                    let mentions = mention.map { [$0] } ?? []
                    try await sql.raw("""
                        INSERT INTO im.message_send_completions
                            (room_id,sender_user_id,client_message_id,fingerprint_version,request_fingerprint,message_id,event_id,
                             room_sequence,timeline_sequence,accepted_membership_revision,group_capacity_class,dispatch_mentioned_user_ids,created_at)
                        VALUES (\(bind: roomID),\(bind: senderUUID),gen_random_uuid(),3,decode(repeat('00',32),'hex'),\(bind: message),\(bind: event),
                                \(bind: sequence),\(bind: sequence),\(bind: revision),'large',\(bind: mentions),\(bind: timestamp))
                        """).run()
                    facts.append(.init(eventID: event, messageID: message, roomID: room, roomSequence: UInt64(sequence),
                        membershipRevision: UInt64(revision), senderID: .init(uuid: senderUUID), directRecipientID: nil,
                        groupCapacityClass: .large, mentionedUserIDs: Set(mentions.map(UserID.init(uuid:))),
                        mentionsEveryone: false, createdAtTimestamp: timestamp))
                }
                try await sql.raw("""
                    UPDATE im.rooms SET room_sequence=greatest(room_sequence,\(bind: sequences.upperBound))
                    WHERE room_id=\(bind: roomID)
                    """).run()
                if observed { try await delivery.persist(facts) }
                return facts
            }

            let first = try await append(1...1, revision: 0, observed: false)
            #expect(try await delivery.discoverLargeRooms(after: nil).scheduled == 1)
            let second = try await append(2...2, revision: 0, observed: false)
            #expect(try await count("im.user_sync_log", on: sql) == 0)
            try await sql.raw("""
                ALTER TABLE im.room_dispatch_progress ADD CONSTRAINT test_page_claim
                CHECK (active_sequence IS NULL) NOT VALID
                """).run()
            #expect(try await delivery.drainPendingPages(after: nil).failed == 1)
            #expect(try await count("im.user_sync_log", on: sql) == 0)
            #expect(try await count("im.room_dispatch_progress WHERE pending_through=1 AND active_sequence IS NULL", on: sql) == 1)
            try await sql.raw("ALTER TABLE im.room_dispatch_progress DROP CONSTRAINT test_page_claim").run()
            #expect(try await delivery.drainPendingPages(after: nil).completed == 1)
            #expect(try await count("im.room_dispatch_progress WHERE pending_through=2 AND active_sequence=2", on: sql) == 1)
            try await append(3...3, revision: 0)
            let mention = try await append(4...4, revision: 0, mention: memberThreeUUID, observed: false)
            let nextRevision = try await append(5...6, revision: 1, observed: false)
            #expect(try await delivery.drainPendingPages(after: nil).completed == 1)
            struct CDCSyncPayloadRow: Decodable { let user_id: UUID; let payload: Data }
            let earlyLogs = try await sql.raw("SELECT user_id, payload FROM im.user_sync_log").all(decoding: CDCSyncPayloadRow.self)
            let pinnedCount = try earlyLogs.filter {
                try IMPersonalSyncPayload(serializedBytes: $0.payload).roomHead.roomSequence == 2
            }.count
            #expect(pinnedCount == 130)
            #expect(try earlyLogs.filter {
                try IMPersonalSyncPayload(serializedBytes: $0.payload).roomHead.roomSequence == 1
            }.isEmpty)
            for _ in 0..<2 { #expect(try await delivery.drainPendingPages(after: nil).completed == 1) }
            #expect(try await delivery.drainPendingPages(after: nil).completed == 0)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=3 AND pending_through=3", on: sql) == 1)
            #expect(try await count("im.account_notification_outbox", on: sql) == 0)

            let control = UUID()
            try await sql.raw("""
                INSERT INTO im.room_events(event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at)
                VALUES(\(bind: control),\(bind: roomID),7,'membership_changed','\\x01'::bytea,2,\(bind: timestamp))
                """).run()
            let controlFact = RoomDispatchFact(eventID: control, messageID: nil, roomID: room, roomSequence: 7, membershipRevision: 2,
                senderID: nil, directRecipientID: nil, mentionedUserIDs: [], mentionsEveryone: false, createdAtTimestamp: timestamp)
            let eighth = try await append(8...8, revision: 2, observed: false)
            let ninth = try await append(9...9, revision: 2, observed: false)
            let eleventh = try await append(11...11, revision: 2, observed: false)
            for _ in 0..<4 {
                #expect(try await delivery.discoverLargeRooms(after: nil).scheduled == 1)
                for _ in 0..<2 { #expect(try await delivery.drainPendingPages(after: nil).completed == 1) }
            }
            #expect(try await delivery.drainPendingPages(after: nil).completed == 0)
            #expect(try await count("im.user_sync_log", on: sql) == 6 * 130)
            let receiptRows = try await sql.raw("""
                SELECT user_id, payload
                FROM im.user_sync_log
                WHERE user_id IN (\(bind: memberTwoUUID),\(bind: newMember)) ORDER BY user_sync_sequence
                """).all(decoding: CDCSyncPayloadRow.self)
            let receipts = try receiptRows.map {
                CDCAppliedGroupHead(user_id: $0.user_id, sequence: Int64(try IMPersonalSyncPayload(serializedBytes: $0.payload).roomHead.roomSequence))
            }
            #expect(receipts.filter { $0.user_id == memberTwoUUID }.map(\.sequence) == [2, 3, 4, 6])
            #expect(receipts.filter { $0.user_id == newMember }.map(\.sequence) == [7, 9])
            let alerts = try await sql.raw("SELECT user_id,is_mention FROM im.account_notification_outbox").all(decoding: CDCAlertRow.self)
            #expect(alerts.count == 1 && alerts.first?.user_id == memberThreeUUID && alerts.first?.is_mention == true)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=9 AND pending_through=9", on: sql) == 1)
            try await delivery.persist(first + second + mention + nextRevision + [controlFact] + eighth + ninth)
            #expect(try await delivery.drainPendingPages(after: nil).completed == 0)
            #expect(try await count("im.user_sync_log", on: sql) == 6 * 130)
            #expect(try await count("im.account_notification_outbox", on: sql) == 1)
            #expect(try await delivery.discoverLargeRooms(after: nil).scheduled == 0)
            let tenth = try await append(10...10, revision: 2, observed: false)
            #expect(try await delivery.discoverLargeRooms(after: nil).scheduled == 1)
            for _ in 0..<2 { #expect(try await delivery.drainPendingPages(after: nil).completed == 1) }
            try await delivery.persist(tenth + eleventh)
            #expect(try await count("im.room_dispatch_progress WHERE delivered_through=11 AND pending_through=11", on: sql) == 1)
            #expect(try await count("im.user_sync_log", on: sql) == 7 * 130)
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

private struct CDCAlertRow: Decodable { let user_id: UUID; let is_mention: Bool }
private struct CDCAppliedGroupHead: Decodable { let user_id: UUID; let sequence: Int64 }
private struct CDCReadyRow: Decodable { let ready: Bool }
