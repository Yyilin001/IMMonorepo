import FluentKit
import Foundation
import IMV2Core
import IMV2ServerContracts
import NIOCore
import PostgresNIO
import SQLKit

extension PostgresV2UserStateEventProjector {
    static let maximumRoomFactProjections = 1024

    /// Batch already accepted room facts on one account storage shard. Sequence
    /// rows serialize writers only. Snapshot checkpoints never participate.
    package func appendRoomFacts(_ targets: [V2RoomDispatchFactTarget],
                                 deadline: ContinuousClock.Instant = .now + .seconds(10)) async throws {
        try await v2WithRoomActivationTransaction(database: database, deadline: deadline) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw V2RoomDispatchError.corruptPersistence }
            try await appendRoomFacts(targets, in: sql)
        }
    }

    func appendRoomFacts(_ targets: [V2RoomDispatchFactTarget], in sql: any SQLDatabase) async throws {
        let maximumRows = Self.maximumRoomFactProjections
        guard !targets.isEmpty, targets.count <= maximumRows,
              targets.allSatisfy({ (1...maximumRows).contains($0.facts.count) }) else {
            throw V2RoomDispatchError.invalidInput
        }
        let rowCount = targets.reduce(0) { $0 + $1.facts.count }
        guard rowCount <= maximumRows else { throw V2RoomDispatchError.invalidInput }
        var rows: [RoomJournalInput] = []
        rows.reserveCapacity(rowCount)
        var users: [UUID] = []
        users.reserveCapacity(targets.count)
        var seenUsers = Set<UUID>(minimumCapacity: targets.count)
        for target in targets {
            guard let user = target.userID.uuidValue, seenUsers.insert(user).inserted else {
                throw V2RoomDispatchError.invalidInput
            }
            users.append(user)
            var seenEvents = Set<UUID>(minimumCapacity: target.facts.count)
            for fact in target.facts {
                let sender = fact.senderID?.uuidValue
                guard let room = fact.roomID.uuidValue,
                      let sequence = Int64(exactly: fact.roomSequence), sequence > 0,
                      let revision = Int64(exactly: fact.membershipRevision),
                      fact.messageID == nil || sender != nil,
                      seenEvents.insert(fact.eventID).inserted else { throw V2RoomDispatchError.invalidInput }
                rows.append(.init(userID: user, sourceEventID: fact.eventID,
                    createdAtMicroseconds: fact.createdAtTimestamp.microseconds, messageID: fact.messageID,
                    roomID: room, roomSequence: sequence, membershipRevision: revision, senderUserID: sender,
                    isMention: fact.mentionsEveryone || fact.mentionedUserIDs.contains(target.userID),
                    requiresNotification: fact.requiresNotification(for: target.userID)))
            }
        }
        // Stable order prevents overlapping multi-account batches taking
        // each other's sequence rows in opposite orders.
        let loan = (sql as? any V2ObservedDatabaseHandle)?.loanObservation
        loan?.setSQLPhase(.roomCDCAccountSequenceEnsure)
        try await sql.raw("""
            INSERT INTO \(unsafeRaw: schema).user_sync_sequences(user_id,next_sequence)
            SELECT id,0 FROM unnest(\(bind: users)::uuid[]) AS ids(id)
            ORDER BY id ON CONFLICT(user_id) DO NOTHING
            """).run()
        loan?.setSQLPhase(.roomCDCAccountSequenceLock)
        let locked = try await sql.raw("""
            SELECT count(*) AS n FROM (
                SELECT user_id FROM \(unsafeRaw: schema).user_sync_sequences
                WHERE user_id=ANY(\(bind: users)::uuid[])
                ORDER BY user_id FOR UPDATE
            ) AS locked
            """).first()
        guard try locked?.decode(column: "n", as: Int64.self) == Int64(users.count) else { throw V2RoomDispatchError.corruptPersistence }
        loan?.setSQLPhase(.roomCDCAccountAppend)
        let result = try await sql.raw("""
            WITH input AS MATERIALIZED (
                SELECT entry.*,
                       (TIMESTAMP '2000-01-01 00:00:00'
                           + (created_at_microseconds / 86400000000) * INTERVAL '1 day'
                           + (created_at_microseconds % 86400000000) * INTERVAL '1 microsecond') AT TIME ZONE 'UTC' AS created_at,
                       jsonb_build_object('room_id',upper(room_id::text),'room_sequence',room_sequence,
                           'membership_revision',membership_revision)
                       || CASE WHEN message_id IS NULL THEN '{}'::jsonb ELSE
                           jsonb_build_object('message_id',upper(message_id::text),
                               'sender_user_id',upper(sender_user_id::text),'is_mention',is_mention) END AS payload
                FROM unnest(
                    \(bind: rows.map(\.userID))::uuid[],\(bind: rows.map(\.sourceEventID))::uuid[],
                    \(bind: rows.map(\.createdAtMicroseconds))::bigint[],
                    \(bind: NullableUUIDArray(values: rows.map(\.messageID)))::uuid[],
                    \(bind: rows.map(\.roomID))::uuid[],\(bind: rows.map(\.roomSequence))::bigint[],
                    \(bind: rows.map(\.membershipRevision))::bigint[],
                    \(bind: NullableUUIDArray(values: rows.map(\.senderUserID)))::uuid[],
                    \(bind: rows.map(\.isMention))::boolean[],\(bind: rows.map(\.requiresNotification))::boolean[]
                ) WITH ORDINALITY AS entry(user_id,source_event_id,created_at_microseconds,message_id,room_id,
                    room_sequence,membership_revision,sender_user_id,is_mention,requires_notification,ordinal)
            ),
            prior AS MATERIALIZED (
                SELECT i.*,r.user_sync_sequence AS prior_sequence,r.payload AS prior_payload
                FROM input i LEFT JOIN \(unsafeRaw: schema).user_state_event_receipts r
                  ON r.user_id=i.user_id AND r.source_event_id=i.source_event_id AND r.projection_kind='room_head'
            ), fresh AS MATERIALIZED (
                SELECT *,row_number() OVER(PARTITION BY user_id ORDER BY ordinal) AS offset
                FROM prior WHERE prior_payload IS NULL
            ), counts AS (SELECT user_id,count(*) AS n FROM fresh GROUP BY user_id),
            allocated AS (
                UPDATE \(unsafeRaw: schema).user_sync_sequences s SET next_sequence=s.next_sequence+c.n
                FROM counts c WHERE s.user_id=c.user_id AND s.next_sequence<=9223372036854775807-c.n
                RETURNING s.user_id,s.next_sequence,c.n
            ), receipts AS (
                INSERT INTO \(unsafeRaw: schema).user_state_event_receipts
                    (user_id,source_event_id,projection_kind,payload,source_created_at,user_sync_sequence)
                SELECT f.user_id,f.source_event_id,'room_head',f.payload,f.created_at,
                       a.next_sequence-a.n+f.offset
                FROM fresh f JOIN allocated a USING(user_id)
                RETURNING user_id,source_event_id,user_sync_sequence,payload,source_created_at
            ), logged AS (
                INSERT INTO \(unsafeRaw: schema).user_sync_log
                    (user_id,user_sync_sequence,source_event_id,projection_kind,payload,created_at)
                SELECT user_id,user_sync_sequence,source_event_id,'room_head',payload,source_created_at
                FROM receipts ORDER BY user_id,user_sync_sequence
                RETURNING user_id,source_event_id
            ), notified AS (
                INSERT INTO \(unsafeRaw: schema).account_notification_outbox
                    (user_id,source_event_id,message_id,room_id,room_sequence,membership_revision,
                     sender_user_id,is_mention,created_at,next_attempt_at)
                SELECT i.user_id,i.source_event_id,i.message_id,i.room_id,i.room_sequence,i.membership_revision,
                       i.sender_user_id,i.is_mention,i.created_at,i.created_at
                FROM fresh i WHERE i.requires_notification
            )
            SELECT (SELECT count(*) FROM prior WHERE prior_payload IS NOT NULL
                      AND (prior_payload<>payload OR prior_sequence IS NULL OR prior_sequence<=0)) AS conflicts,
                   (SELECT count(*) FROM fresh) AS expected,
                   (SELECT count(*) FROM logged) AS inserted
            """).first(decoding: JournalAppendResult.self)
        guard let result, result.conflicts == 0 else { throw V2UserStateEventError.identityConflict }
        guard result.expected == result.inserted else { throw V2RoomDispatchError.corruptPersistence }
    }
}
private struct RoomJournalInput {
    let userID: UUID
    let sourceEventID: UUID
    let createdAtMicroseconds: Int64
    let messageID: UUID?
    let roomID: UUID
    let roomSequence: Int64
    let membershipRevision: Int64
    let senderUserID: UUID?
    let isMention: Bool
    let requiresNotification: Bool
}

