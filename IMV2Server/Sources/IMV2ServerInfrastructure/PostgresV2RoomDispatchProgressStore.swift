import FluentKit
import Foundation
import IMV2Core
import IMV2ServerContracts
import SQLKit

package struct V2RoomDispatchPage: Sendable {
    package let fact: V2RoomDispatchFact
    package let recipients: [UserID]
    package let hasMore: Bool
    fileprivate let delivered: V2RoomDispatchPosition
    fileprivate let pending: V2RoomDispatchPosition
    fileprivate let activeSequence: Int64?
    fileprivate let activeEventID: UUID?
    fileprivate let previousRecipient: UUID?
}

struct V2RoomDispatchAudience: Sendable {
    let delivered: V2RoomDispatchPosition
    let pending: V2RoomDispatchPosition
    let recipients: [UserID]
}

struct V2RoomDispatchAdvance: Sendable {
    let delivered: V2RoomDispatchPosition
    let pending: V2RoomDispatchPosition
}

/// A room watermark records the responsibility to project facts retained by
/// PostgreSQL. Audience pages advance by CAS after the account effects commit.
package struct PostgresV2RoomDispatchProgressStore: Sendable {
    private let database: any Database

    package init(database: any Database) { self.database = database }

    /// Fetch a bounded historical audience only for rooms with no deferred work.
    /// The extra recipient identifies groups that need to be drained by page.
    func audiences(for facts: [V2RoomDispatchFact], pageSize: Int,
                   in sql: any SQLDatabase) async throws -> [V2RoomDispatchAudience] {
        let ids = try facts.map { fact in
            guard let id = fact.roomID.uuidValue else { throw V2RoomDispatchError.corruptPersistence }
            return id
        }
        let sequences = try facts.map { try v2PersistenceSigned($0.roomSequence, invalid: V2RoomDispatchError.corruptPersistence) }
        let revisions = try facts.map { try v2PersistenceSigned($0.membershipRevision, invalid: V2RoomDispatchError.corruptPersistence) }
        let events = facts.map(\.eventID)
        let compact = facts.map(\.canCoalesce)
        let zero = V2RoomDispatchPosition.initial.eventID
        (sql as? any V2ObservedDatabaseHandle)?.loanObservation?.setSQLPhase(.roomCDCAudience)
        let rows = try await sql.raw("""
            SELECT coalesce(p.delivered_through,0) AS delivered_through,
                   coalesce(p.delivered_event_id,\(bind: zero)) AS delivered_event_id,
                   coalesce(p.pending_through,0) AS pending_through,
                   coalesce(p.pending_event_id,\(bind: zero)) AS pending_event_id,
                   ARRAY(
                       SELECT DISTINCT m.user_id FROM im_v2.room_memberships m
                       WHERE m.room_id=i.room_id AND m.joined_revision<=i.revision
                         AND (m.left_revision IS NULL OR m.left_revision>i.revision)
                         AND NOT i.coalesce_only
                         AND coalesce((p.pending_through,p.pending_event_id)=(p.delivered_through,p.delivered_event_id),true)
                         AND (i.sequence,i.event_id)>(coalesce(p.delivered_through,0),coalesce(p.delivered_event_id,\(bind: zero)))
                       ORDER BY m.user_id LIMIT \(bind: pageSize + 1)
                   ) AS recipients
            FROM unnest(\(bind: ids)::uuid[],\(bind: sequences)::bigint[],\(bind: revisions)::bigint[],\(bind: events)::uuid[],\(bind: compact)::boolean[])
                WITH ORDINALITY AS i(room_id,sequence,revision,event_id,coalesce_only,ordinal)
            LEFT JOIN im_v2.room_dispatch_progress p USING (room_id)
            ORDER BY i.ordinal
            """).all(decoding: RoomDispatchAudienceRow.self)
        guard rows.count == facts.count else { throw V2RoomDispatchError.corruptPersistence }
        return try rows.map { row in
            guard let delivered = UInt64(exactly: row.delivered_through),
                  let pending = UInt64(exactly: row.pending_through), pending >= delivered else {
                throw V2RoomDispatchError.corruptPersistence
            }
            return .init(delivered: .init(sequence: delivered, eventID: row.delivered_event_id),
                         pending: .init(sequence: pending, eventID: row.pending_event_id),
                         recipients: row.recipients.map(UserID.init(uuid:)))
        }
    }

    /// Records completed projections and deferred work in the caller's
    /// transaction. A deferred page owns its delivered cursor until it commits.
    func advance(_ batches: [UUID: V2RoomDispatchAdvance], in sql: any SQLDatabase) async throws {
        guard !batches.isEmpty else { return }
        // Bind every column in the same order. PostgreSQL sorts by room ID before writing.
        let entries = Array(batches)
        let ids = entries.map(\.key)
        let delivered = try entries.map { try v2PersistenceSigned($0.value.delivered.sequence, invalid: V2RoomDispatchError.corruptPersistence) }
        let pending = try entries.map { try v2PersistenceSigned($0.value.pending.sequence, invalid: V2RoomDispatchError.corruptPersistence) }
        let deliveredEvents = entries.map(\.value.delivered.eventID), pendingEvents = entries.map(\.value.pending.eventID)
        (sql as? any V2ObservedDatabaseHandle)?.loanObservation?.setSQLPhase(.roomCDCProgressWrite)
        let rows = try await sql.raw("""
            INSERT INTO im_v2.room_dispatch_progress AS p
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
        guard rows.count == ids.count else { throw V2RoomDispatchError.corruptPersistence }
    }

    /// Keeps only the upper bound per room, even when a batch contains many
    /// facts for the same slow group. Replayed bounds are harmless.
    func enqueue(upTo bounds: [UUID: V2RoomDispatchPosition]) async throws {
        guard !bounds.isEmpty else { return }
        try await v2WithRoomActivationTransaction(database: database, deadline: .now + .seconds(10)) { db in
            guard let sql = db as? any SQLDatabase else { throw V2RoomDispatchError.corruptPersistence }
            try await advance(bounds.mapValues { .init(delivered: .initial, pending: $0) }, in: sql)
        }
    }

    /// Inspect a bounded page of large rooms, including rooms whose last group
    /// page consumed all work observed by the WAL stream. Start at the next
    /// retained fact without crossing a missing sequence. The normal page
    /// worker still owns audience selection, boundaries and progress CAS.
    func discoverLargeRooms(after room: UUID?) async throws -> (lastRoom: UUID?, scheduled: Int) {
        let scanLimit = 128
        return try await v2WithRoomActivationTransaction(database: database, deadline: .now + .seconds(10)) { db in
            guard let sql = db as? any SQLDatabase else { throw V2RoomDispatchError.corruptPersistence }
            let cursor: SQLQueryString
            if let room { cursor = "AND room_id>\(bind: room)" }
            else { cursor = "" }
            let rows = try await sql.raw("""
                WITH rooms AS MATERIALIZED (
                    SELECT room_id,room_sequence FROM im_v2.rooms
                    WHERE capacity_class='large' \(cursor)
                    ORDER BY room_id LIMIT \(bind: scanLimit)
                )
                SELECT rooms.room_id,fact.room_sequence,fact.event_id
                FROM rooms
                LEFT JOIN im_v2.room_dispatch_progress p USING (room_id)
                LEFT JOIN LATERAL (
                    SELECT f.room_sequence,f.event_id FROM im_v2.room_dispatch_facts f
                    WHERE f.room_id=rooms.room_id
                      AND (p.room_id IS NULL OR (p.pending_through,p.pending_event_id)=(p.delivered_through,p.delivered_event_id))
                      AND (f.room_sequence,f.event_id)>(coalesce(p.delivered_through,0),
                          coalesce(p.delivered_event_id,\(bind: V2RoomDispatchPosition.initial.eventID)))
                      AND f.room_sequence<=rooms.room_sequence
                    ORDER BY f.room_sequence,f.event_id LIMIT 1
                ) fact ON fact.room_sequence-coalesce(p.delivered_through,0)<=1
                ORDER BY rooms.room_id
                """).all(decoding: RoomDispatchDiscoveryRow.self)
            let scheduled = try rows.compactMap { row -> (UUID, V2RoomDispatchAdvance)? in
                guard let sequence = row.room_sequence, let event = row.event_id else { return nil }
                guard sequence > 0 else { throw V2RoomDispatchError.corruptPersistence }
                return (row.room_id, .init(delivered: .initial, pending: .init(sequence: UInt64(sequence), eventID: event)))
            }
            try await advance(Dictionary(uniqueKeysWithValues: scheduled), in: sql)
            return (rows.count == scanLimit ? rows.last?.room_id : nil, scheduled.count)
        }
    }

    package func pendingPages(after room: UUID?, limit: Int, pageSize: Int) async throws -> [V2RoomDispatchPage] {
        guard (1...32).contains(limit), (1...256).contains(pageSize) else { throw V2RoomDispatchError.invalidInput }
        let rows = try await v2WithBoundedPostgresStatement(database: database, deadline: .now + .seconds(10)) { sql in
            (sql as? any V2ObservedDatabaseHandle)?.loanObservation?.setSQLPhase(.roomCDCPendingRead)
            return try await sql.raw("""
                WITH pending AS MATERIALIZED (
                    SELECT room_id,delivered_through,delivered_event_id,pending_through,pending_event_id,
                           active_sequence,active_event_id,recipient_after
                    FROM im_v2.room_dispatch_progress
                    WHERE (pending_through,pending_event_id)>(delivered_through,delivered_event_id)
                      AND (\(bind: room)::uuid IS NULL OR room_id>\(bind: room))
                    ORDER BY room_id LIMIT \(bind: limit)
                )
                SELECT pending.room_id,pending.delivered_through,pending.delivered_event_id,
                       pending.pending_through,pending.pending_event_id,
                       pending.active_sequence,pending.active_event_id,pending.recipient_after,
                       fact.event_id,fact.room_sequence,fact.membership_revision,fact.message_id,fact.sender_user_id,
                       fact.direct_recipient_user_id,fact.group_capacity_class,fact.mentioned_user_ids,fact.mentions_everyone,fact.created_at,
                       ARRAY(
                           SELECT DISTINCT m.user_id FROM im_v2.room_memberships m
                           WHERE m.room_id=pending.room_id AND m.joined_revision<=fact.membership_revision
                             AND (m.left_revision IS NULL OR m.left_revision>fact.membership_revision)
                             AND (pending.recipient_after IS NULL OR m.user_id>pending.recipient_after)
                           ORDER BY m.user_id LIMIT \(bind: pageSize + 1)
                       ) AS recipients
                FROM pending
                LEFT JOIN LATERAL (
                    WITH first_fact AS MATERIALIZED (
                        SELECT f.* FROM im_v2.room_dispatch_facts f
                        WHERE f.room_id=pending.room_id
                          AND (f.room_sequence,f.event_id)>(pending.delivered_through,pending.delivered_event_id)
                          AND (f.room_sequence,f.event_id)<=(pending.pending_through,pending.pending_event_id)
                          AND (pending.active_sequence IS NULL OR (f.room_sequence,f.event_id)=(pending.active_sequence,pending.active_event_id))
                        ORDER BY f.room_sequence,f.event_id LIMIT 1
                    ), available AS MATERIALIZED (
                        SELECT following.*,lag(following.room_sequence,1,f.room_sequence)
                            OVER (ORDER BY following.room_sequence,following.event_id) AS previous_sequence
                        FROM first_fact f
                        CROSS JOIN LATERAL (
                            SELECT a.* FROM im_v2.room_dispatch_facts a
                            WHERE a.room_id=pending.room_id
                              AND (a.room_sequence,a.event_id)>(f.room_sequence,f.event_id)
                            ORDER BY a.room_sequence,a.event_id LIMIT 255
                        ) following
                        WHERE f.can_coalesce AND pending.active_sequence IS NULL
                    ), first_boundary AS (
                        -- CDC owns the prefix through pending. Beyond it, a gap or a new
                        -- audience/effect boundary requires the stream to schedule that fact.
                        SELECT a.room_sequence,a.event_id FROM available a CROSS JOIN first_fact f
                        WHERE NOT a.can_coalesce OR a.membership_revision<>f.membership_revision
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
                  let created = row.created_at else { throw V2RoomDispatchError.corruptPersistence }
            let groupCapacity = row.group_capacity_class.flatMap(V2GroupCapacityClass.init(rawValue:))
            guard row.group_capacity_class == nil || groupCapacity != nil else { throw V2RoomDispatchError.corruptPersistence }
            let fact = V2RoomDispatchFact(eventID: event, messageID: row.message_id, roomID: .init(uuid: row.room_id),
                roomSequence: UInt64(sequence), membershipRevision: UInt64(revision),
                senderID: row.sender_user_id.map(UserID.init(uuid:)),
                directRecipientID: row.direct_recipient_user_id.map(UserID.init(uuid:)),
                groupCapacityClass: groupCapacity,
                mentionedUserIDs: Set(mentioned.map(UserID.init(uuid:))), mentionsEveryone: everyone,
                createdAtTimestamp: created)
            return V2RoomDispatchPage(fact: fact, recipients: row.recipients.prefix(pageSize).map(UserID.init(uuid:)),
                hasMore: row.recipients.count > pageSize, delivered: .init(sequence: delivered, eventID: row.delivered_event_id),
                pending: .init(sequence: pending, eventID: row.pending_event_id),
                activeSequence: row.active_sequence, activeEventID: row.active_event_id, previousRecipient: row.recipient_after)
        }
    }

    /// Claim any contiguous read-ahead together with the first audience page.
    /// Keep that head pinned until its last page, even as CDC advances pending.
    func complete(_ page: V2RoomDispatchPage, in sql: any SQLDatabase) async throws -> Bool {
        guard let room = page.fact.roomID.uuidValue, let sequence = Int64(exactly: page.fact.roomSequence) else {
            throw V2RoomDispatchError.invalidInput
        }
        let cursor = page.hasMore ? page.recipients.last?.uuidValue : nil
        let delivered = try v2PersistenceSigned(page.delivered.sequence, invalid: V2RoomDispatchError.corruptPersistence)
        let pending = try v2PersistenceSigned(page.pending.sequence, invalid: V2RoomDispatchError.corruptPersistence)
        let event = page.fact.eventID
        guard !page.hasMore || cursor != nil else { throw V2RoomDispatchError.corruptPersistence }
        (sql as? any V2ObservedDatabaseHandle)?.loanObservation?.setSQLPhase(.roomCDCProgressWrite)
        return try await sql.raw("""
                UPDATE im_v2.room_dispatch_progress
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
    let room_sequence: Int64?
    let event_id: UUID?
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
    let event_id: UUID?
    let room_sequence: Int64?
    let membership_revision: Int64?
    let message_id: UUID?
    let sender_user_id: UUID?
    let direct_recipient_user_id: UUID?
    let group_capacity_class: String?
    let mentioned_user_ids: [UUID]?
    let mentions_everyone: Bool?
    let created_at: V2PersistenceTimestamp?
    let recipients: [UUID]
}

private struct RoomDispatchAudienceRow: Decodable, Sendable {
    let delivered_through: Int64
    let delivered_event_id: UUID
    let pending_through: Int64
    let pending_event_id: UUID
    let recipients: [UUID]
}
