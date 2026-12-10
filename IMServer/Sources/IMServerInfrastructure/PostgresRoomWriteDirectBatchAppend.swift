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
        let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let count = inputs.count
        var hasPreviousCursor = [Bool](); hasPreviousCursor.reserveCapacity(count)
        var previousRooms = [Int64](); previousRooms.reserveCapacity(count)
        var previousTimelines = [Int64](); previousTimelines.reserveCapacity(count)
        var roomIDs = [UUID](); roomIDs.reserveCapacity(count)
        var messageIDs = [UUID](); messageIDs.reserveCapacity(count)
        var fingerprintVersions = [Int16](); fingerprintVersions.reserveCapacity(count)
        var requestFingerprints = [Data](); requestFingerprints.reserveCapacity(count)
        var eventIDs = [UUID](); eventIDs.reserveCapacity(count)
        var senderIDs = [UUID](); senderIDs.reserveCapacity(count)
        var clientMessageIDs = [UUID](); clientMessageIDs.reserveCapacity(count)
        var roomSequences = [Int64](); roomSequences.reserveCapacity(count)
        var timelineSequences = [Int64](); timelineSequences.reserveCapacity(count)
        var hasRuntimeGuards = [Bool](); hasRuntimeGuards.reserveCapacity(count)
        var runtimeCapacityProfileIDs = [String](); runtimeCapacityProfileIDs.reserveCapacity(count)
        var hasDirectRecipients = [Bool](); hasDirectRecipients.reserveCapacity(count)
        var directRecipientIDs = [UUID](); directRecipientIDs.reserveCapacity(count)
        var textBodies = [String](); textBodies.reserveCapacity(count)
        var richEntitiesTexts = [String](); richEntitiesTexts.reserveCapacity(count)
        var hasReplyTos = [Bool](); hasReplyTos.reserveCapacity(count)
        var replyToMessageIDs = [UUID](); replyToMessageIDs.reserveCapacity(count)
        var hasForwardedMessages = [Bool](); hasForwardedMessages.reserveCapacity(count)
        var forwardedFromMessageIDs = [UUID](); forwardedFromMessageIDs.reserveCapacity(count)
        var hasForwardedUsers = [Bool](); hasForwardedUsers.reserveCapacity(count)
        var forwardedFromUserIDs = [UUID](); forwardedFromUserIDs.reserveCapacity(count)
        var membershipRevisions = [Int64](); membershipRevisions.reserveCapacity(count)
        var createdAtMicroseconds = [Int64](); createdAtMicroseconds.reserveCapacity(count)
        var hasOperationFingerprints = [Bool](); hasOperationFingerprints.reserveCapacity(count)
        var operationFingerprints = [Data](); operationFingerprints.reserveCapacity(count)
        var hasOperationResolvedAt = [Bool](); hasOperationResolvedAt.reserveCapacity(count)
        var operationResolvedAtMs = [Int64](); operationResolvedAtMs.reserveCapacity(count)
        var hasSubmissionDeadlines = [Bool](); hasSubmissionDeadlines.reserveCapacity(count)
        var submissionDeadlineMs = [Int64](); submissionDeadlineMs.reserveCapacity(count)

        for (index, input) in inputs.enumerated() {
            let head = heads[input.roomID].flatMap { $0.lastIndex == index ? $0 : nil }
            hasPreviousCursor.append(head != nil)
            previousRooms.append(head?.previousRoom ?? 0)
            previousTimelines.append(head?.previousTimeline ?? 0)
            roomIDs.append(input.roomID)
            messageIDs.append(input.messageID)
            guard let fingerprintVersion = Int16(exactly: input.fingerprint.version) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            fingerprintVersions.append(fingerprintVersion)
            requestFingerprints.append(input.fingerprint.digest)
            eventIDs.append(input.eventID)
            senderIDs.append(input.senderID)
            clientMessageIDs.append(input.clientMessageID)
            roomSequences.append(input.roomSequence)
            timelineSequences.append(input.timelineSequence)
            hasRuntimeGuards.append(input.runtimeGuard != nil)
            runtimeCapacityProfileIDs.append(input.runtimeGuard?.capacityProfileID ?? "")
            hasDirectRecipients.append(input.directRecipientID != nil)
            directRecipientIDs.append(input.directRecipientID ?? zeroUUID)
            textBodies.append(input.text)
            richEntitiesTexts.append(input.entities.isEmpty ? "[]" : try roomWriteJSON(input.entities))
            hasReplyTos.append(input.replyToMessageID != nil)
            replyToMessageIDs.append(input.replyToMessageID ?? zeroUUID)
            hasForwardedMessages.append(input.forwardedFromMessageID != nil)
            forwardedFromMessageIDs.append(input.forwardedFromMessageID ?? zeroUUID)
            hasForwardedUsers.append(input.forwardedFromUserID != nil)
            forwardedFromUserIDs.append(input.forwardedFromUserID ?? zeroUUID)
            membershipRevisions.append(input.membershipRevision)
            createdAtMicroseconds.append(input.createdAtPostgresMicroseconds)
            let success = metadata[PreparedSendKey(room: input.roomID, sender: input.senderID, message: input.clientMessageID)]
            hasOperationFingerprints.append(success?.fingerprint != nil)
            operationFingerprints.append(success?.fingerprint ?? Data())
            hasOperationResolvedAt.append(success != nil)
            operationResolvedAtMs.append(success.map { Int64($0.resolvedAt) } ?? 0)
            hasSubmissionDeadlines.append(success?.submissionDeadlineMilliseconds != nil)
            submissionDeadlineMs.append(success?.submissionDeadlineMilliseconds ?? 0)
        }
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
            WITH raw_input AS (
                SELECT * FROM unnest(
                    \(bind: hasPreviousCursor)::boolean[],
                    \(bind: previousRooms)::bigint[],
                    \(bind: previousTimelines)::bigint[],
                    \(bind: roomIDs)::uuid[],
                    \(bind: messageIDs)::uuid[],
                    \(bind: fingerprintVersions)::smallint[],
                    \(bind: requestFingerprints)::bytea[],
                    \(bind: eventIDs)::uuid[],
                    \(bind: senderIDs)::uuid[],
                    \(bind: clientMessageIDs)::uuid[],
                    \(bind: roomSequences)::bigint[],
                    \(bind: timelineSequences)::bigint[],
                    \(bind: hasRuntimeGuards)::boolean[],
                    \(bind: runtimeCapacityProfileIDs)::text[],
                    \(bind: hasDirectRecipients)::boolean[],
                    \(bind: directRecipientIDs)::uuid[],
                    \(bind: textBodies)::text[],
                    \(bind: richEntitiesTexts)::text[],
                    \(bind: hasReplyTos)::boolean[],
                    \(bind: replyToMessageIDs)::uuid[],
                    \(bind: hasForwardedMessages)::boolean[],
                    \(bind: forwardedFromMessageIDs)::uuid[],
                    \(bind: hasForwardedUsers)::boolean[],
                    \(bind: forwardedFromUserIDs)::uuid[],
                    \(bind: membershipRevisions)::bigint[],
                    \(bind: createdAtMicroseconds)::bigint[],
                    \(bind: hasOperationFingerprints)::boolean[],
                    \(bind: operationFingerprints)::bytea[],
                    \(bind: hasOperationResolvedAt)::boolean[],
                    \(bind: operationResolvedAtMs)::bigint[],
                    \(bind: hasSubmissionDeadlines)::boolean[],
                    \(bind: submissionDeadlineMs)::bigint[]
                ) AS u(
                    has_previous_cursor, raw_previous_room, raw_previous_timeline,
                    room_id, message_id, fingerprint_version, request_fingerprint,
                    event_id, sender_id, client_message_id, room_sequence, timeline_sequence,
                    has_runtime_guard, raw_runtime_capacity_profile_id,
                    has_direct_recipient, raw_direct_recipient_id,
                    text_body, rich_entities_text,
                    has_reply_to, raw_reply_to_message_id,
                    has_forwarded_message, raw_forwarded_from_message_id,
                    has_forwarded_user, raw_forwarded_from_user_id,
                    membership_revision, created_at_postgres_microseconds,
                    has_operation_fingerprint, raw_operation_fingerprint,
                    has_operation_resolved_at, raw_operation_resolved_at_ms,
                    has_submission_deadline, raw_submission_deadline_ms
                )
            ), input AS MATERIALIZED (
                SELECT CASE WHEN has_previous_cursor THEN raw_previous_room END AS previous_room,
                       CASE WHEN has_previous_cursor THEN raw_previous_timeline END AS previous_timeline,
                       room_id, message_id, fingerprint_version, request_fingerprint,
                       event_id, sender_id, client_message_id, room_sequence, timeline_sequence,
                       has_runtime_guard,
                       CASE WHEN has_runtime_guard THEN raw_runtime_capacity_profile_id END AS runtime_capacity_profile_id,
                       CASE WHEN has_direct_recipient THEN raw_direct_recipient_id END AS direct_recipient_id,
                       text_body,
                       rich_entities_text::jsonb AS rich_entities,
                       CASE WHEN has_reply_to THEN raw_reply_to_message_id END AS reply_to_message_id,
                       CASE WHEN has_forwarded_message THEN raw_forwarded_from_message_id END AS forwarded_from_message_id,
                       CASE WHEN has_forwarded_user THEN raw_forwarded_from_user_id END AS forwarded_from_user_id,
                       membership_revision,
                       created_at_postgres_microseconds,
                       CASE WHEN has_operation_fingerprint THEN raw_operation_fingerprint END AS operation_fingerprint,
                       CASE WHEN has_operation_resolved_at THEN raw_operation_resolved_at_ms END AS operation_resolved_at_ms,
                       ((TIMESTAMP '2000-01-01 00:00:00'
                         + (created_at_postgres_microseconds / 86400000000) * INTERVAL '1 day'
                         + (created_at_postgres_microseconds % 86400000000) * INTERVAL '1 microsecond')
                         AT TIME ZONE 'UTC') AS created_at,
                       CASE WHEN has_submission_deadline THEN
                                (TIMESTAMPTZ '1970-01-01 00:00:00+00'
                                 + (raw_submission_deadline_ms / 86400000) * INTERVAL '1 day'
                                 + (raw_submission_deadline_ms % 86400000) * INTERVAL '1 millisecond')
                            ELSE (((TIMESTAMP '2000-01-01 00:00:00'
                                 + (created_at_postgres_microseconds / 86400000000) * INTERVAL '1 day'
                                 + (created_at_postgres_microseconds % 86400000000) * INTERVAL '1 microsecond')
                                 AT TIME ZONE 'UTC') + INTERVAL '24 hours')
                       END AS submission_deadline
                FROM raw_input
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

enum PlainGroupRoomLogBatchWritePath {
    struct Input: Sendable {
        let ordinal: Int64
        let messageID: UUID
        let eventID: UUID
        let stateID: UUID
        let senderID: UUID
        let clientMessageID: UUID
        let roomSequence: Int64
        let timelineSequence: Int64
        let fingerprintVersion: Int16
        let requestFingerprint: Data
        let text: String
        let richEntitiesText: String
        let eventPayload: Data
        let createdAtPostgresMicroseconds: Int64
        let operationFingerprint: Data
        let operationResolvedAtMs: Int64
        let submissionDeadlineMs: Int64
    }

    static func persist(
        roomID: UUID,
        shardID: String,
        ownerEpoch: Int64,
        capacityProfileID: String,
        previousRoomSequence: Int64,
        previousTimelineSequence: Int64,
        expectedMembershipRevision: Int64,
        expectedCapacityClass: String,
        inputs: [Input],
        sql: any SQLDatabase,
        implicitConnection: BorrowedRoomConnection? = nil,
        metrics: SendOperationBatchMetrics? = nil
    ) async throws -> Bool {
        guard !inputs.isEmpty, inputs.count <= 256 else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let batchCount = Int64(inputs.count)
        let finalRoomSequence = previousRoomSequence + batchCount
        let finalTimelineSequence = previousTimelineSequence + batchCount
        let ordinals = inputs.map(\.ordinal)
        let messageIDs = inputs.map(\.messageID)
        let eventIDs = inputs.map(\.eventID)
        let stateIDs = inputs.map(\.stateID)
        let senderIDs = inputs.map(\.senderID)
        let clientMessageIDs = inputs.map(\.clientMessageID)
        let roomSequences = inputs.map(\.roomSequence)
        let timelineSequences = inputs.map(\.timelineSequence)
        let fingerprintVersions = inputs.map(\.fingerprintVersion)
        let requestFingerprints = inputs.map(\.requestFingerprint)
        let textBodies = inputs.map(\.text)
        let richEntitiesTexts = inputs.map(\.richEntitiesText)
        let eventPayloads = inputs.map(\.eventPayload)
        let createdAtMicroseconds = inputs.map(\.createdAtPostgresMicroseconds)
        let operationFingerprints = inputs.map(\.operationFingerprint)
        let operationResolvedAtMs = inputs.map(\.operationResolvedAtMs)
        let submissionDeadlineMs = inputs.map(\.submissionDeadlineMs)

        let commitCheck: SQLQueryString = implicitConnection != nil
            ? """
              , ((room_count = 1 AND message_count = \(bind: batchCount)
                  AND completion_count = \(bind: batchCount)
                  AND event_count = \(bind: batchCount)
                  AND state_count = \(bind: batchCount))
                  OR (room_count = 0 AND message_count = 0
                      AND completion_count = 0 AND event_count = 0
                      AND state_count = 0))::im.complete_room_append AS complete_room_append
              """
            : ""

        let statement: SQLQueryString = """
            /* im_plain_group_append */
            WITH raw_input AS (
                SELECT * FROM unnest(
                    \(bind: ordinals)::bigint[],
                    \(bind: messageIDs)::uuid[],
                    \(bind: eventIDs)::uuid[],
                    \(bind: stateIDs)::uuid[],
                    \(bind: senderIDs)::uuid[],
                    \(bind: clientMessageIDs)::uuid[],
                    \(bind: roomSequences)::bigint[],
                    \(bind: timelineSequences)::bigint[],
                    \(bind: fingerprintVersions)::smallint[],
                    \(bind: requestFingerprints)::bytea[],
                    \(bind: textBodies)::text[],
                    \(bind: richEntitiesTexts)::text[],
                    \(bind: eventPayloads)::bytea[],
                    \(bind: createdAtMicroseconds)::bigint[],
                    \(bind: operationFingerprints)::bytea[],
                    \(bind: operationResolvedAtMs)::bigint[],
                    \(bind: submissionDeadlineMs)::bigint[]
                ) AS u(
                    ordinal, message_id, event_id, state_id, sender_id, client_message_id,
                    room_sequence, timeline_sequence,
                    fingerprint_version, request_fingerprint, text_body, rich_entities_text,
                    event_payload, created_at_postgres_microseconds, operation_fingerprint,
                    operation_resolved_at_ms, submission_deadline_ms
                )
            ), input AS MATERIALIZED (
                SELECT raw_input.*,
                       rich_entities_text::jsonb AS rich_entities,
                       ((TIMESTAMP '2000-01-01 00:00:00'
                         + (created_at_postgres_microseconds / 86400000000) * INTERVAL '1 day'
                         + (created_at_postgres_microseconds % 86400000000) * INTERVAL '1 microsecond')
                         AT TIME ZONE 'UTC') AS created_at,
                       (TIMESTAMPTZ '1970-01-01 00:00:00+00'
                         + (submission_deadline_ms / 86400000) * INTERVAL '1 day'
                         + (submission_deadline_ms % 86400000) * INTERVAL '1 millisecond') AS submission_deadline
                FROM raw_input
            ), locked_room AS MATERIALIZED (
                SELECT room.room_id, room.room_sequence, room.timeline_sequence,
                       room.membership_revision, room.capacity_class, room.room_kind,
                       room.room_shard_id, room.owner_epoch, room.capacity_profile_id,
                       room.frozen_at, room.dissolved_at
                FROM im.rooms AS room
                WHERE room.room_id = \(bind: roomID)::uuid
                FOR NO KEY UPDATE OF room
            ), senders AS MATERIALIZED (
                SELECT sender_id, max(created_at) AS max_created_at
                FROM input
                GROUP BY sender_id
            ), eligible_gate AS MATERIALIZED (
                SELECT room.room_id
                FROM locked_room AS room
                WHERE room.room_shard_id = \(bind: shardID)::text
                  AND room.owner_epoch = \(bind: ownerEpoch)::bigint
                  AND room.room_kind = 'group'
                  AND room.capacity_profile_id = \(bind: capacityProfileID)::text
                  AND room.capacity_class = \(bind: expectedCapacityClass)::text
                  AND room.room_sequence = \(bind: previousRoomSequence)::bigint
                  AND room.timeline_sequence = \(bind: previousTimelineSequence)::bigint
                  AND room.membership_revision = \(bind: expectedMembershipRevision)::bigint
                  AND room.frozen_at IS NULL
                  AND room.dissolved_at IS NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM input AS i
                      JOIN im.message_send_completions AS c
                        ON c.room_id = room.room_id
                       AND c.sender_user_id = i.sender_id
                       AND c.client_message_id = i.client_message_id
                  )
                  AND NOT EXISTS (
                      SELECT 1 FROM senders AS s
                      WHERE NOT EXISTS (
                          SELECT 1 FROM im.room_memberships AS m
                          WHERE m.room_id = room.room_id
                            AND m.user_id = s.sender_id
                            AND m.joined_revision <= room.membership_revision
                            AND (m.left_revision IS NULL OR m.left_revision > room.membership_revision)
                            AND m.role IN ('owner', 'admin', 'member')
                            AND (
                                m.role = 'owner'
                                OR EXISTS (
                                    SELECT 1 FROM im.group_role_permissions AS p
                                    WHERE p.room_id = room.room_id
                                      AND p.role = m.role
                                      AND p.permission = 'sendMessages'
                                )
                                OR (
                                    NOT EXISTS (
                                        SELECT 1 FROM im.group_role_permissions AS p
                                        WHERE p.room_id = room.room_id
                                          AND p.role = m.role
                                    )
                                    AND NOT EXISTS (
                                        SELECT 1 FROM im.group_role_policies AS pol
                                        WHERE pol.room_id = room.room_id
                                          AND pol.role = m.role
                                    )
                                )
                            )
                      )
                      OR EXISTS (
                          SELECT 1 FROM im.room_member_mutes AS mute
                          WHERE mute.room_id = room.room_id
                            AND mute.user_id = s.sender_id
                            AND mute.mute_until > s.max_created_at
                      )
                  )
            ), room_update AS (
                UPDATE im.rooms AS room
                SET room_sequence = \(bind: finalRoomSequence)::bigint,
                    timeline_sequence = \(bind: finalTimelineSequence)::bigint
                FROM eligible_gate
                WHERE room.room_id = eligible_gate.room_id
                RETURNING room.room_id, room.membership_revision, room.capacity_class
            ), admitted AS MATERIALIZED (
                SELECT input.*,
                       room_update.room_id,
                       room_update.membership_revision,
                       room_update.capacity_class
                FROM input
                CROSS JOIN room_update
            ), message_insert AS (
                INSERT INTO im.messages
                    (message_id, room_id, room_sequence, timeline_sequence, sender_user_id,
                     client_message_id, text_body, rich_entities, created_at,
                     accepted_event_id, accepted_membership_revision)
                SELECT a.message_id, a.room_id, a.room_sequence, a.timeline_sequence,
                       a.sender_id, a.client_message_id, a.text_body, a.rich_entities, a.created_at,
                       a.event_id, a.membership_revision
                FROM admitted AS a
                ORDER BY a.ordinal
                RETURNING 1
            ), completion_insert AS (
                INSERT INTO im.message_send_completions
                    (room_id, sender_user_id, client_message_id, fingerprint_version, request_fingerprint,
                     message_id, event_id, room_sequence, timeline_sequence, accepted_membership_revision,
                     group_capacity_class, created_at, submission_deadline,
                     operation_fingerprint, operation_resolved_at_ms)
                SELECT a.room_id, a.sender_id, a.client_message_id, a.fingerprint_version,
                       a.request_fingerprint, a.message_id, a.event_id,
                       a.room_sequence, a.timeline_sequence,
                       a.membership_revision, a.capacity_class, a.created_at,
                       a.submission_deadline, a.operation_fingerprint, a.operation_resolved_at_ms
                FROM admitted AS a
                ORDER BY a.ordinal
                RETURNING 1
            ), event_insert AS (
                INSERT INTO im.room_events
                    (event_id, room_id, room_sequence, event_type, actor_user_id, payload,
                     committed_membership_revision, created_at, message_id, message_revision)
                SELECT a.event_id, a.room_id, a.room_sequence, 'message.accepted', a.sender_id,
                       a.event_payload, a.membership_revision, a.created_at, a.message_id, 1
                FROM admitted AS a
                ORDER BY a.ordinal
                RETURNING 1
            ), state_insert AS (
                INSERT INTO im.message_projection_states
                    (state_id, message_id, room_id, message_revision, variant_key,
                     origin_event_id, state_event_id, is_withdrawn, payload_schema_version,
                     payload_storage, payload, created_at)
                SELECT a.state_id, a.message_id, a.room_id, 1, 0,
                       a.event_id, a.event_id, FALSE, 1,
                       'room_event', NULL::bytea, a.created_at
                FROM admitted AS a
                ORDER BY a.ordinal
                RETURNING 1
            )
            SELECT counts.* \(commitCheck)
            FROM (
                SELECT (SELECT count(*) FROM room_update) AS room_count,
                       (SELECT count(*) FROM message_insert) AS message_count,
                       (SELECT count(*) FROM completion_insert) AS completion_count,
                       (SELECT count(*) FROM event_insert) AS event_count,
                       (SELECT count(*) FROM state_insert) AS state_count
            ) AS counts
            """

        let box = SendableBoolBox()
        let execute: @Sendable () async throws -> Void = {
            guard let row = try await sql.raw(statement).first() else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let roomCount = try row.decode(column: "room_count", as: Int64.self)
            let messageCount = try row.decode(column: "message_count", as: Int64.self)
            let completionCount = try row.decode(column: "completion_count", as: Int64.self)
            let eventCount = try row.decode(column: "event_count", as: Int64.self)
            let stateCount = try row.decode(column: "state_count", as: Int64.self)
            if roomCount == 0, messageCount == 0, completionCount == 0, eventCount == 0, stateCount == 0 {
                if implicitConnection != nil { throw SingleStatementNoMutation() }
                return
            }
            guard roomCount == 1,
                  messageCount == batchCount,
                  completionCount == batchCount,
                  eventCount == batchCount,
                  stateCount == batchCount else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            box.markCommitted()
        }

        if let implicitConnection {
            do {
                try await executeSingleStatementRoomWrite(connection: implicitConnection,
                    deadline: RoomSQLDeadline.boundedTransactionDeadline(), metrics: metrics) {
                    try await measureSendOperationStage(.ownerMessagePersistence, metrics: metrics, execute)
                }
            } catch is SingleStatementNoMutation {
                return false
            }
        } else {
            try await execute()
        }
        return box.isCommitted()
    }

    private final class SendableBoolBox: @unchecked Sendable {
        private var committed = false
        func markCommitted() { committed = true }
        func isCommitted() -> Bool { committed }
    }
}
