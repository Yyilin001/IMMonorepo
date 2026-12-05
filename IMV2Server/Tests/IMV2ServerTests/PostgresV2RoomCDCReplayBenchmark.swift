import Foundation
import FluentPostgresDriver
import IMV2Core
import IMV2ServerContracts
@testable import IMV2ServerInfrastructure
import SQLKit
import Testing

/// Opt-in comparison on separate filesystem clones of a stopped benchmark database.
/// Start each trial at the same retained facts and progress, with no streaming worker.
struct PostgresV2RoomCDCReplayBenchmark {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["IMV2_CDC_REPLAY_CLONE"] == "1"))
    func replayRetainedDirectMessages() async throws {
        let env = ProcessInfo.processInfo.environment
        let url = try #require(env["IMV2_CDC_REPLAY_DATABASE_URL"])
        let writers = try #require(env["IMV2_CDC_REPLAY_WRITERS"].flatMap(Int.init))
        try #require((1...8).contains(writers))
        try await withV2DatabaseTestResources { resources in
            resources.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: 8), as: .psql)
            let db = resources.database(.psql)
            let sql = try #require(db as? any SQLDatabase)
            let identity = try #require(try await sql.raw("""
                SELECT current_database() AS name, NOT EXISTS(SELECT 1 FROM pg_replication_slots WHERE active) AS offline
                """).first())
            try #require(try identity.decode(column: "name", as: String.self).hasPrefix("imv2_va_actor_candidate_"))
            try #require(try identity.decode(column: "offline", as: Bool.self))
            let rows = try await sql.raw("""
                SELECT m.event_id,m.message_id,m.room_id,m.room_sequence,m.sender_user_id,
                       m.direct_recipient_user_id,m.accepted_membership_revision,
                       (extract(epoch FROM (m.created_at - timestamptz '2000-01-01 00:00Z'))*1000000)::bigint AS micros
                FROM im_v2.message_send_completions m LEFT JOIN im_v2.room_dispatch_progress p USING(room_id)
                WHERE m.rejection_code IS NULL AND m.direct_recipient_user_id IS NOT NULL
                  AND cardinality(m.dispatch_mentioned_user_ids)=0 AND NOT m.dispatch_mentions_everyone
                  AND (m.room_sequence,m.event_id) > (coalesce(p.pending_through,0),coalesce(p.pending_event_id,'00000000-0000-0000-0000-000000000000'::uuid))
                ORDER BY m.room_sequence,m.room_id,m.event_id LIMIT 24576
                """).all()
            try #require(rows.count == 24_576)
            let facts = try rows.map { row in
                try V2RoomDispatchFact(eventID: row.decode(column: "event_id", as: UUID.self),
                    messageID: row.decode(column: "message_id", as: UUID.self),
                    roomID: .init(uuid: row.decode(column: "room_id", as: UUID.self)),
                    roomSequence: UInt64(row.decode(column: "room_sequence", as: Int64.self)),
                    membershipRevision: UInt64(row.decode(column: "accepted_membership_revision", as: Int64.self)),
                    senderID: .init(uuid: row.decode(column: "sender_user_id", as: UUID.self)),
                    directRecipientID: .init(uuid: row.decode(column: "direct_recipient_user_id", as: UUID.self)),
                    mentionedUserIDs: [], mentionsEveryone: false,
                    createdAtTimestamp: .init(microseconds: row.decode(column: "micros", as: Int64.self)))
            }
            let delivery = try PostgresV2RoomCDCDelivery(database: db, concurrentWriters: writers)
            let start = ContinuousClock.now
            for i in stride(from: 0, to: facts.count, by: 512) {
                try await delivery.persist(Array(facts[i..<min(facts.count, i + 512)]))
            }
            let elapsed = start.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            let total = try #require(try await sql.raw("""
                SELECT count(*) AS n FROM im_v2.user_state_event_receipts
                WHERE projection_kind='room_head' AND source_event_id=ANY(\(bind: facts.map(\.eventID))::uuid[])
                """).first())
            try #require(try total.decode(column: "n", as: Int.self) == facts.count * 2)
            print("cdc_replay writers=\(writers) facts=\(facts.count) first=\(facts[0].eventID) last=\(facts[facts.count - 1].eventID) seconds=\(seconds)")
        }
    }
}
