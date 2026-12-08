import Foundation
import IMActorContracts
import IMCore
import IMServerContracts
import IMServerApplication
import SQLKit

private func groupEventPullCandidates(room: SQLQueryString, cursor: SQLQueryString,
    candidateLimit: SQLQueryString
) -> SQLQueryString {
    """
            WITH event_candidates AS MATERIALIZED (
                SELECT event.event_id, event.room_id, event.room_sequence, event.event_type,
                       event.payload, event.committed_membership_revision,
                       NULL::uuid AS message_id, FALSE AS is_message_row
                FROM im.room_events AS event
                WHERE event.room_id = \(room)
                  AND event.room_sequence > \(cursor)
                ORDER BY event.room_sequence
                LIMIT \(candidateLimit)
            ), message_candidates AS MATERIALIZED (
                SELECT message.accepted_event_id AS event_id, message.room_id, message.room_sequence,
                       'message.accepted' AS event_type, NULL::jsonb AS payload,
                       message.accepted_membership_revision AS committed_membership_revision,
                       message.message_id, TRUE AS is_message_row
                FROM im.room_log_message_page(\(room), \(cursor), \(candidateLimit)) AS message
            )
            SELECT * FROM event_candidates
            UNION ALL
            SELECT * FROM message_candidates
            ORDER BY room_sequence
            LIMIT \(candidateLimit)
        """
}

private func groupEventMembershipCheck(room: SQLQueryString, viewer: SQLQueryString,
    revision: SQLQueryString
) -> SQLQueryString {
    """
        CASE viewer_span.interval_count
            WHEN 0 THEN false
            WHEN 1 THEN viewer_span.joined_revision <= \(revision)
                AND (viewer_span.left_revision IS NULL OR viewer_span.left_revision > \(revision))
            ELSE EXISTS (
                SELECT 1 FROM im.room_memberships AS membership
                WHERE membership.room_id = \(room)
                  AND membership.user_id = \(viewer)
                  AND membership.joined_revision <= \(revision)
                  AND (membership.left_revision IS NULL OR membership.left_revision > \(revision))
            )
        END
        """
}

