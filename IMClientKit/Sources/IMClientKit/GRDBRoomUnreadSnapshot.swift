import Foundation
import GRDB
import IMCore

extension GRDBLocalSyncStore {
    /// Reads authority and optimistic read receipts in one SQLite snapshot.
    /// Missing or locally revoked states stay absent, rather than becoming zero.
    public nonisolated func roomUnreadSnapshot(roomIDs: [RoomID]) async throws -> [RoomID: ClientConversationUnreadRow] {
        let identifiers = Array(Set(roomIDs.map(\.rawValue)))
        guard identifiers.count <= 1_000 else { throw RoomRecoveryPersistenceError.invalidWork }
        guard !identifiers.isEmpty else { return [:] }
        return try await databasePool.read { db in
            var result: [RoomID: ClientConversationUnreadRow] = [:]
            for start in stride(from: 0, to: identifiers.count, by: 100) {
                let ids = Array(identifiers[start..<min(start + 100, identifiers.count)])
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                let rows = try Row.fetchCursor(db, sql: """
                    \(Self.unreadQuery) AND state.room_id IN (\(placeholders))
                    """, arguments: StatementArguments(ids))
                while let row = try rows.next() {
                    if let value = try Self.unreadRow(row, db: db) { result[value.roomID] = value }
                }
            }
            return result
        }
    }

