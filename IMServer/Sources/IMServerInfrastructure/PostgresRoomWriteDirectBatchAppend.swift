import IMServerApplication
import IMServerContracts
import Foundation
import SQLKit

// Membership and policy are validated before this atomic room append.
// The caller selects an explicit transaction or an owned implicit commit cycle.
enum PlainDirectRoomLogBatchWritePath {
    /// Each room's last input carries the cursor fence for its entire contiguous run.
    struct RoomHead {
        let previousRoom: Int64
        let previousTimeline: Int64
        var lastIndex: Int
    }

    static func roomHeads(_ inputs: [PlainRoomLogMessageInput]) throws -> [UUID: RoomHead] {
        var heads: [UUID: RoomHead] = [:]
        heads.reserveCapacity(inputs.count)
        for (index, input) in inputs.enumerated() {
            guard input.roomSequence > 0, input.timelineSequence > 0 else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            if var head = heads[input.roomID] {
                let previous = inputs[head.lastIndex]
                guard previous.roomSequence == input.roomSequence - 1,
                      previous.timelineSequence == input.timelineSequence - 1,
                      previous.membershipRevision == input.membershipRevision,
                      previous.runtimeGuard?.capacityProfileID == input.runtimeGuard?.capacityProfileID else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                head.lastIndex = index
                heads[input.roomID] = head
            } else {
                heads[input.roomID] = RoomHead(previousRoom: input.roomSequence - 1,
                    previousTimeline: input.timelineSequence - 1, lastIndex: index)
            }
        }
        return heads
    }