/// Candidates depend on the room and cursor. Visibility and payload validation
/// are evaluated separately for every viewer within the same statement.
func groupEventPullQuery(room: SQLQueryString, viewer: SQLQueryString,
    cursor: SQLQueryString, pageLimit: SQLQueryString, candidateLimit: SQLQueryString,
    usesSharedCandidates: Bool = false
) -> SQLQueryString {
    let candidates: SQLQueryString = usesSharedCandidates ? "SELECT * FROM room_candidates" :
        groupEventPullCandidates(room: room, cursor: cursor, candidateLimit: candidateLimit)
    let acceptance = messageAcceptanceFactQuery(
        messageID: "CASE WHEN event.event_type IN ('message.edited', 'message.withdrawn', 'message.reaction_changed') THEN (event.payload->>'message_id')::uuid ELSE NULL END",
        roomID: "event.room_id"
    )
    let activeMember = groupEventMembershipCheck(room: "rooms.room_id", viewer: viewer,
        revision: "rooms.membership_revision")
    let eventMember = groupEventMembershipCheck(room: "event.room_id", viewer: viewer,
        revision: "event.committed_membership_revision")
    let originalMember = groupEventMembershipCheck(room: "event.room_id", viewer: viewer,
        revision: "accepted.accepted_membership_revision")
    return """
            WITH viewer_span AS MATERIALIZED (
                -- One interval can satisfy all revision predicates. Two signal
                -- rejoin history, which uses the indexed checks at each revision.
                SELECT count(*) AS interval_count, min(joined_revision) AS joined_revision,
                       min(left_revision) AS left_revision
                FROM (
                    SELECT membership.joined_revision, membership.left_revision
                    FROM im.room_memberships AS membership
                    WHERE membership.room_id = \(room) AND membership.user_id = \(viewer)
                    LIMIT 2
                ) intervals
            ), room AS MATERIALIZED (
                SELECT rooms.room_sequence, rooms.room_kind,
                       rooms.log_trimmed_through_room_sequence,
                       \(activeMember) AS actor_is_active_member
                FROM im.rooms AS rooms CROSS JOIN viewer_span
                WHERE rooms.room_id = \(room)
            ), candidates AS MATERIALIZED (
                \(candidates)
            ), scan_window AS MATERIALIZED (
                -- The extra candidate proves there is more work. Only this
                -- bounded window participates in authorization and hydration.
                SELECT * FROM candidates ORDER BY room_sequence LIMIT \(pageLimit)
            ), scan_progress AS MATERIALIZED (
                SELECT (SELECT count(*) FROM candidates) > \(pageLimit) AS has_more,
                       (SELECT max(room_sequence) FROM scan_window) AS scanned_through
            ), visible_events AS MATERIALIZED (
                SELECT event.event_id, event.room_sequence, event.event_type,
                       event.payload, event.message_id, event.is_message_row,
                       (event.event_type NOT IN ('message.edited', 'message.withdrawn', 'message.reaction_changed')
                        OR accepted.message_id IS NOT NULL) AS authority_complete
                FROM room
                JOIN scan_window AS event ON TRUE
                LEFT JOIN LATERAL (
                    SELECT original.*
                    FROM LATERAL (\(acceptance)) AS original
                    WHERE event.event_type IN ('message.edited', 'message.withdrawn', 'message.reaction_changed')
                    LIMIT 1
                ) AS accepted ON TRUE
                CROSS JOIN viewer_span
                WHERE room.room_kind IN ('group', 'direct')
                  AND room.actor_is_active_member
                  AND event.room_sequence > \(cursor)
                  AND \(eventMember)
                  AND (
                      event.event_type NOT IN ('message.edited', 'message.withdrawn', 'message.reaction_changed')
                      -- Keep unknown authority as an incomplete row: fail the
                      -- page instead of silently skipping its cursor range.
                      OR accepted.message_id IS NULL
                      OR \(originalMember)
                  )
                ORDER BY event.room_sequence
            )
            SELECT room.room_kind, room.actor_is_active_member,
                   CASE WHEN scan_progress.has_more THEN scan_progress.scanned_through
                        ELSE room.room_sequence END AS scanned_through_room_sequence,
                   scan_progress.has_more AS has_more_candidates,
                   room.log_trimmed_through_room_sequence AS trimmed_through_room_sequence,
                   event.event_id, event.room_sequence, event.event_type,
                   CASE
                       WHEN event.is_message_row
                       THEN jsonb_build_object(
                           'event_type', 'message.accepted',
                           'message_id', message.message_id::text,
                           'room_id', message.room_id::text,
                           'room_sequence', event.room_sequence,
                           'timeline_sequence', message.timeline_sequence,
                           'sender_user_id', message.sender_user_id::text,
                           'text', COALESCE(snapshot.text_body, message.text_body),
                           'media_ids', '[]'::jsonb,
                           'media_presentations', '[]'::jsonb,
                           'mention_user_ids', '[]'::jsonb,
                           'mentions_everyone', FALSE,
                           'entities', COALESCE(snapshot.rich_entities, message.rich_entities),
                           'reply_to_message_id', message.reply_to_message_id::text,
                           'forwarded_from_message_id', message.forwarded_from_message_id::text,
                           'forwarded_from_user_id', message.forwarded_from_user_id::text,
                           'message_revision', 1,
                           'server_created_at_ms',
                               floor(extract(epoch FROM message.created_at) * 1000)::bigint
                       )
                       WHEN event.event_type = 'message.accepted'
                        AND event.payload->>'payload_storage' = 'message_reference_v1'
                       THEN jsonb_build_object(
                           'event_type', 'message.accepted',
                           'message_id', message.message_id::text,
                           'room_id', message.room_id::text,
                           'room_sequence', event.room_sequence,
                           'timeline_sequence', message.timeline_sequence,
                           'sender_user_id', message.sender_user_id::text,
                           'text', COALESCE(snapshot.text_body, message.text_body),
                           'media_ids', '[]'::jsonb,
                           'media_presentations', '[]'::jsonb,
                           'mention_user_ids', '[]'::jsonb,
                           'mentions_everyone', FALSE,
                           'entities', COALESCE(snapshot.rich_entities, message.rich_entities),
                           'reply_to_message_id', message.reply_to_message_id::text,
                           'forwarded_from_message_id', message.forwarded_from_message_id::text,
                           'forwarded_from_user_id', message.forwarded_from_user_id::text,
                           'message_revision', (event.payload->>'message_revision')::bigint,
                           'server_created_at_ms',
                               (event.payload->>'server_created_at_ms')::bigint
                       )
                       ELSE event.payload
                   END::text AS payload_json,
                   (CASE
                       WHEN event.is_message_row
                       THEN message.message_id IS NOT NULL
                            AND (snapshot.message_id IS NOT NULL
                                 OR message.content_revision = 1)
                       WHEN event.event_type = 'message.accepted'
                        AND event.payload->>'payload_storage' = 'message_reference_v1'
                       THEN message.message_id IS NOT NULL
                            AND (
                                snapshot.message_id IS NOT NULL
                                OR message.content_revision = (event.payload->>'message_revision')::bigint
                            )
                       ELSE TRUE
                   END) AND COALESCE(event.authority_complete, TRUE) AS payload_is_complete
            FROM room
            CROSS JOIN scan_progress
            LEFT JOIN visible_events AS event ON TRUE
            LEFT JOIN LATERAL (
                SELECT message_id, room_id, timeline_sequence, sender_user_id, text_body,
                       rich_entities, reply_to_message_id, forwarded_from_message_id,
                       forwarded_from_user_id, created_at, content_revision
                FROM im.messages
                WHERE (event.is_message_row OR (event.event_type = 'message.accepted'
                       AND event.payload->>'payload_storage' = 'message_reference_v1'))
                  AND message_id = COALESCE(event.message_id, (event.payload->>'message_id')::uuid)
                  AND room_id = \(room)
                  AND room_sequence = event.room_sequence
                LIMIT 1
            ) AS message ON TRUE
            LEFT JOIN im.message_content_versions AS snapshot
              ON snapshot.message_id = message.message_id
             AND snapshot.message_revision = CASE
                 WHEN event.is_message_row THEN 1
                 ELSE (event.payload->>'message_revision')::bigint
             END
            ORDER BY event.room_sequence NULLS LAST
        """
}