/// PostgresNIO's native array binding requires non-optional elements.
private struct NullableUUIDArray: Encodable, PostgresNonThrowingEncodable {
    let values: [UUID?]

    static var psqlType: PostgresDataType { .uuidArray }
    static var psqlFormat: PostgresFormat { .binary }

    func encode<Encoder: PostgresJSONEncoder>(into buffer: inout ByteBuffer,
                                             context: PostgresEncodingContext<Encoder>) {
        buffer.writeInteger(Int32(values.isEmpty ? 0 : 1))
        buffer.writeInteger(Int32(values.contains(where: { $0 == nil }) ? 1 : 0))
        buffer.writeInteger(PostgresDataType.uuid.rawValue)
        guard !values.isEmpty else { return }
        buffer.writeInteger(Int32(values.count))
        buffer.writeInteger(Int32(1))
        for value in values {
            if let value {
                buffer.writeInteger(Int32(16))
                value.encode(into: &buffer, context: context)
            } else {
                buffer.writeInteger(Int32(-1))
            }
        }
    }
}

private struct JournalAppendResult: Decodable { let conflicts: Int64; let expected: Int64; let inserted: Int64 }

extension PostgresV2UserStateEventProjector {
    /// Receipt, account sequence, wake intent and notification responsibility
    /// commit together. Replaying after source-ACK loss never recreates a sent alert.
    package func projectRoomChange(_ fact: V2RoomDispatchFact, to userID: UserID) async throws -> UInt64 {
        let event = try v2AccountRoomChangeEvent(fact, userID: userID)
        return try await projectResolved(event, notification: fact.requiresNotification(for: userID) ? fact : nil).sequence
    }
}

func v2AccountRoomChangeEvent(_ fact: V2RoomDispatchFact, userID: UserID) throws -> V2UserStateEvent {
    let head = try V2AccountRoomHead(roomID: fact.roomID, roomSequence: fact.roomSequence,
        membershipRevision: fact.membershipRevision)
    // Keep all immutable notification facts in the receipt identity too.
    var object: [String: Any] = [
        "room_id": head.roomID.rawValue, "room_sequence": head.roomSequence,
        "membership_revision": head.membershipRevision
    ]
    if let message = fact.messageID {
        guard let sender = fact.senderID else { throw V2RoomDispatchError.corruptPersistence }
        object["message_id"] = message.uuidString
        object["sender_user_id"] = sender.rawValue
        object["is_mention"] = fact.mentionsEveryone || fact.mentionedUserIDs.contains(userID)
    }
    let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return try V2UserStateEvent(sourceEventID: .init(uuid: fact.eventID), userID: userID,
        kind: .roomHead, payload: payload, createdAt: fact.createdAtTimestamp)
}