    static func persist(
        inputs: [PlainRoomLogMessageInput],
        sql: any SQLDatabase,
        operationReceipts: [DurableSendBatchPermanentReceipt]? = nil,
        implicitConnection: BorrowedRoomConnection? = nil,
        ownerScope: RoomActivationWriteScope? = nil,
        metrics: SendOperationBatchMetrics? = nil
    ) async throws {
        guard !inputs.isEmpty, inputs.count <= 256 else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let recipient: SQLQueryString
        let recipientJoin: SQLQueryString
        if inputs.allSatisfy({ $0.directRecipientID != nil }) {
            recipient = "input.direct_recipient_id"
            recipientJoin = ""
        } else {
            recipient = """
                CASE WHEN pair.lower_user_id = input.sender_id THEN pair.higher_user_id
                     WHEN pair.higher_user_id = input.sender_id THEN pair.lower_user_id END
                """
            recipientJoin = "LEFT JOIN im.direct_room_pairs pair ON pair.room_id = input.room_id"
        }
        let metadata = Dictionary(SendSuccessMetadata.current.map {
            (PreparedSendKey(room: $0.room, sender: $0.sender, message: $0.operation), $0)
        }, uniquingKeysWith: { first, _ in first })
        let heads = try roomHeads(inputs)
        let values = try inputs.enumerated().map { index, input -> SQLQueryString in
            let head = heads[input.roomID].flatMap { $0.lastIndex == index ? $0 : nil }
            let cursor: SQLQueryString = head.map {
                "\(bind: $0.previousRoom)::bigint, \(bind: $0.previousTimeline)::bigint"
            } ?? "NULL::bigint, NULL::bigint"
            let success = metadata[PreparedSendKey(room: input.roomID, sender: input.senderID, message: input.clientMessageID)]
            guard let fingerprintVersion = Int16(exactly: input.fingerprint.version) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            // JSON remains only for the existing JSONB entities column.
            let entities: SQLQueryString = input.entities.isEmpty
                ? "'[]'::jsonb" : "\(bind: try roomWriteJSON(input.entities))::jsonb"
            return """
                (\(cursor), \(bind: input.roomID)::uuid,
                 \(bind: input.messageID)::uuid, \(bind: fingerprintVersion)::smallint,
                 \(bind: input.fingerprint.digest)::bytea, \(bind: input.eventID)::uuid,
                 \(bind: input.senderID)::uuid, \(bind: input.clientMessageID)::uuid,
                 \(bind: input.roomSequence)::bigint, \(bind: input.timelineSequence)::bigint,
                 \(bind: input.runtimeGuard != nil)::boolean,
                 \(bind: input.runtimeGuard?.capacityProfileID)::text,
                 \(bind: input.directRecipientID)::uuid, \(bind: input.text)::text, \(entities),
                 \(bind: input.replyToMessageID)::uuid, \(bind: input.forwardedFromMessageID)::uuid,
                 \(bind: input.forwardedFromUserID)::uuid, \(bind: input.membershipRevision)::bigint,
                 \(bind: input.createdAtPostgresMicroseconds)::bigint,
                 \(bind: success?.fingerprint)::bytea, \(bind: success.map { Int64($0.resolvedAt) })::bigint,
                 \(bind: success?.submissionDeadlineMilliseconds)::bigint)
                """
        }
        let typedValues = SQLList(values.map { $0 as any SQLExpression })
        let expectedCount = Int64(inputs.count)
        let expectedRoomCount = Int64(heads.count)
        if let operationReceipts {
            try PostgresDurableSendBatchReceipts().validateAcknowledgments(operationReceipts, messages: inputs)
        }
        let ownerLocks: SQLQueryString
        let validOwners: SQLQueryString
        if let ownerScope {
            // Rows are locked in the same UUID order across overlapping batches.
            // Consume the entire locked set before allowing any cursor update.
            let rooms = Array(heads.keys)
            let owners = try rooms.map { try ownerScope.token(for: $0).owner }
            ownerLocks = """
                , locked_owners AS MATERIALIZED (
                    SELECT room.room_id, (room.room_shard_id = expected.shard
                        AND room.owner_epoch = expected.epoch AND room.room_kind = 'direct') AS matches
                    FROM unnest(\(bind: rooms)::uuid[], \(bind: owners.map(\.shardID))::text[],
                                \(bind: owners.map(\.epoch))::bigint[]) AS expected(room_id, shard, epoch)
                    JOIN im.rooms room ON room.room_id = expected.room_id
                    ORDER BY room.room_id FOR NO KEY UPDATE OF room
                )
                """
            validOwners = "AND (SELECT count(*) = \(bind: expectedRoomCount) AND bool_and(matches) FROM locked_owners)"
        } else {
            ownerLocks = ""
            validOwners = ""
        }
        let commitCheck: SQLQueryString
        if implicitConnection != nil {
            let allowNoMutation: SQLQueryString = ownerScope == nil && expectedRoomCount == 1
                ? "OR (room_count=0 AND message_count=0 AND completion_count=0)" : ""
            commitCheck = """
                , ((room_count = \(bind: expectedRoomCount) AND message_count = \(bind: expectedCount)
                    AND completion_count = \(bind: expectedCount)) \(allowNoMutation))::im.complete_room_append AS complete_room_append
                """
        } else { commitCheck = "" }
        let statement: SQLQueryString = """
            /* im_plain_direct_append */
            WITH typed_input(
                previous_room, previous_timeline, room_id, message_id, fingerprint_version, request_fingerprint,
                event_id, sender_id, client_message_id, room_sequence, timeline_sequence,
                has_runtime_guard,
                runtime_capacity_profile_id, direct_recipient_id,
                text_body, rich_entities, reply_to_message_id, forwarded_from_message_id,
                forwarded_from_user_id, membership_revision, created_at_postgres_microseconds,
                operation_fingerprint, operation_resolved_at_ms, submission_deadline_ms
            ) AS (VALUES \(typedValues)), input AS MATERIALIZED (
                SELECT typed_input.*,
                       ((TIMESTAMP '2000-01-01 00:00:00'
                         + (created_at_postgres_microseconds / 86400000000) * INTERVAL '1 day'
                         + (created_at_postgres_microseconds % 86400000000) * INTERVAL '1 microsecond')
                         AT TIME ZONE 'UTC') AS created_at,
                       CASE WHEN submission_deadline_ms IS NOT NULL THEN
                                (TIMESTAMPTZ '1970-01-01 00:00:00+00'
                                 + (submission_deadline_ms / 86400000) * INTERVAL '1 day'
                                 + (submission_deadline_ms % 86400000) * INTERVAL '1 millisecond')
                            ELSE (((TIMESTAMP '2000-01-01 00:00:00'
                                 + (created_at_postgres_microseconds / 86400000000) * INTERVAL '1 day'
                                 + (created_at_postgres_microseconds % 86400000000) * INTERVAL '1 microsecond')
                                 AT TIME ZONE 'UTC') + INTERVAL '24 hours')
                       END AS submission_deadline
                FROM typed_input
            ) \(ownerLocks), room_update AS (
                UPDATE im.rooms AS room
                SET room_sequence = input.room_sequence,
                    timeline_sequence = input.timeline_sequence
                FROM input
                WHERE input.previous_room IS NOT NULL AND room.room_id = input.room_id \(validOwners)
                  AND room.room_sequence = input.previous_room AND room.timeline_sequence = input.previous_timeline
                  AND (NOT input.has_runtime_guard OR (
                      room.membership_revision=input.membership_revision
                      AND room.capacity_profile_id=input.runtime_capacity_profile_id
                      AND room.room_kind='direct' AND room.frozen_at IS NULL
                  ))
                RETURNING room.room_id, room.room_kind
            ), admitted AS MATERIALIZED (
                SELECT input.*, room_update.room_kind FROM input JOIN room_update USING (room_id)
            ), message_insert AS (
                INSERT INTO im.messages
                    (message_id, room_id, room_sequence, timeline_sequence, sender_user_id,
                     client_message_id, text_body, rich_entities, reply_to_message_id,
                     forwarded_from_message_id, forwarded_from_user_id, created_at,
                     accepted_event_id, accepted_event_storage,
                     accepted_membership_revision, is_direct_message_row)
                SELECT input.message_id, input.room_id, input.room_sequence,
                       input.timeline_sequence, input.sender_id,
                       input.client_message_id, input.text_body,
                       input.rich_entities, input.reply_to_message_id,
                       input.forwarded_from_message_id,
                       input.forwarded_from_user_id, input.created_at,
                       input.event_id, 'message_row', input.membership_revision, input.room_kind = 'direct'
                FROM admitted AS input
                RETURNING 1
            ), completion_insert AS (
                INSERT INTO im.message_send_completions
                    (room_id, sender_user_id, client_message_id, fingerprint_version, request_fingerprint,
                     message_id, event_id, room_sequence, timeline_sequence, accepted_membership_revision,
                     direct_recipient_user_id, created_at, submission_deadline,
                     operation_fingerprint, operation_resolved_at_ms)
                SELECT input.room_id, input.sender_id, input.client_message_id, input.fingerprint_version,
                       input.request_fingerprint, input.message_id, input.event_id, input.room_sequence,
                       input.timeline_sequence, input.membership_revision, \(recipient), input.created_at,
                       input.submission_deadline,
                       input.operation_fingerprint, input.operation_resolved_at_ms
                FROM admitted AS input \(recipientJoin)
                RETURNING 1
            )
            SELECT counts.* \(commitCheck)
            FROM (SELECT (SELECT count(*) FROM room_update) AS room_count,
                         (SELECT count(*) FROM message_insert) AS message_count,
                         (SELECT count(*) FROM completion_insert) AS completion_count) AS counts
            """
        let execute: @Sendable () async throws -> Void = {
            guard let row = try await sql.raw(statement).first() else { throw RoomWriteStoreError.corruptPersistenceState }
            let roomCount = try row.decode(column: "room_count", as: Int64.self)
            let messageCount = try row.decode(column: "message_count", as: Int64.self)
            let completionCount = try row.decode(column: "completion_count", as: Int64.self)
            if implicitConnection != nil, expectedRoomCount == 1,
               roomCount == 0, messageCount == 0, completionCount == 0 {
                throw SingleStatementNoMutation()
            }
            guard roomCount == expectedRoomCount, messageCount == expectedCount, completionCount == expectedCount else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
        }
        if let implicitConnection {
            try await executeSingleStatementRoomWrite(connection: implicitConnection,
                deadline: RoomSQLDeadline.boundedTransactionDeadline(), metrics: metrics) {
                try await measureSendOperationStage(.ownerMessagePersistence, metrics: metrics, execute)
            }
        } else {
            try await execute()
        }
    }
}