    /// The icon covers the whole account, including rooms with no visible list entry.
    /// Keep the push badge until discovery and the initial room observations are available.
    public nonisolated func accountUnreadBadgeCount(accountID: UserID, now: Date = Date()) async throws -> Int? {
        try await databasePool.read { db -> Int? in
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM room_recovery_scan scan
                    JOIN local_installation account ON account.singleton = scan.singleton
                        AND account.binding = scan.installation_binding AND account.user_id = scan.user_id
                    WHERE scan.singleton = 1 AND scan.user_id = ? AND scan.directory_complete = 1)
                    AND NOT EXISTS (SELECT 1 FROM room_recovery_work w
                        WHERE w.requires_state = 1 AND NOT EXISTS (
                            SELECT 1 FROM room_sync_states s WHERE s.room_id = w.room_id AND s.head >= w.target_head))
                """, arguments: [accountID.rawValue]) == true else { return nil }
            let rows = try Row.fetchCursor(db, sql: """
                \(Self.unreadQuery)
                AND state.unread_count > 0
                AND NOT EXISTS (SELECT 1 FROM conversation_states pref WHERE pref.room_id = state.room_id
                     AND (pref.is_archived = 1 OR pref.mute_until > ?))
                """, arguments: [now.timeIntervalSince1970])
            var total = 0
            while let row = try rows.next() {
                try Task.checkCancellation()
                guard let value = try Self.unreadRow(row, db: db) else { continue }
                total += Int(value.displayedUnread)
                if total >= RoomSynchronizationState.unreadBadgeLimit { return RoomSynchronizationState.unreadBadgeLimit }
            }
            return total
        }
    }

    private static let unreadQuery = """
        SELECT state.*, account.user_id AS viewer, member.membership_revision AS local_membership_revision, member.is_member AS local_is_member,
            (SELECT CASE WHEN COALESCE(MIN(CASE WHEN typeof(value) = 'integer' AND value > 0
                THEN 1 ELSE 0 END), 1) = 1 THEN MAX(value) ELSE -1 END FROM (
                SELECT read_through_room_sequence AS value FROM room_read_watermarks
                WHERE room_id = state.room_id
                UNION ALL
                SELECT desired_sequence AS value FROM read_receipt_intents WHERE room_id=state.room_id
                UNION ALL
                SELECT requested_sequence AS value FROM read_receipt_archives WHERE room_id=state.room_id
                UNION ALL
                SELECT r.requested_sequence AS value FROM read_receipt_operations r JOIN operation_work w ON w.work_id=r.work_id
                WHERE r.room_id=state.room_id AND w.execution_state NOT IN ('rejected','closed','cancelledLocally','expiredUnsubmitted')
            )) AS local_read
        FROM room_sync_states AS state
        JOIN room_recovery_scan AS scan ON scan.singleton = 1
        JOIN local_installation AS account ON account.singleton = scan.singleton
            AND account.binding = scan.installation_binding AND account.user_id = scan.user_id
        LEFT JOIN room_membership_states AS member ON member.room_id = state.room_id
        LEFT JOIN room_event_authorizations AS auth ON auth.room_id = state.room_id
        LEFT JOIN room_profile_projections AS profile ON profile.room_id = state.room_id
        WHERE COALESCE(auth.is_authorized, 1) = 1 AND COALESCE(profile.is_group_event_authorized, 1) = 1
        """

    private static func unreadRow(_ row: Row, db: Database) throws -> ClientConversationUnreadRow? {
        let room = try RoomID(row["room_id"] as String)
        let state = try RoomSynchronizationState(roomID: room,
            ownerEpoch: Self.storageUnsigned(row, column: "owner_epoch"),
            viewerMembershipRevision: Self.storageUnsigned(row, column: "membership_revision"),
            head: Self.storageUnsigned(row, column: "head"), trimmedThrough: Self.storageUnsigned(row, column: "trimmed_through"),
            readThrough: Self.storageUnsigned(row, column: "read_through"),
            latestOwnMessageSequence: Self.storageUnsigned(row, column: "latest_own_sequence"),
            unreadCount: Self.storageUnsigned(row, column: "unread_count"))
        // Validate membership before filtering: SQL ordering can hide a corrupt revision.
        let memberValue: DatabaseValue = row["local_membership_revision"]
        if !memberValue.isNull {
            let revision = try Self.storageUnsigned(row, column: "local_membership_revision")
            guard revision > 0 else { throw ClientSyncError.storageRangeExceeded }
            if revision > state.viewerMembershipRevision ||
                (revision == state.viewerMembershipRevision && !(row["local_is_member"] as Bool)) { return nil }
        }
        // NULL means no candidate; -1 is the aggregate's invalid-candidate sentinel.
        let localValue: DatabaseValue = row["local_read"]
        let local = try localValue.isNull ? nil : Self.storageUnsigned(row, column: "local_read")
        var displayed = ClientConversationUnread.displayedUnread(serverUnread: state.unreadCount,
            head: state.head, localWatermark: local, latestOwnMessage: state.latestOwnMessageSequence)
        // A local read may split a page containing own replies, edits and withdrawals.
        // Count only a fully covered suffix, capped at the authoritative observation.
        if displayed > 0, let local, local > state.readThrough, local >= state.trimmedThrough,
           let count = try Int.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM (
                    SELECT 1 FROM message_projections
                    WHERE room_id = ? AND room_sequence > ? AND room_sequence <= ?
                        AND sender_user_id <> ? AND is_withdrawn = 0 LIMIT ?
                ))
                WHERE MAX(COALESCE((SELECT applied_room_sequence FROM group_event_cursors WHERE room_id = ?), 0),
                          COALESCE((SELECT tail_applied_room_sequence FROM room_event_tail_cursors WHERE room_id = ?), 0)) >= ?
                    AND NOT EXISTS (SELECT 1 FROM group_event_cursors
                        WHERE room_id = ? AND log_trimmed_through_room_sequence > ?)
                    AND NOT EXISTS (SELECT 1 FROM room_event_gaps
                        WHERE room_id = ? AND end_seq > ? AND start_seq <= ?)
                """, arguments: [room.rawValue, Int64(local), Int64(state.head), row["viewer"] as String, Int(displayed),
                    room.rawValue, room.rawValue, Int64(state.head), room.rawValue, Int64(local),
                    room.rawValue, Int64(local), Int64(state.head)]) {
            displayed = UInt64(count)
        }
        return .init(roomID: room, head: state.head, serverUnreadCount: state.unreadCount,
                     localReadWatermark: local, displayedUnread: displayed)
    }
}