/// 倒序尾部拉取查询：从房间尾部或 `beforeSequence` 往前扫描 `pageLimit` 条候选事件，
/// 复用与正向拉取完全一致的成员修订可见性与消息内容补全逻辑，并按 `room_sequence` 升序返回。
func groupEventTailPullQuery(
    room: SQLQueryString,
    viewer: SQLQueryString,
    beforeSequence: SQLQueryString,
    pageLimit: SQLQueryString,
    candidateLimit: SQLQueryString
) -> SQLQueryString {
    let acceptance = messageAcceptanceFactQuery(
        messageID: "CASE WHEN event.event_type IN ('message.edited', 'message.withdrawn', 'message.reaction_changed') THEN (event.payload->>'message_id')::uuid ELSE NULL END",
        roomID: "event.room_id"
    )
    let activeMember = groupEventMembershipCheck(room: "rooms.room_id", viewer: viewer,
        revision: "rooms.membership_revision")
    let eventMember = groupEventMembershipCheck(room: "event.room_id", viewer: viewer,
        revision: "event.committed_membership_revision")
    let originalMember = groupEventMembershipCheck(room: "event.room_id", viewer: viewer,
        revision: "accepted.accepted_membership_revision")
    return """
            WITH viewer_span AS MATERIALIZED (
                SELECT count(*) AS interval_count, min(joined_revision) AS joined_revision,
                       min(left_revision) AS left_revision
                FROM (
                    SELECT membership.joined_revision, membership.left_revision
                    FROM im.room_memberships AS membership
                    WHERE membership.room_id = \(room) AND membership.user_id = \(viewer)
                    LIMIT 2
                ) intervals
            ), room AS MATERIALIZED (
                SELECT rooms.room_sequence, rooms.room_kind,
                       rooms.log_trimmed_through_room_sequence,
                       \(activeMember) AS actor_is_active_member
                FROM im.rooms AS rooms CROSS JOIN viewer_span
                WHERE rooms.room_id = \(room)
            ), event_candidates AS MATERIALIZED (
                SELECT event.event_id, event.room_id, event.room_sequence, event.event_type,
                       event.payload, event.committed_membership_revision,
                       NULL::uuid AS message_id, FALSE AS is_message_row
                FROM im.room_events AS event
                WHERE event.room_id = \(room)
                  AND (\(beforeSequence) = 0 OR event.room_sequence < \(beforeSequence))
                ORDER BY event.room_sequence DESC
                LIMIT \(candidateLimit)
            ), message_candidates AS MATERIALIZED (
                SELECT message.accepted_event_id AS event_id, message.room_id, message.room_sequence,
                       'message.accepted' AS event_type, NULL::jsonb AS payload,
                       message.accepted_membership_revision AS committed_membership_revision,
                       message.message_id, TRUE AS is_message_row
                FROM im.messages AS message
                WHERE message.room_id = \(room)
                  AND message.accepted_event_id IS NOT NULL
                  AND (\(beforeSequence) = 0 OR message.room_sequence < \(beforeSequence))
                ORDER BY message.room_sequence DESC
                LIMIT \(candidateLimit)
            ), candidates AS MATERIALIZED (
                SELECT * FROM event_candidates
                UNION ALL
                SELECT * FROM message_candidates
                ORDER BY room_sequence DESC
                LIMIT \(candidateLimit)
            ), scan_window AS MATERIALIZED (
                SELECT * FROM candidates ORDER BY room_sequence DESC LIMIT \(pageLimit)
            ), scan_progress AS MATERIALIZED (
                SELECT (SELECT count(*) FROM candidates) > \(pageLimit) AS has_older,
                       COALESCE((SELECT min(room_sequence) FROM scan_window), 0) AS oldest_scanned,
                       COALESCE((SELECT max(room_sequence) FROM scan_window), 0) AS newest_scanned
            ), visible_events AS MATERIALIZED (
                SELECT event.event_id, event.room_sequence, event.event_type,
                       event.payload, event.message_id, event.is_message_row,
                       (event.event_type NOT IN ('message.edited', 'message.withdrawn', 'message.reaction_changed')
                        OR accepted.message_id IS NOT NULL) AS authority_complete
                FROM room
                JOIN scan_window AS event ON TRUE
                LEFT JOIN LATERAL (
                    SELECT original.*
                    FROM LATERAL (\(acceptance)) AS original
                    WHERE event.event_type IN ('message.edited', 'message.withdrawn', 'message.reaction_changed')
                    LIMIT 1
                ) AS accepted ON TRUE
                CROSS JOIN viewer_span
                WHERE room.room_kind IN ('group', 'direct')
                  AND room.actor_is_active_member
                  AND \(eventMember)
                  AND (
                      event.event_type NOT IN ('message.edited', 'message.withdrawn', 'message.reaction_changed')
                      OR accepted.message_id IS NULL
                      OR \(originalMember)
                  )
                ORDER BY event.room_sequence ASC
            )
            SELECT room.room_kind, room.actor_is_active_member,
                   room.room_sequence AS head_room_sequence,
                   scan_progress.oldest_scanned AS oldest_scanned_room_sequence,
                   scan_progress.newest_scanned AS newest_scanned_room_sequence,
                   scan_progress.has_older AS has_older_candidates,
                   room.log_trimmed_through_room_sequence AS trimmed_through_room_sequence,
                   event.event_id, event.room_sequence, event.event_type,
                   CASE
                       WHEN event.is_message_row
                       THEN jsonb_build_object(
                           'event_type', 'message.accepted',
                           'message_id', message.message_id::text,
                           'room_id', message.room_id::text,
                           'room_sequence', event.room_sequence,
                           'timeline_sequence', message.timeline_sequence,
                           'sender_user_id', message.sender_user_id::text,
                           'text', COALESCE(snapshot.text_body, message.text_body),
                           'media_ids', '[]'::jsonb,
                           'media_presentations', '[]'::jsonb,
                           'mention_user_ids', '[]'::jsonb,
                           'mentions_everyone', FALSE,
                           'entities', COALESCE(snapshot.rich_entities, message.rich_entities),
                           'reply_to_message_id', message.reply_to_message_id::text,
                           'forwarded_from_message_id', message.forwarded_from_message_id::text,
                           'forwarded_from_user_id', message.forwarded_from_user_id::text,
                           'message_revision', 1,
                           'server_created_at_ms',
                               floor(extract(epoch FROM message.created_at) * 1000)::bigint
                       )
                       WHEN event.event_type = 'message.accepted'
                        AND event.payload->>'payload_storage' = 'message_reference_v1'
                       THEN jsonb_build_object(
                           'event_type', 'message.accepted',
                           'message_id', message.message_id::text,
                           'room_id', message.room_id::text,
                           'room_sequence', event.room_sequence,
                           'timeline_sequence', message.timeline_sequence,
                           'sender_user_id', message.sender_user_id::text,
                           'text', COALESCE(snapshot.text_body, message.text_body),
                           'media_ids', '[]'::jsonb,
                           'media_presentations', '[]'::jsonb,
                           'mention_user_ids', '[]'::jsonb,
                           'mentions_everyone', FALSE,
                           'entities', COALESCE(snapshot.rich_entities, message.rich_entities),
                           'reply_to_message_id', message.reply_to_message_id::text,
                           'forwarded_from_message_id', message.forwarded_from_message_id::text,
                           'forwarded_from_user_id', message.forwarded_from_user_id::text,
                           'message_revision', (event.payload->>'message_revision')::bigint,
                           'server_created_at_ms',
                               (event.payload->>'server_created_at_ms')::bigint
                       )
                       ELSE event.payload
                   END::text AS payload_json,
                   (CASE
                       WHEN event.is_message_row
                       THEN message.message_id IS NOT NULL
                            AND (snapshot.message_id IS NOT NULL
                                 OR message.content_revision = 1)
                       WHEN event.event_type = 'message.accepted'
                        AND event.payload->>'payload_storage' = 'message_reference_v1'
                       THEN message.message_id IS NOT NULL
                            AND (
                                snapshot.message_id IS NOT NULL
                                OR message.content_revision = (event.payload->>'message_revision')::bigint
                            )
                       ELSE TRUE
                   END) AND COALESCE(event.authority_complete, TRUE) AS payload_is_complete
            FROM room
            CROSS JOIN scan_progress
            LEFT JOIN visible_events AS event ON TRUE
            LEFT JOIN LATERAL (
                SELECT message_id, room_id, timeline_sequence, sender_user_id, text_body,
                       rich_entities, reply_to_message_id, forwarded_from_message_id,
                       forwarded_from_user_id, created_at, content_revision
                FROM im.messages
                WHERE (event.is_message_row OR (event.event_type = 'message.accepted'
                       AND event.payload->>'payload_storage' = 'message_reference_v1'))
                  AND message_id = COALESCE(event.message_id, (event.payload->>'message_id')::uuid)
                  AND room_id = \(room)
                  AND room_sequence = event.room_sequence
                LIMIT 1
            ) AS message ON TRUE
            LEFT JOIN im.message_content_versions AS snapshot
              ON snapshot.message_id = message.message_id
             AND snapshot.message_revision = CASE
                 WHEN event.is_message_row THEN 1
                 ELSE (event.payload->>'message_revision')::bigint
             END
            ORDER BY event.room_sequence ASC NULLS LAST
        """
}

