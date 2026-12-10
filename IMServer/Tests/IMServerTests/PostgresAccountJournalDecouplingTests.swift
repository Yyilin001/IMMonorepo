@testable import IMServerApplication
@testable import IMServerContracts
@testable import IMServerInfrastructure
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit
import SwiftProtobuf
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("journal appends while snapshot is paused and concurrent wake cannot disappear")
    func accountJournalIndependentSnapshotAndWake() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, room in
            let user = UserID(uuid: memberTwoUUID)
            let projector = try PostgresUserStateEventProjector(database: database)
            let first = try journalTestFact(sequence: 1, room: room)
            try await projector.appendRoomFacts([.init(userID: user, facts: [first])])
            // Pause actual snapshot work after its first version is inserted,
            // while its transaction owns the consumer checkpoint.
            try await sql.raw("""
                CREATE FUNCTION im.pause_snapshot_test() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN PERFORM pg_advisory_xact_lock(728194); RETURN NEW; END $$;
                """).run()
            try await sql.raw("CREATE TRIGGER pause_snapshot_test AFTER INSERT ON im.user_projection_versions FOR EACH ROW EXECUTE FUNCTION im.pause_snapshot_test()").run()
            let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish(); entered.continuation.finish() }
            async let blocker: Void = database.transaction { db in
                let tx = try #require(db as? any SQLDatabase)
                try await tx.raw("SELECT pg_advisory_xact_lock(728194)").run()
                entered.continuation.yield(())
                for await _ in release.stream { break }
            }
            for await _ in entered.stream { break }
            let worker = PostgresUserProjectionWorker(database: database)
            async let projection = worker.runOnce()
            let deadline = ContinuousClock.now + .seconds(10)
            while true {
                let waiting = try await sql.raw("SELECT count(*)::bigint AS value FROM pg_locks WHERE locktype='advisory' AND objid=728194 AND NOT granted")
                    .first(decoding: JournalCount.self)?.value ?? 0
                if waiting > 0 { break }
                try #require(ContinuousClock.now < deadline, "snapshot did not reach the hold point")
                try await Task.sleep(for: .milliseconds(10))
            }
            do {
                // A shared checkpoint lock would fail deterministically here.
                try await database.transaction { db in
                    let tx = try #require(db as? any SQLDatabase)
                    try await tx.raw("SET LOCAL lock_timeout='500ms'").run()
                    try await PostgresUserStateEventProjector(database: db).appendRoomFacts([
                        .init(userID: user, facts: [try journalTestFact(sequence: 2, room: room)])])
                }
            } catch { release.continuation.finish(); throw error }
            #expect(try await count("im.user_sync_log", on: sql) == 2)
            release.continuation.yield(())
            try await blocker
            #expect(try await projection.appliedRecordCount == 1)
            #expect(try await count("im.user_projection_ready", on: sql) == 1)
            #expect(try await worker.runOnce().appliedRecordCount == 1)
            #expect(try await count("im.user_projection_ready", on: sql) == 0)
            let heads = try await sql.raw("SELECT payload FROM im.user_projection_versions WHERE projection_kind='room_head' AND valid_to_sequence IS NULL").all(decoding: JournalPayloadRow.self)
            #expect(try heads.map { Int64(try IMPersonalSyncPayload(serializedBytes: $0.payload).roomHead.roomSequence) } == [2])
        }
    }

    @Test("analyzed empty projection tables keep room-head appends on bounded lookups")
    func accountJournalColdReceiptPlan() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, room in
            try await sql.raw("""
                ANALYZE im.user_state_event_receipts, im.user_projection_checkpoints, im.user_sync_retention
                """).run()
            let projector = try PostgresUserStateEventProjector(database: database)
            let first = RoomDispatchFactTarget(userID: .init(uuid: memberTwoUUID),
                facts: [try journalTestFact(sequence: 1, room: room)])
            let later = try (2...65).map { sequence in
                RoomDispatchFactTarget(userID: .init(uuid: UUID()),
                    facts: [try journalTestFact(sequence: UInt64(sequence), room: room)])
            }
            try await database.transaction { db in
                let transactionSQL = try #require(db as? any SQLDatabase)
                try await projector.appendRoomFacts([first], in: transactionSQL)
                try await projector.appendRoomFacts(Array(later.prefix(32)), in: transactionSQL)
                try await projector.appendRoomFacts(Array(later.suffix(32)), in: transactionSQL)
                let scans = try await transactionSQL.raw("""
                    SELECT relname, seq_scan, idx_tup_fetch FROM pg_stat_xact_user_tables
                    WHERE relid IN ('im.user_state_event_receipts'::regclass,
                                    'im.user_projection_checkpoints'::regclass,
                                    'im.user_sync_retention'::regclass)
                    """).all(decoding: JournalScanCount.self)
                #expect(scans.count == 3)
                for scan in scans {
                    #expect(scan.seq_scan < 32)
                    if scan.relname != "user_state_event_receipts" {
                        #expect(scan.idx_tup_fetch < 256)
                    }
                }
                let ledgerCount = try await count("im.user_sync_log", on: transactionSQL)
                #expect(ledgerCount == 65)
            }
        }
    }

    @Test("storage shard batch preserves per-user order, rollback, deduplication and snapshot cuts")
    func accountJournalBatchAtomicityAndReplay() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, room in
            let user = UserID(uuid: memberTwoUUID), other = UserID(uuid: memberThreeUUID)
            let facts = try (1...12).map { try journalTestFact(sequence: UInt64($0), room: room) }
            let targets = [RoomDispatchFactTarget(userID: user, facts: facts), .init(userID: other, facts: facts)]
            let projector = try PostgresUserStateEventProjector(database: database)
            try await sql.raw("ALTER TABLE im.account_notification_outbox ADD CONSTRAINT injected_journal_failure CHECK(room_sequence<>7) NOT VALID").run()
            await #expect(throws: (any Error).self) { try await projector.appendRoomFacts(targets) }
            for table in ["user_sync_sequences","user_sync_log","user_state_event_receipts","account_notification_outbox"] {
                #expect(try await count("im.\(table)", on: sql) == 0)
            }
            try await sql.raw("ALTER TABLE im.account_notification_outbox DROP CONSTRAINT injected_journal_failure").run()
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<6 { group.addTask { try await projector.appendRoomFacts(index.isMultiple(of: 2) ? targets : targets.reversed()) } }
                try await group.waitForAll()
            }
            #expect(try await count("im.user_sync_log", on: sql) == 24)
            #expect(try await count("im.account_notification_outbox", on: sql) == 24)
            #expect(try await projector.projectRoomChange(facts[0], to: user) == 1)
            let originalTimestamp = try await sql.raw("""
                SELECT created_at FROM im.user_sync_log
                WHERE user_id=\(bind: memberTwoUUID) AND source_event_id=\(bind: facts[0].eventID)
                """).first(decoding: JournalTimestamp.self)
            #expect(originalTimestamp?.created_at == facts[0].createdAtTimestamp)
            let wrong = try journalTestFact(sequence: 99, room: room, event: facts[0].eventID)
            await #expect(throws: UserStateEventError.self) { try await projector.appendRoomFacts([.init(userID: user, facts: [wrong])]) }
            let worker = PostgresUserProjectionWorker(database: database)
            #expect(try await worker.runOnce().appliedRecordCount == 12)
            #expect(try await worker.runOnce().appliedRecordCount == 12)
            let versionRows = try await sql.raw("""
                SELECT valid_from_sequence, valid_to_sequence, payload FROM im.user_projection_versions
                WHERE projection_kind='room_head'
                """).all(decoding: JournalVersionRow.self)
            let validVersionCount = try versionRows.filter { row in
                let seq = Int64(try IMPersonalSyncPayload(serializedBytes: row.payload).roomHead.roomSequence)
                return row.valid_from_sequence == seq
                    && (row.valid_to_sequence == row.valid_from_sequence + 1
                        || (row.valid_from_sequence == 12 && row.valid_to_sequence == nil))
            }.count
            #expect(validVersionCount == 24)
            #expect(try await count("im.user_projection_effects WHERE projection_kind='room_head'", on: sql) == 0)
            try await sql.raw("""
                DELETE FROM im.user_sync_log
                WHERE user_id=\(bind: memberTwoUUID) AND user_sync_sequence=1
                """).run()
            #expect(try await projector.projectRoomChange(facts[0], to: user) == 1)
            #expect(try await count("im.user_sync_log", on: sql) == 23)
            #expect(try await count("im.account_notification_outbox", on: sql) == 24)

            let scalarFact = try journalTestFact(sequence: 13, room: room)
            #expect(try await projector.projectRoomChange(scalarFact, to: user) == 13)
            #expect(try await count("im.user_projection_effects WHERE projection_kind='room_head'", on: sql) == 0)
            #expect(try await count("im.user_state_event_receipts WHERE projection_payload IS NULL", on: sql) == 25)

            let resolvedFact = try journalTestFact(sequence: 14, room: room)
            let event = try accountRoomChangeEvent(resolvedFact, userID: user)
            var alternate = try IMPersonalSyncPayload(serializedBytes: event.payload)
            alternate.roomHead.isMention = true
            let projection = try await projector.projectResolved(event,
                projectionPayload: try alternate.serializedDeterministicData())
            let replayed = try await projector.projectResolved(event)
            #expect(projection.sequence == 14 && replayed.sequence == 14)
            let applied = try IMPersonalSyncPayload(serializedBytes: projection.payload)
            let recovered = try IMPersonalSyncPayload(serializedBytes: replayed.payload)
            #expect(applied == alternate)
            #expect(recovered == applied)
            #expect(try await count("im.user_state_event_receipts WHERE projection_payload IS NOT NULL", on: sql) == 1)
        }
    }
}
private struct JournalCount: Decodable { let value: Int64 }
private struct JournalPayloadRow: Decodable { let payload: Data }
private struct JournalVersionRow: Decodable {
    let valid_from_sequence: Int64
    let valid_to_sequence: Int64?
    let payload: Data
}
private struct JournalScanCount: Decodable {
    let relname: String
    let seq_scan: Int64
    let idx_tup_fetch: Int64
}
private struct JournalTimestamp: Decodable { let created_at: PersistenceTimestamp }
private func journalTestFact(sequence: UInt64, room: RoomID, event: UUID = UUID()) throws -> RoomDispatchFact {
    .init(eventID: event, messageID: UUID(), roomID: room, roomSequence: sequence, membershipRevision: 0,
          senderID: .init(uuid: UUID()), directRecipientID: nil, mentionedUserIDs: [], mentionsEveryone: false,
          createdAtTimestamp: try .init(date: Date()))
}
