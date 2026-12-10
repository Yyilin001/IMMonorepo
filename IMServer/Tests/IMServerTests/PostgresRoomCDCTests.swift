import FluentKit
import FluentPostgresDriver
import Foundation
import IMCore
import IMRealtimeProtocol
import IMServerContracts
@testable import IMServerInfrastructure
import Logging
import NIOPosix
import PostgresKit
import PostgresNIO
import SQLKit
import SwiftProtobuf
import Testing

@Suite("Room CDC PostgreSQL transport", .serialized)
struct PostgresRoomCDCTests {
    @Test("Only independent direct-message components may project concurrently")
    func directComponentsPreserveOrder() throws {
        let timestamp = try PersistenceTimestamp(microseconds: 0)
        let shared = UserID(uuid: UUID())
        func fact(_ room: RoomID, _ sender: UserID, _ recipient: UserID?, _ seq: UInt64) -> RoomDispatchFact {
            .init(eventID: UUID(), messageID: UUID(), roomID: room, roomSequence: seq,
                  membershipRevision: 0, senderID: sender, directRecipientID: recipient,
                  mentionedUserIDs: [], mentionsEveryone: false, createdAtTimestamp: timestamp)
        }
        let rooms = (0..<96).map { _ in RoomID(uuid: UUID()) }
        let users = (0..<96).map { _ in UserID(uuid: UUID()) }
        var events = rooms.indices.map { fact(rooms[$0], users[$0], $0 < 3 ? shared : UserID(uuid: UUID()), 1) }
        events.append(fact(rooms[15], users[7], users[0], 2))
        let lanes = PostgresRoomCDCDelivery.independentDirectBatches(events, limit: 4)
        #expect(lanes.count > 1 && lanes.count <= 4)
        #expect(Set(lanes.flatMap { $0.map(\.eventID) }).count == events.count)
        for (i, lane) in lanes.enumerated() {
            let other = lanes.indices.filter { $0 != i }.flatMap { lanes[$0] }
            let ids = Set(lane.map(\.eventID))
            #expect(events.filter { ids.contains($0.eventID) } == lane)
            #expect(Set(lane.map(\.roomID)).isDisjoint(with: other.map(\.roomID)))
            #expect(Set(lane.flatMap { [$0.senderID, $0.directRecipientID].compactMap { $0 } })
                .isDisjoint(with: other.flatMap { [$0.senderID, $0.directRecipientID].compactMap { $0 } }))
        }
        events.append(fact(rooms[0], shared, nil, 3))
        #expect(PostgresRoomCDCDelivery.independentDirectBatches(events, limit: 4) == [events])
    }

    @Test("Parallel direct projection remains idempotent on WAL replay",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"] != nil))
    func replayIndependentDirectRooms() async throws {
        let url = try #require(ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"])
        try await withDatabaseTestResources { resources in
            resources.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: 4), as: .psql)
            let db = resources.database(.psql)
            let sql = try #require(db as? any SQLDatabase)
            let rooms = (0..<80).map { _ in UUID() }, senders = rooms.map { _ in UUID() }, peers = rooms.map { _ in UUID() }
            try await sql.raw("""
                INSERT INTO im.rooms(room_id, room_shard_id,capacity_profile_id)
                SELECT r,'cdc-test','cdc-test' FROM unnest(\(bind: rooms)::uuid[]) r
                """).run()
            try await sql.raw("""
                INSERT INTO im.room_memberships(room_id,user_id,joined_revision)
                SELECT room_id,user_id,0 FROM unnest(\(bind: rooms + rooms)::uuid[],\(bind: senders + peers)::uuid[]) t(room_id,user_id)
                """).run()
            let stamp = try PersistenceTimestamp(date: .now)
            let facts = (1...2).flatMap { seq in
                rooms.indices.map { i in RoomDispatchFact(eventID: UUID(), messageID: UUID(), roomID: RoomID(uuid: rooms[i]),
                    roomSequence: UInt64(seq), membershipRevision: 0, senderID: UserID(uuid: senders[i]),
                    directRecipientID: UserID(uuid: peers[i]), mentionedUserIDs: [], mentionsEveryone: false, createdAtTimestamp: stamp) }
            }
            let delivery = try PostgresRoomCDCDelivery(database: db, concurrentWriters: 4)
            try await delivery.persist(facts)
            try await delivery.persist(facts)
            let ids = facts.map(\.eventID)
            struct CDCLogRow: Decodable { let user_sync_sequence: Int64; let payload: Data }
            let logRows = try await sql.raw("""
                SELECT user_sync_sequence, payload FROM im.user_sync_log
                WHERE source_event_id=ANY(\(bind: ids)::uuid[])
                """).all(decoding: CDCLogRow.self)
            let matchingLogs = try logRows.filter {
                UInt64($0.user_sync_sequence) == (try IMPersonalSyncPayload(serializedBytes: $0.payload).roomHead.roomSequence)
            }.count
            let row = try #require(try await sql.raw("""
                SELECT (SELECT count(*) FROM im.account_notification_outbox WHERE source_event_id=ANY(\(bind: ids)::uuid[])) AS notifications,
                    (SELECT count(*) FROM im.room_dispatch_progress WHERE room_id=ANY(\(bind: rooms)::uuid[])
                      AND pending_through=2 AND delivered_through=2) AS caught_up
                """).first())
            #expect(matchingLogs == 320)
            #expect(try row.decode(column: "notifications", as: Int.self) == 160)
            #expect(try row.decode(column: "caught_up", as: Int.self) == 80)
        }
    }

    @Test("Exported snapshot and committed binary stream meet at the same boundary",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"] != nil))
    func committedStreamAndResume() async throws {
        let url = try #require(ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"])
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let logger = Logger(label: "im.room-cdc.test")
        let configuration = try SQLPostgresConfiguration(url: url).coreConfiguration
        let control = try await PostgresConnection.connect(on: group.next(), configuration: configuration,
                                                            id: 1, logger: logger).get()
        let room = UUID(), sender = UUID(), recipient = UUID()
        let before = UUID(), committed = UUID(), rejected = UUID(), next = UUID(), change = UUID()
        var stream: PgLogicalConnection?
        var ownsSlot = false
        do {
            _ = try await control.query("""
                INSERT INTO im.rooms (room_id,room_shard_id,capacity_profile_id)
                VALUES (\(room),'cdc-test','cdc-test')
                """, logger: logger).get()
            _ = try await control.query("CREATE TEMP TABLE cdc_mentions (ids uuid[])", logger: logger).get()
            _ = try await control.query("INSERT INTO cdc_mentions VALUES (ARRAY[NULL::uuid])", logger: logger).get()
            _ = try await control.query("UPDATE cdc_mentions SET ids[1]=\(recipient)", logger: logger).get()
            let bitmap = try await control.query("SELECT get_byte(array_send(ids),7) FROM cdc_mentions", logger: logger).get()
            #expect(try bitmap.rows.first?.decode(Int32.self) == 1)
            try await insert(before, sequence: 1, room: room, sender: sender, recipient: recipient, on: control, logger: logger)
            stream = try await PgLogicalConnection.connect(databaseURL: url, deadline: .now + .seconds(5))
            let snapshot = try await #require(stream).createSlot(deadline: .now + .seconds(5))
            ownsSlot = true
            _ = try await control.query("BEGIN", logger: logger).get()
            try await insert(committed, sequence: 2, room: room, sender: sender, recipient: recipient, on: control, logger: logger)
            _ = try await control.query("""
                INSERT INTO im.room_events
                    (event_id,room_id,room_sequence,event_type,actor_user_id,message_id,message_revision,payload,committed_membership_revision,created_at)
                VALUES (\(committed),\(room),2,'message.accepted',\(sender),gen_random_uuid(),1,'\\x01'::bytea,4,now()),
                       (\(change),\(room),3,'membership_changed',\(sender),NULL,NULL,'\\x01'::bytea,5,now())
                """, logger: logger).get()
            _ = try await control.query("COMMIT", logger: logger).get()
            _ = try await control.query("BEGIN", logger: logger).get()
            try await insert(rejected, sequence: 4, room: room, sender: sender, recipient: recipient, on: control, logger: logger)
            _ = try await control.query("ROLLBACK", logger: logger).get()

            _ = try await control.query("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY", logger: logger).get()
            _ = try await control.query(.init(unsafeSQL: "SET TRANSACTION SNAPSHOT '\(snapshot.name)'"), logger: logger).get()
            let stored = try await control.query("""
                SELECT event_id FROM im.room_dispatch_facts WHERE room_id=\(room)
                """, logger: logger).get()
            #expect(try stored.rows.map { try $0.decode(UUID.self) } == [before])
            _ = try await control.query("COMMIT", logger: logger).get()

            try await #require(stream).startStreaming(from: snapshot.startLSN, deadline: .now + .seconds(5))
            let first = try await readCommit(on: #require(stream))
            #expect(first.facts.map(\.eventID) == [committed, change])
            let message = try #require(first.facts.first)
            #expect(message.roomSequence == 2 && message.membershipRevision == 4)
            #expect(message.directRecipientID == UserID(uuid: recipient))
            #expect(message.mentionedUserIDs == [UserID(uuid: recipient)] && message.mentionsEveryone)
            #expect(message.createdAtTimestamp.microseconds == 123_456_789)
            try await #require(stream).confirm(through: first.endLSN, deadline: .now + .seconds(5))
            let position = "\(String(first.endLSN >> 32, radix: 16))/\(String(first.endLSN & 0xFFFF_FFFF, radix: 16))"
            try await awaitSlot(on: control, logger: logger, flushed: position)

            stream = nil
            try await awaitSlot(on: control, logger: logger, flushed: nil)
            try await insert(next, sequence: 5, room: room, sender: sender, recipient: recipient, on: control, logger: logger)
            stream = try await PgLogicalConnection.connect(databaseURL: url, deadline: .now + .seconds(5))
            try await #require(stream).startStreaming(from: 0, deadline: .now + .seconds(5))
            let replay = try await readCommit(on: #require(stream))
            #expect(replay.facts.map(\.eventID) == [next])
            #expect(replay.endLSN > first.endLSN)

            // A consumer failure before feedback must replay the unconfirmed commit.
            stream = nil
            try await awaitSlot(on: control, logger: logger, flushed: nil)
            stream = try await PgLogicalConnection.connect(databaseURL: url, deadline: .now + .seconds(5))
            try await #require(stream).startStreaming(from: 0, deadline: .now + .seconds(5))
            let redelivered = try await readCommit(on: #require(stream))
            #expect(redelivered.endLSN == replay.endLSN && redelivered.facts == replay.facts)
            _ = try await control.query("SELECT pg_logical_emit_message(true,'im_room_dispatch_heartbeat','')",
                                        logger: logger).get()
            let heartbeat = try await readCommit(on: #require(stream))
            #expect(heartbeat.facts.isEmpty && heartbeat.endLSN > replay.endLSN)

            stream = nil
            try await awaitSlot(on: control, logger: logger, flushed: nil)
            _ = try await control.query("SELECT pg_drop_replication_slot('im_room_dispatch')", logger: logger).get()
            ownsSlot = false
            try await control.close().get()
            try await group.shutdownGracefully()
        } catch {
            stream = nil
            if ownsSlot {
                try? await awaitSlot(on: control, logger: logger, flushed: nil)
                _ = try? await control.query("SELECT pg_drop_replication_slot('im_room_dispatch')", logger: logger).get()
            }
            try? await control.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    @Test("Missing slot and interrupted rebuild stage room bounds before resuming",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"] != nil))
    func rebuildMissingSlot() async throws {
        let url = try #require(ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"])
        let maintenance = makeDatabaseTestResources(), delivery = makeDatabaseTestResources()
        maintenance.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: 1), as: .psql)
        delivery.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: 1), as: .psql)
        let database = maintenance.database(.psql)
        let sql = try #require(database as? any SQLDatabase)
        let progress = PostgresRoomDispatchProgressStore(database: delivery.database(.psql))
        let recovery = PostgresRoomCDCRecovery(database: database, progress: progress)
        let connection = try await PgLogicalConnection.connect(databaseURL: url, deadline: .now + .seconds(5))
        let room = UUID(), sender = UUID(), event = UUID(), sibling = UUID()
        do {
            try await sql.raw("""
                INSERT INTO im.rooms (room_id,room_shard_id,capacity_profile_id)
                VALUES (\(bind: room),'cdc-recovery-test','cdc-recovery-test')
                """).run()
            try await sql.raw("""
                INSERT INTO im.room_events
                    (event_id,room_id,room_sequence,event_type,actor_user_id,payload,committed_membership_revision,created_at)
                VALUES (\(bind: event),\(bind: room),1,'membership_changed',\(bind: sender),'\\x01'::bytea,4,now()),
                       (\(bind: sibling),\(bind: room),2,'group_renamed',\(bind: sender),'\\x01'::bytea,4,now())
                """).run()
            let initial = try await recovery.resumePoint(on: connection)
            let first = try #require(try await sql.raw("""
                SELECT delivered_through,pending_through FROM im.room_dispatch_progress WHERE room_id=\(bind: room)
                """).first(decoding: TestProgress.self))
            #expect(first.delivered_through == 0 && first.pending_through == 2)
            #expect(try await recovery.resumePoint(on: connection) == initial)
            let pages = try await progress.pendingPages(after: nil, limit: 32, pageSize: 2)
            let firstPage = try #require(pages.first { $0.fact.roomID.uuidValue == room })
            #expect(firstPage.fact.eventID == event && firstPage.recipients.isEmpty)
            let completed = try await withRoomActivationTransaction(database: database, deadline: .now + .seconds(5)) { db in
                let transaction = try #require(db as? any SQLDatabase)
                return try await progress.complete(firstPage, in: transaction)
            }
            #expect(completed)
            let nextPages = try await progress.pendingPages(after: nil, limit: 32, pageSize: 2)
            #expect(nextPages.first { $0.fact.roomID.uuidValue == room }?.fact.eventID == sibling)

            try await connection.dropSlot(deadline: .now + .seconds(5))
            try await sql.raw("""
                INSERT INTO im.room_events
                    (event_id,room_id,room_sequence,event_type,actor_user_id,payload,committed_membership_revision,created_at)
                VALUES (gen_random_uuid(),\(bind: room),5,'membership_changed',\(bind: sender),'\\x01'::bytea,7,now())
                """).run()
            let replacement = try await recovery.resumePoint(on: connection)
            #expect(replacement > initial)
            let second = try #require(try await sql.raw("""
                SELECT delivered_through,pending_through FROM im.room_dispatch_progress WHERE room_id=\(bind: room)
                """).first(decoding: TestProgress.self))
            #expect(second.delivered_through == 1 && second.pending_through == 5)

            try await sql.raw("UPDATE im.room_dispatch_cdc_checkpoint SET snapshot_lsn=NULL").run()
            #expect(try await recovery.resumePoint(on: connection) > replacement)
            try await connection.dropSlot(deadline: .now + .seconds(5))
            try await maintenance.shutdown()
            try await delivery.shutdown()
        } catch {
            try? await maintenance.shutdown()
            try? await delivery.shutdown()
            throw error
        }
    }

    private struct TestProgress: Decodable {
        let delivered_through: Int64
        let pending_through: Int64
    }

    @Test("A large durable delivery replays safely when the CDC consumer fails before feedback",
          .timeLimit(.minutes(1)),
          .enabled(if: ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"] != nil))
    func durableDeliveryBeforeFeedback() async throws {
        struct InterruptedAfterDelivery: Error {}

        let url = try #require(ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"])
        let resources = makeDatabaseTestResources()
        resources.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: 1), as: .psql)
        let database = resources.database(.psql)
        let sql = try #require(database as? any SQLDatabase)
        let delivery = try PostgresRoomCDCDelivery(database: database)
        let room = UUID(), sender = UUID(), receiver = UUID(), event = UUID()
        let factCount = 256
        let sequences = Array(UInt64(1)...UInt64(factCount))
        var stream: PgLogicalConnection?
        var ownsSlot = false

        do {
            try await sql.raw("INSERT INTO im.rooms (room_id,room_shard_id,capacity_profile_id) VALUES (\(bind: room),'replay','replay')").run()
            try await sql.raw("""
                INSERT INTO im.room_memberships (room_id,user_id,joined_revision)
                VALUES (\(bind: room),\(bind: sender),0),(\(bind: room),\(bind: receiver),0)
                """).run()
            stream = try await PgLogicalConnection.connect(databaseURL: url, deadline: .now + .seconds(5))
            let snapshot = try await #require(stream).createSlot(deadline: .now + .seconds(5))
            ownsSlot = true
            try await sql.raw("""
                INSERT INTO im.message_send_completions
                    (room_id,sender_user_id,client_message_id,fingerprint_version,request_fingerprint,message_id,event_id,
                     room_sequence,timeline_sequence,accepted_membership_revision,direct_recipient_user_id,created_at)
                SELECT \(bind: room),\(bind: sender),gen_random_uuid(),3,decode(repeat('00',32),'hex'),
                    gen_random_uuid(),CASE WHEN sequence=\(bind: factCount) THEN \(bind: event)::uuid ELSE gen_random_uuid() END,
                    sequence,sequence,0,\(bind: receiver),now()
                FROM generate_series(1, \(bind: factCount)::integer) AS facts(sequence)
                ORDER BY sequence
                """).run()
            try await #require(stream).startStreaming(from: snapshot.startLSN, deadline: .now + .seconds(5))
            do {
                try await #require(stream).consumeCommittedRoomFacts(startingAt: snapshot.startLSN) { facts in
                    try #require(facts.map(\.roomSequence) == sequences && facts.last?.eventID == event)
                    try await delivery.persist(facts)
                    throw InterruptedAfterDelivery()
                }
                Issue.record("The replication stream ended before the delivery fault was injected")
            } catch is InterruptedAfterDelivery {
            }

            let delivered: SQLQueryString = """
                SELECT (SELECT count(*) FROM im.user_sync_log log
                        JOIN im.message_send_completions completion ON completion.event_id=log.source_event_id
                        WHERE completion.room_id=\(bind: room))=\(bind: factCount * 2)
                   AND (SELECT count(*) FROM im.account_notification_outbox WHERE room_id=\(bind: room))=\(bind: factCount)
                   AND EXISTS(SELECT 1 FROM im.room_dispatch_progress WHERE room_id=\(bind: room)
                       AND delivered_through=\(bind: factCount) AND pending_event_id=\(bind: event)
                       AND delivered_event_id=\(bind: event)) AS ready
                """
            try #require(try await sql.raw(delivered).first(decoding: TestReady.self)?.ready == true)
            stream = nil
            try await waitForCDC(on: sql, "SELECT EXISTS(SELECT 1 FROM pg_replication_slots WHERE slot_name='im_room_dispatch' AND NOT active) AS ready")
            stream = try await PgLogicalConnection.connect(databaseURL: url, deadline: .now + .seconds(5))
            try await #require(stream).startStreaming(from: 0, deadline: .now + .seconds(5))
            let replay = try await readCommit(on: #require(stream))
            try #require(replay.facts.map(\.roomSequence) == sequences && replay.facts.last?.eventID == event)
            try await delivery.persist(replay.facts)
            try await #require(stream).confirm(through: replay.endLSN, deadline: .now + .seconds(5))
            #expect(try await sql.raw(delivered).first(decoding: TestReady.self)?.ready == true)
            let end = PgLogicalConnection.formatLSN(replay.endLSN)
            try await waitForCDC(on: sql, """
                SELECT EXISTS(SELECT 1 FROM pg_replication_slots WHERE slot_name='im_room_dispatch'
                    AND confirmed_flush_lsn>=\(bind: end)::pg_lsn) AS ready
                """)
            stream = nil
            try await waitForCDC(on: sql, "SELECT EXISTS(SELECT 1 FROM pg_replication_slots WHERE slot_name='im_room_dispatch' AND NOT active) AS ready")
            try await sql.raw("SELECT pg_drop_replication_slot('im_room_dispatch')").run()
            try await resources.shutdown()
        } catch {
            stream = nil
            if ownsSlot {
                try? await waitForCDC(on: sql, "SELECT EXISTS(SELECT 1 FROM pg_replication_slots WHERE slot_name='im_room_dispatch' AND NOT active) AS ready")
                try? await sql.raw("SELECT pg_drop_replication_slot('im_room_dispatch')").run()
            }
            try? await resources.shutdown()
            throw error
        }
    }

    @Test("Core CDC worker starts on a fresh database and projects a committed send",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"] != nil))
    func coreCDCWorkerDelivery() async throws {
        let url = try #require(ProcessInfo.processInfo.environment["IM_ROOM_CDC_TEST_DATABASE_URL"])
        let maintenance = makeDatabaseTestResources(), delivery = makeDatabaseTestResources()
        maintenance.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: 1), as: .psql)
        delivery.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: 1), as: .psql)
        let database = maintenance.database(.psql)
        let sql = try #require(database as? any SQLDatabase)
        let observed = try EventLoopBalancedDatabase(databases: [delivery.database(.psql)], loanPolicy: .init(
            maximumConnections: 1, reservedRenewalConnections: 0, maximumQueued: 4, maximumWait: .seconds(5)))
        let worker = try PostgresRoomCDCWorker(databaseURL: url, maintenanceDatabase: database,
                                                 deliveryDatabase: observed)
        let room = UUID(), sender = UUID(), receiver = UUID(), event = UUID()
        let largeGroup = UUID(), earlierHead = UUID(), latestHead = UUID()
        var reader: Task<Void, any Error>?
        do {
            try await worker.verify()
            try await sql.raw("INSERT INTO im.rooms (room_id,room_shard_id,capacity_profile_id) VALUES (\(bind: room),'probe','probe')").run()
            try await sql.raw("""
                INSERT INTO im.room_memberships (room_id,user_id,joined_revision)
                VALUES (\(bind: room),\(bind: sender),0),(\(bind: room),\(bind: receiver),0)
                """).run()
            reader = Task { try await worker.runStream() }
            try await waitForCDC(on: sql, """
                SELECT EXISTS(SELECT 1 FROM pg_replication_slots slot
                    JOIN pg_stat_replication sender ON sender.pid=slot.active_pid
                    WHERE slot.slot_name='im_room_dispatch' AND sender.state='streaming') AS ready
                """)
            try await sql.raw("""
                INSERT INTO im.message_send_completions
                    (room_id,sender_user_id,client_message_id,fingerprint_version,request_fingerprint,message_id,event_id,
                     room_sequence,timeline_sequence,accepted_membership_revision,direct_recipient_user_id,created_at)
                VALUES (\(bind: room),\(bind: sender),gen_random_uuid(),3,decode(repeat('00',32),'hex'),
                        gen_random_uuid(),\(bind: event),1,1,0,\(bind: receiver),now())
                """).run()
            try await waitForCDC(on: sql, "SELECT EXISTS(SELECT 1 FROM im.room_dispatch_progress WHERE delivered_event_id=\(bind: event)) AS ready")
            let effect = try #require(try await sql.raw("""
                SELECT (SELECT count(*) FROM im.user_sync_log WHERE source_event_id=\(bind: event))=2
                   AND (SELECT count(*) FROM im.account_notification_outbox
                        WHERE source_event_id=\(bind: event) AND user_id=\(bind: receiver))=1 AS ready
                """).first(decoding: TestReady.self))
            #expect(effect.ready)

            try await sql.raw("""
                INSERT INTO im.rooms (room_id,room_shard_id,capacity_profile_id,capacity_class)
                VALUES (\(bind: largeGroup),'probe','probe','large')
                """).run()
            try await sql.raw("""
                INSERT INTO im.room_memberships (room_id,user_id,joined_revision)
                VALUES (\(bind: largeGroup),\(bind: sender),0),(\(bind: largeGroup),\(bind: receiver),0)
                """).run()
            try await sql.raw("""
                INSERT INTO im.message_send_completions
                    (room_id,sender_user_id,client_message_id,fingerprint_version,request_fingerprint,message_id,event_id,
                     room_sequence,timeline_sequence,accepted_membership_revision,group_capacity_class,dispatch_mentions_everyone,created_at)
                SELECT \(bind: largeGroup),\(bind: sender),gen_random_uuid(),3,decode(repeat('00',32),'hex'),
                       gen_random_uuid(),input.event_id,input.sequence,input.sequence,0,'large',input.mentions_everyone,now()
                FROM (VALUES (\(bind: earlierHead)::uuid,1,false),(\(bind: latestHead)::uuid,2,true)) AS input(event_id,sequence,mentions_everyone)
                """).run()
            try await waitForCDC(on: sql, "SELECT EXISTS(SELECT 1 FROM im.room_dispatch_progress WHERE pending_event_id=\(bind: latestHead) AND delivered_event_id=\(bind: earlierHead)) AS ready")
            let drained = try await worker.drainPendingPages(after: nil)
            #expect(drained.completed >= 1 && drained.failed == 0)
            let groupEffect = try #require(try await sql.raw("""
                SELECT NOT EXISTS(SELECT 1 FROM im.user_sync_log WHERE source_event_id IN (\(bind: earlierHead),\(bind: latestHead)))
                   AND (SELECT count(*) FROM im.account_notification_outbox
                        WHERE room_id=\(bind: largeGroup) AND source_event_id=\(bind: latestHead) AND user_id=\(bind: receiver) AND is_mention)=1
                   AND EXISTS(SELECT 1 FROM im.room_dispatch_progress WHERE delivered_event_id=\(bind: latestHead)) AS ready
                """).first(decoding: TestReady.self))
            #expect(groupEffect.ready)
            reader?.cancel()
            _ = await reader?.result
            let metrics = worker.projectionPrometheus()
            #expect(metrics.contains("im_room_cdc_projection_batches_total{result=\"durable\"} 2\n"))
            #expect(metrics.contains("im_room_cdc_projection_durable_facts_total 3\n"))
            #expect(metrics.contains("im_room_cdc_projection_in_flight_facts 0\n"))
            #expect(metrics.contains("im_room_cdc_projection_largest_batch 2\n"))
            let observedLoans = observed.loanMetricsSnapshot().observations
            let streamSQL = try #require(observedLoans[.roomCDCProjection])
            #expect(streamSQL.stages[.gateQueued]?.count == 2)
            #expect(streamSQL.stages[.awaitingDriver]?.count == 2)
            #expect(streamSQL.sqlPhases[.roomCDCAudience]?.count == 2)
            #expect(streamSQL.sqlPhases[.roomCDCAccountSequenceEnsure]?.count == 1)
            #expect(streamSQL.sqlPhases[.roomCDCAccountSequenceLock]?.count == 1)
            #expect(streamSQL.sqlPhases[.roomCDCAccountAppend]?.count == 1)
            #expect(streamSQL.sqlPhases[.roomCDCProgressWrite]?.count == 2)
            #expect(streamSQL.sqlPhases[.transactionControl]?.count == 4)
            let pagingSQL = try #require(observedLoans[.roomCDCPaging])
            #expect(pagingSQL.sqlPhases[.roomCDCPendingRead]?.count == 1)
            #expect(pagingSQL.sqlPhases[.roomCDCAccountAppend]?.count == 1)
            #expect(pagingSQL.sqlPhases[.roomCDCProgressWrite]?.count == UInt64(drained.completed))
            try await waitForCDC(on: sql, "SELECT EXISTS(SELECT 1 FROM pg_replication_slots WHERE slot_name='im_room_dispatch' AND NOT active) AS ready")
            try await sql.raw("SELECT pg_drop_replication_slot('im_room_dispatch')").run()
            try await maintenance.shutdown()
            try await delivery.shutdown()
        } catch {
            reader?.cancel()
            _ = await reader?.result
            try? await maintenance.shutdown()
            try? await delivery.shutdown()
            throw error
        }
    }

    private func waitForCDC(on sql: any SQLDatabase, _ statement: SQLQueryString) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await sql.raw(statement).first(decoding: TestReady.self)?.ready == true { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RoomCDCConnectionError.timedOut
    }

    private struct TestReady: Decodable { let ready: Bool }

    private func readCommit(on stream: PgLogicalConnection) async throws -> RoomCDCCommit {
        var decoder = PgOutputRoomDispatchDecoder()
        let deadline = ContinuousClock.now + .seconds(5)
        while let frame = try await stream.readFrame(until: deadline) {
            if case .changes(let commits) = try decoder.decodeCopyData(frame), let commit = commits.first {
                return commit
            }
        }
        throw RoomCDCConnectionError.timedOut
    }

    private func awaitSlot(on sql: PostgresConnection, logger: Logger, flushed: String?) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let result = try await sql.query("""
                SELECT CASE WHEN \(flushed)::text IS NULL THEN NOT active
                    ELSE confirmed_flush_lsn >= \(flushed)::pg_lsn END
                FROM pg_replication_slots WHERE slot_name='im_room_dispatch'
                """, logger: logger).get()
            if try result.rows.first?.decode(Bool.self) == true { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw RoomCDCConnectionError.timedOut
    }

    private func insert(_ event: UUID, sequence: Int64, room: UUID, sender: UUID, recipient: UUID,
                        on sql: PostgresConnection, logger: Logger) async throws {
        _ = try await sql.query("""
            INSERT INTO im.message_send_completions
                (room_id,sender_user_id,client_message_id,fingerprint_version,request_fingerprint,message_id,event_id,
                 room_sequence,timeline_sequence,accepted_membership_revision,direct_recipient_user_id,
                 dispatch_mentioned_user_ids,dispatch_mentions_everyone,created_at)
            VALUES (\(room),\(sender),gen_random_uuid(),3,decode(repeat('00',32),'hex'),gen_random_uuid(),\(event),
                    \(sequence),\(sequence),4,\(recipient),(SELECT ids FROM cdc_mentions),true,'2000-01-01 00:02:03.456789+00')
            """, logger: logger).get()
    }
}