struct GroupEventPullBatchInput: Encodable, Sendable {
    let ordinal: Int
    let roomID: UUID, viewerID: UUID
    let cursor: Int64, pageSize: Int
    init(ordinal: Int, query: ActorRoomLogPullWire) throws {
        guard let room = query.roomID.uuidValue, let viewer = query.actorUserID.uuidValue,
              (1...GroupEventLogService.maximumPageSize).contains(query.pageSize),
              query.afterRoomSequence <= UInt64(Int64.max) else { throw GroupEventLogError.invalidRequest }
        self.ordinal = ordinal; roomID = room; viewerID = viewer
        cursor = Int64(query.afterRoomSequence); pageSize = query.pageSize
    }
    enum CodingKeys: String, CodingKey {
        case ordinal, roomID = "room_id", viewerID = "viewer_id", cursor, pageSize = "page_size"
    }
}

struct GroupEventPullMetadata: Decodable, Sendable {
    let ordinal: Int
    let roomKind: String?
    let active: Bool, complete: Bool
    let eventCount: Int64, payloadBytes: Int64
    let scannedThrough: Int64?, trimmedThrough: Int64?, hasMore: Bool?
    enum CodingKeys: String, CodingKey {
        case ordinal, roomKind = "room_kind", active, complete
        case eventCount = "event_count", payloadBytes = "payload_bytes"
        case scannedThrough = "scanned_through", trimmedThrough = "trimmed_through", hasMore = "has_more"
    }
    func validate() throws {
        guard roomKind == "group" || roomKind == "direct" else { throw GroupEventLogError.roomNotFound }
        guard active else { throw GroupEventLogError.actorNotMember }
        guard complete, eventCount >= 0, eventCount <= Int64(ActorRoomLogPullWire.maximumPageSize),
              payloadBytes >= 0, let scannedThrough, scannedThrough >= 0,
              let trimmedThrough, trimmedThrough >= 0, hasMore != nil else {
            throw GroupEventLogError.corruptPersistenceState
        }
    }
}


