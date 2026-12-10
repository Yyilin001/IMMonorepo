import FluentKit
import Foundation
import IMCore
import IMServerContracts
import SQLKit

package struct RoomDispatchPage: Sendable {
    package let fact: RoomDispatchFact
    package let recipients: [UserID]
    package let hasMore: Bool
    fileprivate let delivered: RoomDispatchPosition
    fileprivate let pending: RoomDispatchPosition
    fileprivate let activeSequence: Int64?
    fileprivate let activeEventID: UUID?
    fileprivate let previousRecipient: UUID?
}

struct RoomDispatchAudience: Sendable {
    let delivered: RoomDispatchPosition
    let pending: RoomDispatchPosition
    let isLarge: Bool
    let mustDefer: Bool
    let recipients: [UserID]
}

struct RoomDispatchAdvance: Sendable {
    let delivered: RoomDispatchPosition
    let pending: RoomDispatchPosition
}

/// A room watermark records the responsibility to project facts retained by
/// PostgreSQL. Audience pages advance by CAS after the account effects commit.
package struct PostgresRoomDispatchProgressStore: Sendable {
    private let database: any Database

    package init(database: any Database) { self.database = database }

    /// Fetch a bounded historical audience only for rooms with no deferred work.
    /// In `.large` groups, ordinary messages and non-message room events use pure
    /// read-diffusion (0 membership scans); explicit `@user` mentions probe only
    /// `mentionedUserIDs`; `@everyone` defers to paged notification delivery.
    func audiences(for facts: [RoomDispatchFact], pageSize: Int,
                   in sql: any SQLDatabase) async throws -> [RoomDispatchAudience] {
        guard !facts.isEmpty else { return [] }
        let ids = try facts.map { fact in
            guard let id = fact.roomID.uuidValue else { throw RoomDispatchError.corruptPersistence }
            return id
        }
        let sequences = try facts.map { try persistenceSigned($0.roomSequence, invalid: RoomDispatchError.corruptPersistence) }
        let revisions = try facts.map { try persistenceSigned($0.membershipRevision, invalid: RoomDispatchError.corruptPersistence) }
        let events = facts.map(\.eventID)
        let hasMessage = facts.map { $0.messageID != nil }
        let knownLarge = facts.map { $0.groupCapacityClass == .large }
        let unknownCapacity = facts.map { $0.groupCapacityClass == nil && $0.directRecipientID == nil }
        let mentionsEveryone = facts.map(\.mentionsEveryone)
        let hasExplicitMentions = facts.map { !$0.mentionedUserIDs.isEmpty }
        var mentionOrdinals: [Int64] = []
        var mentionUsers: [UUID] = []
        for (index, fact) in facts.enumerated() where !fact.mentionedUserIDs.isEmpty && !fact.mentionsEveryone {
            let ordinal = Int64(index + 1)
            for user in fact.mentionedUserIDs {
                guard let uuid = user.uuidValue else { throw RoomDispatchError.corruptPersistence }
                mentionOrdinals.append(ordinal)
                mentionUsers.append(uuid)
            }
        }
        let zero = RoomDispatchPosition.initial.eventID
        (sql as? any ObservedDatabaseHandle)?.loanObservation?.setSQLPhase(.roomCDCAudience)
        let rows = try await sql.raw("""
            /* im_room_cdc_audiences */
            WITH raw_input AS MATERIALIZED (
                SELECT i.room_id, i.sequence, i.revision, i.event_id,
                       i.has_message, i.known_large, i.unknown_capacity,
                       i.mentions_everyone, i.has_explicit_mentions, i.ordinal,
                       (i.known_large OR coalesce(r.capacity_class = 'large', false)) AS is_large,
                       coalesce(p.delivered_through, 0) AS delivered_through,
                       coalesce(p.delivered_event_id, \(bind: zero)) AS delivered_event_id,
                       coalesce(p.pending_through, 0) AS pending_through,
                       coalesce(p.pending_event_id, \(bind: zero)) AS pending_event_id
                FROM unnest(
                    \(bind: ids)::uuid[], \(bind: sequences)::bigint[], \(bind: revisions)::bigint[],
                    \(bind: events)::uuid[], \(bind: hasMessage)::boolean[], \(bind: knownLarge)::boolean[],
                    \(bind: unknownCapacity)::boolean[], \(bind: mentionsEveryone)::boolean[],
                    \(bind: hasExplicitMentions)::boolean[]
                ) WITH ORDINALITY AS i(
                    room_id, sequence, revision, event_id,
                    has_message, known_large, unknown_capacity,
                    mentions_everyone, has_explicit_mentions, ordinal
                )
                LEFT JOIN im.room_dispatch_progress p USING (room_id)
                LEFT JOIN im.rooms r ON i.unknown_capacity AND r.room_id = i.room_id
            ),
            input AS MATERIALIZED (
                SELECT raw_input.*,
                       (raw_input.is_large AND raw_input.has_message AND raw_input.mentions_everyone) AS must_defer,
                       (NOT raw_input.is_large
                        AND (raw_input.pending_through, raw_input.pending_event_id) = (raw_input.delivered_through, raw_input.delivered_event_id)
                        AND (raw_input.sequence, raw_input.event_id) > (raw_input.delivered_through, raw_input.delivered_event_id)) AS needs_full_audience,
                       (raw_input.is_large AND raw_input.has_message AND NOT raw_input.mentions_everyone AND raw_input.has_explicit_mentions
                        AND (raw_input.pending_through, raw_input.pending_event_id) = (raw_input.delivered_through, raw_input.delivered_event_id)
                        AND (raw_input.sequence, raw_input.event_id) > (raw_input.delivered_through, raw_input.delivered_event_id)) AS needs_mention_audience
                FROM raw_input
            ),
            mention_targets AS MATERIALIZED (
                SELECT mt.ordinal, mt.user_id
                FROM unnest(\(bind: mentionOrdinals)::bigint[], \(bind: mentionUsers)::uuid[]) AS mt(ordinal, user_id)
            ),
            distinct_keys AS MATERIALIZED (
                SELECT DISTINCT room_id, revision
                FROM input
                WHERE needs_full_audience
            ),
            resolved_audiences AS MATERIALIZED (
                SELECT k.room_id, k.revision,
                       ARRAY(
                           SELECT DISTINCT m.user_id FROM im.room_memberships m
                           WHERE m.room_id = k.room_id AND m.joined_revision <= k.revision
                             AND (m.left_revision IS NULL OR m.left_revision > k.revision)
                           ORDER BY m.user_id LIMIT \(bind: pageSize + 1)
                       ) AS recipients
                FROM distinct_keys k
            ),
            resolved_mention_audiences AS MATERIALIZED (
                SELECT input.ordinal,
                       ARRAY(
                           SELECT DISTINCT m.user_id
                           FROM mention_targets mt
                           JOIN im.room_memberships m
                             ON m.room_id = input.room_id AND m.user_id = mt.user_id
                           WHERE mt.ordinal = input.ordinal
                             AND m.joined_revision <= input.revision
                             AND (m.left_revision IS NULL OR m.left_revision > input.revision)
                           ORDER BY m.user_id
                       ) AS recipients
                FROM input
                WHERE input.needs_mention_audience
            )
            SELECT input.delivered_through,
                   input.delivered_event_id,
                   input.pending_through,
                   input.pending_event_id,
                   input.is_large,
                   input.must_defer,
                   CASE WHEN input.needs_full_audience THEN coalesce(resolved_audiences.recipients, '{}'::uuid[])
                        WHEN input.needs_mention_audience THEN coalesce(resolved_mention_audiences.recipients, '{}'::uuid[])
                        ELSE '{}'::uuid[]
                   END AS recipients
            FROM input
            LEFT JOIN resolved_audiences
              ON input.needs_full_audience
             AND resolved_audiences.room_id = input.room_id
             AND resolved_audiences.revision = input.revision
            LEFT JOIN resolved_mention_audiences
              ON input.needs_mention_audience
             AND resolved_mention_audiences.ordinal = input.ordinal
            ORDER BY input.ordinal
            """).all(decoding: RoomDispatchAudienceRow.self)
        guard rows.count == facts.count else { throw RoomDispatchError.corruptPersistence }
        return try rows.map { row in
            guard let delivered = UInt64(exactly: row.delivered_through),
                  let pending = UInt64(exactly: row.pending_through), pending >= delivered else {
                throw RoomDispatchError.corruptPersistence
            }
            return .init(
                delivered: .init(sequence: delivered, eventID: row.delivered_event_id),
                pending: .init(sequence: pending, eventID: row.pending_event_id),
                isLarge: row.is_large,
                mustDefer: row.must_defer,
                recipients: row.recipients.map(UserID.init(uuid:))
            )
        }
    }

    /// Records completed projections and deferred work in the caller's
    /// transaction. A deferred page owns its delivered cursor until it commits.
    func advance(_ batches: [UUID: RoomDispatchAdvance], in sql: any SQLDatabase) async throws {
        guard !batches.isEmpty else { return }
        // Bind every column in the same order. PostgreSQL sorts by room ID before writing.
        let entries = Array(batches)
        let ids = entries.map(\.key)
        let delivered = try entries.map { try persistenceSigned($0.value.delivered.sequence, invalid: RoomDispatchError.corruptPersistence) }
        let pending = try entries.map { try persistenceSigned($0.value.pending.sequence, invalid: RoomDispatchError.corruptPersistence) }
        let deliveredEvents = entries.map(\.value.delivered.eventID), pendingEvents = entries.map(\.value.pending.eventID)
        (sql as? any ObservedDatabaseHandle)?.loanObservation?.setSQLPhase(.roomCDCProgressWrite)
        let rows = try await sql.raw("""
            INSERT INTO im.room_dispatch_progress AS p
                (room_id,delivered_through,delivered_event_id,pending_through,pending_event_id)
            SELECT i.room_id,i.delivered,i.delivered_event,i.pending,i.pending_event
            FROM unnest(\(bind: ids)::uuid[],\(bind: delivered)::bigint[],\(bind: deliveredEvents)::uuid[],
                        \(bind: pending)::bigint[],\(bind: pendingEvents)::uuid[])
                AS i(room_id,delivered,delivered_event,pending,pending_event)
            ORDER BY i.room_id
            ON CONFLICT (room_id) DO UPDATE
            SET (delivered_through,delivered_event_id,pending_through,pending_event_id)=(
                SELECT CASE WHEN decisions.advance_delivery THEN excluded.delivered_through ELSE p.delivered_through END,
                       CASE WHEN decisions.advance_delivery THEN excluded.delivered_event_id ELSE p.delivered_event_id END,
                       CASE WHEN decisions.advance_pending THEN excluded.pending_through ELSE p.pending_through END,
                       CASE WHEN decisions.advance_pending THEN excluded.pending_event_id ELSE p.pending_event_id END
                FROM (SELECT (excluded.delivered_through,excluded.delivered_event_id)>(p.delivered_through,p.delivered_event_id) AS advance_delivery,
                             (excluded.pending_through,excluded.pending_event_id)>(p.pending_through,p.pending_event_id) AS advance_pending) decisions
            )
            WHERE (excluded.delivered_through,excluded.delivered_event_id)<=(p.delivered_through,p.delivered_event_id)
               OR (p.pending_through,p.pending_event_id)=(p.delivered_through,p.delivered_event_id)
            RETURNING room_id
            """).all()
        guard rows.count == ids.count else { throw RoomDispatchError.corruptPersistence }
    }

    /// Keeps only the upper bound per room, even when a batch contains many
    /// facts for the same slow group. Replayed bounds are harmless.
    func enqueue(upTo bounds: [UUID: RoomDispatchPosition]) async throws {
        guard !bounds.isEmpty else { return }
        try await withRoomActivationTransaction(database: database, deadline: .now + .seconds(10)) { db in
            guard let sql = db as? any SQLDatabase else { throw RoomDispatchError.corruptPersistence }
            try await advance(bounds.mapValues { .init(delivered: .initial, pending: $0) }, in: sql)
        }
    }

    /// Inspect a bounded page of large rooms. Contiguous pure read-diffusion
    /// facts advance `delivered_through` directly in O(1) without paging
    /// `room_memberships`, while any trailing mention or `@everyone` fact is
    /// scheduled into `pending_through` without crossing a missing sequence.
    func discoverLargeRooms(after room: UUID?) async throws -> (lastRoom: UUID?, scheduled: Int) {
        let scanLimit = 128
        let zero = RoomDispatchPosition.initial.eventID
        return try await withRoomActivationTransaction(database: database, deadline: .now + .seconds(10)) { db in
            guard let sql = db as? any SQLDatabase else { throw RoomDispatchError.corruptPersistence }
            let cursor: SQLQueryString
            if let room { cursor = "AND room_id>\(bind: room)" }
            else { cursor = "" }
            let rows = try await sql.raw("""
                WITH rooms AS MATERIALIZED (
                    SELECT room_id,room_sequence FROM im.rooms
                    WHERE capacity_class='large' \(cursor)
                    ORDER BY room_id LIMIT \(bind: scanLimit)
                )
                SELECT rooms.room_id,
                       discovery.delivered_sequence,
                       discovery.delivered_event_id,
                       discovery.pending_sequence,
                       discovery.pending_event_id
                FROM rooms
                LEFT JOIN im.room_dispatch_progress p USING (room_id)
                LEFT JOIN LATERAL (
                    WITH candidates AS MATERIALIZED (
                        SELECT f.room_sequence,f.event_id,
                               (f.message_id IS NULL OR (NOT f.mentions_everyone AND cardinality(f.mentioned_user_ids)=0)) AS is_pure_rd,
                               lag(f.room_sequence,1,coalesce(p.delivered_through,0))
                                   OVER (ORDER BY f.room_sequence,f.event_id) AS previous_sequence
                        FROM im.room_dispatch_facts f
                        WHERE f.room_id=rooms.room_id
                          AND (p.room_id IS NULL OR (p.pending_through,p.pending_event_id)=(p.delivered_through,p.delivered_event_id))
                          AND (f.room_sequence,f.event_id)>(coalesce(p.delivered_through,0),
                              coalesce(p.delivered_event_id,\(bind: zero)))
                          AND f.room_sequence<=rooms.room_sequence
                        ORDER BY f.room_sequence,f.event_id LIMIT 256
                    ),
                    first_gap_or_dispatch AS MATERIALIZED (
                        SELECT c.room_sequence,c.event_id,c.is_pure_rd,c.previous_sequence
                        FROM candidates c
                        WHERE c.room_sequence-c.previous_sequence>1 OR NOT c.is_pure_rd
                        ORDER BY c.room_sequence,c.event_id LIMIT 1
                    ),
                    pure_prefix_head AS (
                        SELECT c.room_sequence,c.event_id
                        FROM candidates c
                        LEFT JOIN first_gap_or_dispatch b ON true
                        WHERE b.event_id IS NULL OR (c.room_sequence,c.event_id)<(b.room_sequence,b.event_id)
                        ORDER BY c.room_sequence DESC,c.event_id DESC LIMIT 1
                    ),
                    next_dispatch AS (
                        SELECT b.room_sequence,b.event_id
                        FROM first_gap_or_dispatch b
                        WHERE b.room_sequence-b.previous_sequence<=1 AND NOT b.is_pure_rd
                    )
                    SELECT coalesce(pure.room_sequence,0) AS delivered_sequence,
                           coalesce(pure.event_id,\(bind: zero)) AS delivered_event_id,
                           coalesce(dispatch.room_sequence,pure.room_sequence) AS pending_sequence,
                           coalesce(dispatch.event_id,pure.event_id) AS pending_event_id
                    FROM (SELECT 1) seed
                    LEFT JOIN pure_prefix_head pure ON true
                    LEFT JOIN next_dispatch dispatch ON true
                    WHERE pure.event_id IS NOT NULL OR dispatch.event_id IS NOT NULL
                ) discovery ON true
                ORDER BY rooms.room_id
                """).all(decoding: RoomDispatchDiscoveryRow.self)
            let advances = try rows.compactMap { row -> (UUID, RoomDispatchAdvance)? in
                guard let pendingSequence = row.pending_sequence, let pendingEvent = row.pending_event_id else {
                    return nil
                }
                let deliveredSequence = row.delivered_sequence ?? 0
                let deliveredEvent = row.delivered_event_id ?? zero
                guard pendingSequence > 0, deliveredSequence >= 0, pendingSequence >= deliveredSequence else {
                    throw RoomDispatchError.corruptPersistence
                }
                let deliveredPos = deliveredSequence > 0
                    ? RoomDispatchPosition(sequence: UInt64(deliveredSequence), eventID: deliveredEvent)
                    : .initial
                let pendingPos = RoomDispatchPosition(sequence: UInt64(pendingSequence), eventID: pendingEvent)
                return (row.room_id, .init(delivered: deliveredPos, pending: pendingPos))
            }
            try await advance(Dictionary(uniqueKeysWithValues: advances), in: sql)
            let pendingScheduled = advances.filter { $0.1.pending > $0.1.delivered }.count
            return (rows.count == scanLimit ? rows.last?.room_id : nil, pendingScheduled)
        }
    }

    package func pendingPages(after room: UUID?, limit: Int, pageSize: Int) async throws -> [RoomDispatchPage] {
        guard (1...32).contains(limit), (1...256).contains(pageSize) else { throw RoomDispatchError.invalidInput }
        let rows = try await withBoundedPostgresStatement(database: database, deadline: .now + .seconds(10)) { sql in
            (sql as? any ObservedDatabaseHandle)?.loanObservation?.setSQLPhase(.roomCDCPendingRead)
            return try await sql.raw("""
                WITH pending AS MATERIALIZED (
                    SELECT p.room_id,p.delivered_through,p.delivered_event_id,p.pending_through,p.pending_event_id,
                           p.active_sequence,p.active_event_id,p.recipient_after,
                           coalesce(r.capacity_class='large',false) AS room_is_large,
                           r.room_sequence AS room_head_sequence
                    FROM im.room_dispatch_progress p
                    LEFT JOIN im.rooms r USING (room_id)
                    WHERE (p.pending_through,p.pending_event_id)>(p.delivered_through,p.delivered_event_id)
                      AND (\(bind: room)::uuid IS NULL OR p.room_id>\(bind: room))
                    ORDER BY p.room_id LIMIT \(bind: limit)
                )
                SELECT pending.room_id,pending.delivered_through,pending.delivered_event_id,
                       pending.pending_through,pending.pending_event_id,
                       pending.active_sequence,pending.active_event_id,pending.recipient_after,
                       pending.room_is_large,
                       fact.event_id,fact.room_sequence,fact.membership_revision,fact.message_id,fact.sender_user_id,
                       fact.direct_recipient_user_id,fact.group_capacity_class,fact.mentioned_user_ids,fact.mentions_everyone,fact.created_at,
                       CASE
                           WHEN fact.event_id IS NULL OR fact.is_pure_rd THEN '{}'::uuid[]
                           WHEN coalesce(fact.group_capacity_class='large',pending.room_is_large)
                                AND fact.message_id IS NOT NULL AND NOT fact.mentions_everyone THEN
                               ARRAY(
                                   SELECT DISTINCT m.user_id FROM im.room_memberships m
                                   WHERE m.room_id=pending.room_id
                                     AND m.user_id=ANY(fact.mentioned_user_ids)
                                     AND m.joined_revision<=fact.membership_revision
                                     AND (m.left_revision IS NULL OR m.left_revision>fact.membership_revision)
                                     AND (pending.recipient_after IS NULL OR m.user_id>pending.recipient_after)
                                   ORDER BY m.user_id LIMIT \(bind: pageSize + 1)
                               )
                           ELSE
                               ARRAY(
                                   SELECT DISTINCT m.user_id FROM im.room_memberships m
                                   WHERE m.room_id=pending.room_id AND m.joined_revision<=fact.membership_revision
                                     AND (m.left_revision IS NULL OR m.left_revision>fact.membership_revision)
                                     AND (pending.recipient_after IS NULL OR m.user_id>pending.recipient_after)
                                   ORDER BY m.user_id LIMIT \(bind: pageSize + 1)
                               )
                       END AS recipients
                FROM pending
                LEFT JOIN LATERAL (
                    WITH first_fact AS MATERIALIZED (
                        SELECT f.*,
                               (coalesce(f.group_capacity_class='large',pending.room_is_large)
                                AND (f.message_id IS NULL OR (NOT f.mentions_everyone AND cardinality(f.mentioned_user_ids)=0))) AS is_pure_rd
                        FROM im.room_dispatch_facts f
                        WHERE f.room_id=pending.room_id
                          AND (f.room_sequence,f.event_id)>(pending.delivered_through,pending.delivered_event_id)
                          AND (f.room_sequence,f.event_id)<=(pending.pending_through,pending.pending_event_id)
                          AND (pending.active_sequence IS NULL OR (f.room_sequence,f.event_id)=(pending.active_sequence,pending.active_event_id))
                        ORDER BY f.room_sequence,f.event_id LIMIT 1
                    ), available AS MATERIALIZED (
                        SELECT following.*,
                               (coalesce(following.group_capacity_class='large',pending.room_is_large)
                                AND (following.message_id IS NULL OR (NOT following.mentions_everyone AND cardinality(following.mentioned_user_ids)=0))) AS is_pure_rd,
                               lag(following.room_sequence,1,f.room_sequence)
                                   OVER (ORDER BY following.room_sequence,following.event_id) AS previous_sequence
                        FROM first_fact f
                        CROSS JOIN LATERAL (
                            SELECT a.* FROM im.room_dispatch_facts a
                            WHERE a.room_id=pending.room_id
                              AND (a.room_sequence,a.event_id)>(f.room_sequence,f.event_id)
                              AND (pending.room_head_sequence IS NULL OR a.room_sequence<=pending.room_head_sequence)
                            ORDER BY a.room_sequence,a.event_id LIMIT 255
                        ) following
                        WHERE f.is_pure_rd AND pending.active_sequence IS NULL
                    ), first_boundary AS (
                        -- CDC owns the prefix through pending. Beyond it, a gap or a non-pure
                        -- dispatch fact requires targeted mention or @everyone handling.
                        SELECT a.room_sequence,a.event_id FROM available a
                        WHERE NOT a.is_pure_rd
                           OR ((a.room_sequence,a.event_id)>(pending.pending_through,pending.pending_event_id)
                               AND a.room_sequence-a.previous_sequence<>1)
                        ORDER BY a.room_sequence,a.event_id LIMIT 1
                    )
                    SELECT chosen.* FROM (
                        SELECT f.*,f.room_sequence AS previous_sequence FROM first_fact f
                        UNION ALL
                        SELECT a.* FROM available a LEFT JOIN first_boundary b ON true
                        WHERE b.event_id IS NULL OR (a.room_sequence,a.event_id)<(b.room_sequence,b.event_id)
                    ) chosen
                    ORDER BY chosen.room_sequence DESC,chosen.event_id DESC LIMIT 1
                ) fact ON true
                ORDER BY pending.room_id
                """).all(decoding: RoomDispatchPageRow.self)
        }
        return try rows.map { row in
            guard let event = row.event_id, let sequence = row.room_sequence, sequence > 0,
                  let delivered = UInt64(exactly: row.delivered_through),
                  let pending = UInt64(exactly: row.pending_through),
                  let revision = row.membership_revision, revision >= 0,
                  let mentioned = row.mentioned_user_ids, let everyone = row.mentions_everyone,
                  let created = row.created_at else { throw RoomDispatchError.corruptPersistence }
            let groupCapacity = row.group_capacity_class.flatMap(GroupCapacityClass.init(rawValue:))
            guard row.group_capacity_class == nil || groupCapacity != nil else { throw RoomDispatchError.corruptPersistence }
            let effectiveCapacity = groupCapacity ?? (row.room_is_large ? .large : nil)
            let fact = RoomDispatchFact(eventID: event, messageID: row.message_id, roomID: .init(uuid: row.room_id),
                roomSequence: UInt64(sequence), membershipRevision: UInt64(revision),
                senderID: row.sender_user_id.map(UserID.init(uuid:)),
                directRecipientID: row.direct_recipient_user_id.map(UserID.init(uuid:)),
                groupCapacityClass: effectiveCapacity,
                mentionedUserIDs: Set(mentioned.map(UserID.init(uuid:))), mentionsEveryone: everyone,
                createdAtTimestamp: created)
            return RoomDispatchPage(fact: fact, recipients: row.recipients.prefix(pageSize).map(UserID.init(uuid:)),
                hasMore: row.recipients.count > pageSize, delivered: .init(sequence: delivered, eventID: row.delivered_event_id),
                pending: .init(sequence: pending, eventID: row.pending_event_id),
                activeSequence: row.active_sequence, activeEventID: row.active_event_id, previousRecipient: row.recipient_after)
        }
    }

    /// Claim any contiguous read-ahead together with the first audience page.
    /// Keep that head pinned until its last page, even as CDC advances pending.
    func complete(_ page: RoomDispatchPage, in sql: any SQLDatabase) async throws -> Bool {
        guard let room = page.fact.roomID.uuidValue, let sequence = Int64(exactly: page.fact.roomSequence) else {
            throw RoomDispatchError.invalidInput
        }
        let cursor = page.hasMore ? page.recipients.last?.uuidValue : nil
        let delivered = try persistenceSigned(page.delivered.sequence, invalid: RoomDispatchError.corruptPersistence)
        let pending = try persistenceSigned(page.pending.sequence, invalid: RoomDispatchError.corruptPersistence)
        let event = page.fact.eventID
        guard !page.hasMore || cursor != nil else { throw RoomDispatchError.corruptPersistence }
        (sql as? any ObservedDatabaseHandle)?.loanObservation?.setSQLPhase(.roomCDCProgressWrite)
        return try await sql.raw("""
                UPDATE im.room_dispatch_progress
                SET delivered_through=CASE WHEN \(bind: page.hasMore) THEN delivered_through ELSE \(bind: sequence) END,
                    delivered_event_id=CASE WHEN \(bind: page.hasMore) THEN delivered_event_id ELSE \(bind: event) END,
                    pending_through=CASE WHEN (pending_through,pending_event_id)<(\(bind: sequence),\(bind: event))
                                         THEN \(bind: sequence) ELSE pending_through END,
                    pending_event_id=CASE WHEN (pending_through,pending_event_id)<(\(bind: sequence),\(bind: event))
                                          THEN \(bind: event) ELSE pending_event_id END,
                    active_sequence=\(bind: page.hasMore ? sequence : nil)::bigint,
                    active_event_id=\(bind: page.hasMore ? event : nil)::uuid, recipient_after=\(bind: cursor)::uuid
                WHERE room_id=\(bind: room) AND (delivered_through,delivered_event_id)=(\(bind: delivered),\(bind: page.delivered.eventID))
                  AND active_sequence IS NOT DISTINCT FROM \(bind: page.activeSequence)::bigint
                  AND active_event_id IS NOT DISTINCT FROM \(bind: page.activeEventID)::uuid
                  AND recipient_after IS NOT DISTINCT FROM \(bind: page.previousRecipient)::uuid
                  AND (pending_through,pending_event_id)>=(\(bind: pending),\(bind: page.pending.eventID))
                RETURNING room_id
                """).first() != nil
    }
}

private struct RoomDispatchDiscoveryRow: Decodable, Sendable {
    let room_id: UUID
    let delivered_sequence: Int64?
    let delivered_event_id: UUID?
    let pending_sequence: Int64?
    let pending_event_id: UUID?
}

private struct RoomDispatchPageRow: Decodable, Sendable {
    let room_id: UUID
    let delivered_through: Int64
    let delivered_event_id: UUID
    let pending_through: Int64
    let pending_event_id: UUID
    let active_sequence: Int64?
    let active_event_id: UUID?
    let recipient_after: UUID?
    let room_is_large: Bool
    let event_id: UUID?
    let room_sequence: Int64?
    let membership_revision: Int64?
    let message_id: UUID?
    let sender_user_id: UUID?
    let direct_recipient_user_id: UUID?
    let group_capacity_class: String?
    let mentioned_user_ids: [UUID]?
    let mentions_everyone: Bool?
    let created_at: PersistenceTimestamp?
    let recipients: [UUID]
}

private struct RoomDispatchAudienceRow: Decodable, Sendable {
    let delivered_through: Int64
    let delivered_event_id: UUID
    let pending_through: Int64
    let pending_event_id: UUID
    let is_large: Bool
    let must_defer: Bool
    let recipients: [UUID]
}