struct PackedRoomPull {
    let metadata: [Int: GroupEventPullMetadata]
    let failures: [Int: any Error]
    let selected: Set<Int>
    let rows: [Int: [GroupEventLogRow]]
    let byteHints: [Int: Int]
}

// Room/lease authority, historical visibility, bounds and hydration share ONE
// MVCC statement snapshot. Reads do not lock rows or serialize with a writer.
// Pages are materialized once in PostgreSQL; only whole selected pages cross
// the connection. No event IDs/payloads are carried into a later transaction.
func packedGroupEventPulls(_ inputs: [GroupEventPullBatchInput],
    tokens: [RoomID: RoomActivationToken], maximumBytes: Int, sql: any SQLDatabase
) async throws -> PackedRoomPull {
    struct Input: Encodable {
        let ordinal: Int, room_id: UUID, viewer_id: UUID, cursor: Int64, page_size: Int
        let owner_shard: String, owner_epoch: Int64, activation_epoch: Int64
        let host_id: String, incarnation: UUID, header_bytes: Int
    }
    struct Window: Hashable {
        let roomID: UUID
        let cursor: Int64
        let pageSize: Int
    }
    guard !inputs.isEmpty, inputs.count <= 100, maximumBytes > 0 else {
        throw GroupEventLogError.invalidRequest
    }
    let values = try inputs.map { input -> Input in
        guard let token = tokens[RoomID(uuid: input.roomID)] else { throw RoomActorStateError.activationChanged }
        let header = try ActorRoomLogPageWire(roomID: token.roomID, events: [],
            nextRoomSequence: UInt64(Int64.max), hasMore: true,
            logTrimmedThroughRoomSequence: UInt64(Int64.max)).protobufResponseByteCount()
        return Input(ordinal: input.ordinal, room_id: input.roomID, viewer_id: input.viewerID,
            cursor: input.cursor, page_size: input.pageSize, owner_shard: token.owner.shardID,
            owner_epoch: token.owner.epoch, activation_epoch: token.activationEpoch.rawValue,
            host_id: token.host.hostID.rawValue, incarnation: token.host.incarnationID,
            header_bytes: header + 64)
    }
    let payload = String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
    let distinctWindows = Set(inputs.map { Window(roomID: $0.roomID, cursor: $0.cursor, pageSize: $0.pageSize) })
    // Grouping pays for itself when it can remove a substantial share of scans.
    let sharesWindow = distinctWindows.count <= inputs.count / 2
    let page = groupEventPullQuery(room: "valid.room_id", viewer: "valid.viewer_id", cursor: "valid.cursor",
        pageLimit: "valid.page_size", candidateLimit: "valid.page_size + 1", usesSharedCandidates: sharesWindow)
    let pages: SQLQueryString
    if sharesWindow {
        let candidates = groupEventPullCandidates(room: "windows.room_id", cursor: "windows.cursor",
            candidateLimit: "windows.page_size + 1")
        pages = """
            WITH windows AS MATERIALIZED (SELECT DISTINCT room_id, cursor, page_size FROM valid)
            SELECT viewer_page.*
            FROM windows CROSS JOIN LATERAL (
                WITH room_candidates AS MATERIALIZED (\(candidates))
                SELECT valid.ordinal, page.*
                FROM valid CROSS JOIN LATERAL (\(page)) page
                WHERE (valid.room_id, valid.cursor, valid.page_size) = (windows.room_id, windows.cursor, windows.page_size)
            ) viewer_page
            """
    } else {
        pages = "SELECT valid.ordinal, page.* FROM valid CROSS JOIN LATERAL (\(page)) page"
    }
    // Only one repeated window makes the saved payloads worth grouping.
    // The window function runs after visibility and page budget selection.
    let sharesBodies = sharesWindow && distinctWindows.count == 1
    let payloadColumns: SQLQueryString
    if sharesBodies {
        payloadColumns = """
            CASE WHEN page.event_id IS NOT NULL THEN min(packed.ordinal) OVER repeated_body END AS body_ordinal,
            CASE WHEN packed.ordinal = min(packed.ordinal) OVER repeated_body THEN page.payload_json END AS payload_json
            """
    } else {
        payloadColumns = "page.payload_json"
    }
    let bodyWindow: SQLQueryString = sharesBodies
        ? "WINDOW repeated_body AS (PARTITION BY page.event_id,page.room_sequence,page.event_type)" : ""
    let rows = try await sql.raw("""
        /* im_room_pull_snapshot */
        WITH input AS MATERIALIZED (
            SELECT * FROM jsonb_to_recordset(\(bind: payload)::jsonb) AS input(
                ordinal integer,room_id uuid,viewer_id uuid,cursor bigint,page_size integer,
                owner_shard text,owner_epoch bigint,activation_epoch bigint,host_id text,
                incarnation uuid,header_bytes bigint)
        ), observed AS MATERIALIZED (SELECT clock_timestamp() AS observed_at),
        authority AS MATERIALIZED (
            SELECT input.*, CASE
                WHEN room.room_id IS NULL THEN 'room_not_found'
                WHEN room.room_shard_id IS DISTINCT FROM input.owner_shard
                  OR room.owner_epoch IS DISTINCT FROM input.owner_epoch THEN 'owner_changed'
            END AS failure
            FROM input CROSS JOIN observed LEFT JOIN im.rooms room USING(room_id)
        ), valid AS MATERIALIZED (SELECT * FROM authority WHERE failure IS NULL),
        pages AS MATERIALIZED (
            \(pages)
        ), facts AS MATERIALIZED (
            SELECT authority.ordinal,authority.failure,authority.header_bytes,
                max(pages.room_kind) AS room_kind,
                COALESCE(bool_or(pages.actor_is_active_member),false) AS active,
                COALESCE(bool_and(pages.payload_is_complete),true) AS complete,
                count(pages.event_id)::bigint AS event_count,
                COALESCE(sum(CASE WHEN pages.event_id IS NULL THEN 0 ELSE
                    octet_length(pages.payload_json)::bigint END),0)::bigint AS payload_bytes,
                max(pages.scanned_through_room_sequence) AS scanned_through,
                max(pages.trimmed_through_room_sequence) AS trimmed_through,
                bool_or(pages.has_more_candidates) AS has_more
            FROM authority LEFT JOIN pages USING(ordinal)
            GROUP BY authority.ordinal,authority.failure,authority.header_bytes
        ), bounded AS MATERIALIZED (
            SELECT facts.*, header_bytes + event_count * \(bind: PullSizeModel.recordOverhead)::bigint
                + payload_bytes AS byte_bound FROM facts
        ), packed AS MATERIALIZED (
            SELECT bounded.*, sum(byte_bound) OVER(ORDER BY ordinal) <= \(bind: maximumBytes)::bigint AS selected
            FROM bounded
        )
        SELECT packed.*, page.actor_is_active_member,page.scanned_through_room_sequence,
            page.has_more_candidates,page.trimmed_through_room_sequence,page.event_id,
            page.room_sequence,page.event_type,\(payloadColumns),page.payload_is_complete
        FROM packed LEFT JOIN pages page ON page.ordinal=packed.ordinal AND packed.selected
        \(bodyWindow)
        ORDER BY packed.ordinal,page.room_sequence NULLS LAST
        """).all()
    struct BodyReference: Hashable {
        let ordinal: Int
        let eventID: UUID
        let sequence: Int64
        let eventType: String
    }
    let expectedOrdinals = Set(inputs.map(\.ordinal))
    var metadata: [Int: GroupEventPullMetadata] = [:], failures: [Int: any Error] = [:]
    var selected = Set<Int>(), hydrated: [Int: [GroupEventLogRow]] = [:], hints: [Int: Int] = [:]
    var bodies: [BodyReference: String?] = [:]
    for row in rows {
        let ordinal = try row.decode(column: "ordinal", as: Int.self)
        guard expectedOrdinals.contains(ordinal) else { throw GroupEventLogError.corruptPersistenceState }
        if hints[ordinal] == nil {
            let included = try row.decode(column: "selected", as: Bool.self)
            if included { selected.insert(ordinal) }
            hints[ordinal] = try row.decode(column: "byte_bound", as: Int.self)
            if let failure = try row.decode(column: "failure", as: String?.self) {
                failures[ordinal] = switch failure {
                case "room_not_found": RoomActorStateError.roomNotFound
                case "owner_changed": RoomActorStateError.ownerChanged
                default: GroupEventLogError.corruptPersistenceState
                }
            } else { metadata[ordinal] = try row.decode(model: GroupEventPullMetadata.self) }
        }
        if selected.contains(ordinal), metadata[ordinal]?.roomKind != nil {
            var event = try row.decode(model: GroupEventLogRow.self)
            if sharesBodies, let eventID = event.eventID {
                guard let owner = try row.decode(column: "body_ordinal", as: Int?.self),
                      let sequence = event.roomSequence, let eventType = event.eventType else {
                    throw GroupEventLogError.corruptPersistenceState
                }
                let key = BodyReference(ordinal: owner, eventID: eventID, sequence: sequence, eventType: eventType)
                if owner == ordinal {
                    bodies.updateValue(event.payloadJSON, forKey: key)
                } else {
                    guard owner < ordinal, event.payloadJSON == nil, let payload = bodies[key] else {
                        throw GroupEventLogError.corruptPersistenceState
                    }
                    event.payloadJSON = payload
                }
            }
            hydrated[ordinal, default: []].append(event)
        }
    }
    guard hints.count == inputs.count else { throw GroupEventLogError.corruptPersistenceState }
    return .init(metadata: metadata, failures: failures, selected: selected, rows: hydrated, byteHints: hints)
}

private enum PullSizeModel {
    // Field tags, UUID, maximum sequence and longest SQL projection kind;
    // 22 accounts for payload length and repeated-entry length varints (10 each).
    // Payload bytes are bounded separately before returning any page rows.
    static let recordOverhead: Int = 38 + 11 + 18 + 22
}
