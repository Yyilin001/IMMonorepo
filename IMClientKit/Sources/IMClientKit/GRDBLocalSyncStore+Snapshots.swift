import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

extension GRDBLocalSyncStore {
    public func importedSnapshotManifest(for reset: ClientResetRequired) throws -> ClientSnapshotManifest? {
        try databasePool.read { db in
            guard let cursor = try Self.readCursor(db),
                  cursor.state == .resetPending,
                  cursor.pendingReset == reset
            else { throw ClientSyncError.resetFenceMismatch }
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT snapshot_id, generation, base_sequence, root_digest,
                       next_sync_token, receipt, capability_profile, page_count,
                       total_items, total_bytes
                FROM snapshot_import
                WHERE snapshot_id = ?
                """,
                arguments: [reset.snapshotID.rawValue]
            ) else { return nil }
            guard (try Self.storageInteger(row, column: "generation")) == (try Self.storageInteger(reset.generation)),
                  (try Self.storageInteger(row, column: "base_sequence")) == (try Self.storageInteger(reset.baseSequence)),
                  let pageCount = Int(exactly: try Self.storageInteger(row, column: "page_count"))
            else { throw ClientSyncError.snapshotMismatch }
            return try .init(
                reset: reset,
                rootDigest: row["root_digest"],
                pageCount: pageCount,
                totalItems: Self.storageUnsigned(row, column: "total_items"),
                totalBytes: Self.storageUnsigned(row, column: "total_bytes"),
                nextSyncToken: .init(row["next_sync_token"] as String),
                receipt: .init(row["receipt"] as String),
                capabilityProfile: row["capability_profile"]
            )
        }
    }

    public func beginSnapshotImport(_ manifest: ClientSnapshotManifest, initialDigest: String) throws {
        try databasePool.write { db in
            try Self.validatePersistable(manifest)
            guard initialDigest == SnapshotV3Digest.initial(
                    baseSequence: manifest.reset.baseSequence,
                    capabilityProfile: manifest.capabilityProfile
                  ),
                  let cursor = try Self.readCursor(db),
                  cursor.pendingReset == manifest.reset,
                  cursor.state == .resetPending
            else { throw ClientSyncError.resetFenceMismatch }

            if try Self.matchesSnapshotImport(manifest, db: db) {
                guard try Self.snapshotShadowTablesExist(db: db) else {
                    throw ClientSyncError.snapshotProjectionConflict
                }
                return
            }
            guard cursor.state == .resetPending,
                  try Row.fetchOne(db, sql: "SELECT 1 FROM snapshot_import LIMIT 1") == nil
            else { throw ClientSyncError.snapshotMismatch }

            try Self.dropSnapshotShadowTables(db: db)
            try Self.dropRetiredSnapshotTables(db: db)
            try Self.createSnapshotShadowTables(db: db)
            try db.execute(
                sql: """
                INSERT INTO snapshot_import
                    (snapshot_id, generation, base_sequence, root_digest,
                     next_sync_token, receipt, capability_profile, page_count,
                     total_items, total_bytes, rolling_digest)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    manifest.reset.snapshotID.rawValue,
                    try Self.storageInteger(manifest.reset.generation),
                    try Self.storageInteger(manifest.reset.baseSequence),
                    manifest.rootDigest,
                    manifest.nextSyncToken.rawValue,
                    manifest.receipt.rawValue,
                    manifest.capabilityProfile,
                    manifest.pageCount,
                    try Self.storageInteger(manifest.totalItems),
                    try Self.storageInteger(manifest.totalBytes),
                    initialDigest,
                ]
            )
        }
    }

    public func nextSnapshotPageIndex(for manifest: ClientSnapshotManifest) throws -> Int {
        try databasePool.read { db in
            guard try Self.matchesSnapshotImport(manifest, db: db),
                  let cursor = try Self.readCursor(db),
                  cursor.pendingReset == manifest.reset,
                  cursor.state == .resetPending,
                  let row = try Row.fetchOne(
                    db,
                    sql: "SELECT next_page_index FROM snapshot_import WHERE snapshot_id = ?",
                    arguments: [manifest.reset.snapshotID.rawValue]
                  ),
                  let index = Int(exactly: try Self.storageInteger(row, column: "next_page_index")),
                  (0 ... manifest.pageCount).contains(index)
            else { throw ClientSyncError.snapshotMismatch }
            return index
        }
    }

    public func applySnapshotPage(_ page: ClientSnapshotPage, for manifest: ClientSnapshotManifest) throws {
        try databasePool.write { db in
            guard try Self.matchesSnapshotImport(manifest, db: db),
                  let cursor = try Self.readCursor(db),
                  cursor.state == .resetPending,
                  cursor.pendingReset == manifest.reset,
                  let state = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT next_page_index, rolling_digest, last_projection_kind,
                           last_entity_key, applied_items, applied_bytes
                    FROM snapshot_import
                    WHERE snapshot_id = ?
                    """,
                    arguments: [manifest.reset.snapshotID.rawValue]
                  )
            else { throw ClientSyncError.snapshotMismatch }

            guard let expectedIndex = Int(exactly: try Self.storageInteger(state, column: "next_page_index"))
            else { throw ClientSyncError.storageRangeExceeded }
            let previousDigest: String = state["rolling_digest"]
            let lastKind: String? = state["last_projection_kind"]
            let lastEntity: String? = state["last_entity_key"]
            let appliedItems = try Self.storageInteger(state, column: "applied_items")
            let appliedBytes = try Self.storageInteger(state, column: "applied_bytes")
            guard expectedIndex >= 0, appliedItems >= 0, appliedBytes >= 0,
                  page.index == expectedIndex,
                  page.index < manifest.pageCount,
                  SnapshotV3Digest.page(page.payload) == page.digest
            else { throw ClientSyncError.snapshotMismatch }

            let decoded: SnapshotProjectionV3Page
            do { decoded = try SnapshotProjectionV3Codec.decode(page.payload) }
            catch { throw ClientSyncError.snapshotProjectionConflict }
            let followsPreviousPage: Bool
            switch (lastKind, lastEntity) {
            case (nil, nil):
                followsPreviousPage = true
            case let (.some(kind), .some(entity)):
                followsPreviousPage = try SnapshotProjectionKey(
                    projectionKind: kind,
                    entityKey: entity
                ) < decoded.firstKey
            default:
                followsPreviousPage = false
            }
            guard decoded.items.count == page.itemCount,
                  decoded.firstKey == page.firstKey,
                  decoded.lastKey == page.lastKey,
                  followsPreviousPage
            else { throw ClientSyncError.snapshotProjectionConflict }
            for item in decoded.items {
                guard item.sequence <= manifest.reset.baseSequence else {
                    throw ClientSyncError.snapshotProjectionConflict
                }
            }

            let nextDigest = SnapshotV3Digest.next(
                previous: previousDigest,
                pageIndex: UInt32(page.index),
                pageDigest: page.digest,
                firstKey: page.firstKey,
                lastKey: page.lastKey,
                itemCount: UInt32(page.itemCount)
            )
            guard let nextItemCount = Int64(exactly: decoded.items.count).flatMap({ appliedItems.addingReportingOverflow($0).overflow ? nil : appliedItems + $0 }),
                  let pageByteCount = Int64(exactly: page.payload.count),
                  !appliedBytes.addingReportingOverflow(pageByteCount).overflow
            else { throw ClientSyncError.storageRangeExceeded }
            let nextByteCount = appliedBytes + pageByteCount
            guard UInt64(nextItemCount) <= manifest.totalItems,
                  UInt64(nextByteCount) <= manifest.totalBytes
            else { throw ClientSyncError.snapshotProjectionConflict }

            for item in decoded.items {
                try Self.applySnapshotItem(item, db: db)
            }

            try db.execute(
                sql: """
                UPDATE snapshot_import
                SET next_page_index = ?, rolling_digest = ?,
                    last_projection_kind = ?, last_entity_key = ?,
                    applied_items = ?, applied_bytes = ?
                WHERE snapshot_id = ? AND next_page_index = ?
                """,
                arguments: [
                    expectedIndex + 1,
                    nextDigest,
                    page.lastKey.projectionKind,
                    page.lastKey.entityKey,
                    nextItemCount,
                    nextByteCount,
                    manifest.reset.snapshotID.rawValue,
                    expectedIndex,
                ]
            )
            guard db.changesCount == 1 else { throw ClientSyncError.snapshotMismatch }
        }
    }

    public func activateAcknowledgedSnapshot(_ manifest: ClientSnapshotManifest) throws {
        try databasePool.write { db in
            try Self.validatePersistable(manifest)
            guard try Self.matchesSnapshotImport(manifest, db: db),
                  let cursor = try Self.readCursor(db),
                  cursor.state == .resetPending,
                  cursor.pendingReset == manifest.reset,
                  try Row.fetchOne(db, sql: "SELECT 1 FROM reset_rollback WHERE singleton = 1") != nil,
                  try Bool.fetchOne(
                    db,
                    sql: "SELECT activation_prepared FROM snapshot_import WHERE snapshot_id = ?",
                    arguments: [manifest.reset.snapshotID.rawValue]
                  ) == true
            else { throw ClientSyncError.snapshotMismatch }

            guard let state = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT next_page_index, rolling_digest, applied_items, applied_bytes
                    FROM snapshot_import WHERE snapshot_id = ?
                    """,
                    arguments: [manifest.reset.snapshotID.rawValue]
                  ),
                  (try Self.storageInteger(state, column: "next_page_index")) == Int64(manifest.pageCount),
                  (state["rolling_digest"] as String) == manifest.rootDigest,
                  UInt64(exactly: try Self.storageInteger(state, column: "applied_items")) == manifest.totalItems,
                  UInt64(exactly: try Self.storageInteger(state, column: "applied_bytes")) == manifest.totalBytes
            else { throw ClientSyncError.snapshotMismatch }

            // Every data-proportional copy, filter, derived-table rebuild and
            // index build completed before the server ACK. This transaction
            // performs a fixed number of schema renames plus the generation
            // fence; it does not scan projection rows or amplify them into WAL.
            let triggers = try Self.suspendApplicationTriggers(db: db)
            for table in Self.snapshotOrdinaryBankTables {
                try db.execute(sql: "ALTER TABLE \(table) RENAME TO \(Self.snapshotRetiredTable(for: table))")
                try db.execute(sql: "ALTER TABLE \(Self.snapshotShadowTable(for: table)) RENAME TO \(table)")
            }
            try db.execute(
                sql: "ALTER TABLE contact_profile_search RENAME TO \(Self.snapshotRetiredTable(for: "contact_profile_search"))"
            )
            try db.execute(
                sql: "ALTER TABLE \(Self.snapshotShadowTable(for: "contact_profile_search")) RENAME TO contact_profile_search"
            )
            try Self.restoreApplicationTriggers(triggers, db: db)
            // Evidence was computed against verified shadows before ACK.
            // Only the indexed, quota-bounded send metadata changes here; no
            // projection scan is added to the fixed bank activation.
            try db.execute(sql: "UPDATE message_send_operations SET accepted_projection_observed=1,projection_observed_snapshot_id=NULL WHERE projection_observed_snapshot_id=?",
                arguments: [manifest.reset.snapshotID.rawValue])

            try db.execute(
                sql: """
                INSERT INTO snapshots
                    (singleton, snapshot_id, generation, base_sequence,
                     root_digest, next_sync_token, acknowledgement_receipt)
                VALUES (1, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(singleton) DO UPDATE SET
                    snapshot_id = excluded.snapshot_id,
                    generation = excluded.generation,
                    base_sequence = excluded.base_sequence,
                    root_digest = excluded.root_digest,
                    next_sync_token = excluded.next_sync_token,
                    acknowledgement_receipt = excluded.acknowledgement_receipt
                """,
                arguments: [
                    manifest.reset.snapshotID.rawValue,
                    try Self.storageInteger(manifest.reset.generation),
                    try Self.storageInteger(manifest.reset.baseSequence),
                    manifest.rootDigest,
                    manifest.nextSyncToken.rawValue,
                    manifest.receipt.rawValue,
                ]
            )
            try Self.writeCursor(try .init(
                state: .ready,
                generation: manifest.reset.generation,
                appliedSequence: manifest.reset.baseSequence,
                serverAcknowledgedSequence: manifest.reset.baseSequence,
                syncToken: manifest.nextSyncToken,
                pendingAcknowledgementReceipt: nil,
                pendingAcknowledgementSequence: nil,
                pendingReset: nil
            ), db: db)
            // Snapshot heads cannot enqueue live work while shadows are being
            // imported. A new bounded reconciliation covers the activated bank;
            // the account stream retains changes beyond this snapshot's cursor.
            try db.execute(sql: "UPDATE room_recovery_scan SET cursor = NULL, topology_generation = NULL, directory_complete = 0, directory_round = ? WHERE singleton = 1", arguments: [UUID().uuidString])
            try db.execute(sql: "DELETE FROM sync_rebuild_requests")
            try db.execute(sql: "DELETE FROM snapshot_import WHERE snapshot_id = ?", arguments: [manifest.reset.snapshotID.rawValue])
            try db.execute(sql: "DELETE FROM reset_rollback WHERE singleton = 1")
        }
    }

    public func prepareSnapshotActivation(_ manifest: ClientSnapshotManifest) throws {
        try databasePool.write { db in
            try Self.validatePersistable(manifest)
            guard try Self.matchesSnapshotImport(manifest, db: db),
                  let cursor = try Self.readCursor(db),
                  cursor.state == .resetPending,
                  cursor.pendingReset == manifest.reset,
                  let state = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT next_page_index, rolling_digest, applied_items,
                           applied_bytes, activation_prepared
                    FROM snapshot_import WHERE snapshot_id = ?
                    """,
                    arguments: [manifest.reset.snapshotID.rawValue]
                  ),
                  (try Self.storageInteger(state, column: "next_page_index")) == Int64(manifest.pageCount),
                  (state["rolling_digest"] as String) == manifest.rootDigest,
                  UInt64(exactly: try Self.storageInteger(state, column: "applied_items")) == manifest.totalItems,
                  UInt64(exactly: try Self.storageInteger(state, column: "applied_bytes")) == manifest.totalBytes
            else { throw ClientSyncError.snapshotMismatch }
            if state["activation_prepared"] as Bool { return }

            try Self.validateSnapshotMembershipFences(table: Self.snapshotShadowTable(for: "room_membership_states"), db: db)
            try Self.persistAccountPreferenceFloors(db:db)
            try Self.prepareProfileSecurityFloorShadow(db: db)
            try Self.prepareDeviceOwnedIdentityShadow(db: db)
            // Direct-room eligibility is represented by the device identity
            // shadow, so it must be prepared (and invalidations applied)
            // before deciding which independent room-log cursors survive.
            try Self.preserveRoomLogProjection(inSnapshotShadows: db)
            let revokedRooms = try String.fetchCursor(db, sql: "SELECT room_id FROM \(Self.snapshotShadowTable(for: "room_membership_states")) WHERE is_member = 0")
            while let roomID = try revokedRooms.next() {
                try Self.purgeRoomProjection(roomID: roomID, target: .snapshotShadow, db: db)
            }
            try Self.rebuildConversationSummaries(
                messages: Self.snapshotShadowTable(for: "message_projections"),
                summaries: Self.snapshotShadowTable(for: "conversation_summaries"),
                db: db
            )
            try Self.rebuildConversationListEntries(
                messages: Self.snapshotShadowTable(for: "message_projections"),
                summaries: Self.snapshotShadowTable(for: "conversation_summaries"),
                roomProfiles: Self.snapshotShadowTable(for: "room_profile_projections"),
                directProfiles: Self.snapshotShadowTable(for: "direct_room_profile_projections"),
                directIdentities: Self.snapshotShadowTable(for: "direct_room_identities"),
                conversationStates: Self.snapshotShadowTable(for: "conversation_states"),
                entries: Self.snapshotShadowTable(for: "conversation_list_entries"),
                db: db
            )
            // Queue metadata work before ACK; activation only swaps this bank.
            // Descriptors stay in the authoritative message projection, never
            // in a second independently writable resource payload queue.
            try db.execute(sql: """
                INSERT OR REPLACE INTO \(Self.snapshotShadowTable(for: "resource_projection_index_jobs"))
                    (message_id,room_id,queued_revision)
                SELECT message_id,room_id,message_revision FROM \(Self.snapshotShadowTable(for: "message_projections"))
                WHERE media_ids<>'[]' AND is_withdrawn=0
                """)
            try Self.prepareContactSearchShadow(db: db)
            try Self.prepareMessageSearchControlShadow(db: db)
            try Self.createSnapshotShadowIndexes(db: db)
            try Self.prepareAcceptedSendSnapshotEvidence(snapshotID: manifest.reset.snapshotID.rawValue, db: db)
            try db.execute(
                sql: "UPDATE snapshot_import SET activation_prepared = 1 WHERE snapshot_id = ?",
                arguments: [manifest.reset.snapshotID.rawValue]
            )
            guard db.changesCount == 1 else { throw ClientSyncError.snapshotMismatch }
        }
    }

    public func cleanupRetiredSnapshotTables() throws {
        try databasePool.write { db in
            guard try Self.readCursor(db)?.state == .ready else { return }
            try Self.dropRetiredSnapshotTables(db: db)
        }
    }

    private static let snapshotProjectionTables = [
        "message_projections",
        "message_tombstones",
        "message_effects",
        "moderation_projections",
        "room_control_projections",
        "room_profile_projections",
        "room_membership_states",
        "direct_room_profile_projections",
        "direct_read_receipt_projections",
        "room_read_watermarks",
        "account_room_heads",
        "read_receipt_preference",
        "profile_views",
        "profile_invalidations",
        "contact_alias_invalidations",
        "relationship_projections",
        "user_block_projections",
        "stranger_message_preference",
        "user_add_preference",
        "live_activity_preference",
        "conversation_states",
        "favorite_snapshots",
        "timeline_activity_projections",
        "direct_sending_capabilities",
        "group_pinned_messages",
        "pin_effects",
        "group_announcements",
        "announcement_effects",
        "group_avatar_invalidations",
        "group_avatar_effects",
        "group_nickname_invalidations",
        "group_nickname_effects",
        "group_role_policies",
        "group_role_policy_baselines",
        "role_policy_effects",
        "group_member_roles",
        "member_effects",
        "group_permission_revisions",
    ]

    /// 组成可原子替换的本地投影库的表集合。
    ///
    /// 设备自有的身份缓存会在应用权威失效后复制过去，而同步事件与搜索任务刻意从空开始。
    static let snapshotOrdinaryBankTables = snapshotProjectionTables + [
        "group_events",
        "group_event_cursors",
        "conversation_summaries",
        "conversation_list_entries",
        "direct_room_identities",
        "sync_events",
        "message_search_jobs",
        "message_search_state",
        "resource_projection_index_jobs",
    ]

    private static let snapshotVirtualBankTables = ["contact_profile_search"]

    /// 在快照影子表中保留房间日志投影。
    ///
    /// 快照 V3 产物是用户同步流的规范基线，而房间日志历史拥有自己的持久化游标：
    /// 直接替换其行会让游标领先于可见投影。因此这里只保留仍出现在传入基线中的房间日志；
    /// 已被移出群或被吊销私聊身份的房间会丢弃本地事件历史，而不是借此获得新的读取权限。
    ///
    /// - Parameter db: 执行快照导入的数据库。
    /// - Throws: 查询或写入失败时抛出。
    private static func preserveRoomLogProjection(inSnapshotShadows db: Database) throws {
        let shadowRooms = snapshotShadowTable(for: "room_profile_projections")
        let shadowDirectProfiles = snapshotShadowTable(for: "direct_room_profile_projections")
        let shadowDirectIdentities = snapshotShadowTable(for: "direct_room_identities")
        let shadowMessages = snapshotShadowTable(for: "message_projections")
        let shadowTombstones = snapshotShadowTable(for: "message_tombstones")
        let shadowModeration = snapshotShadowTable(for: "moderation_projections")
        let shadowRoomControl = snapshotShadowTable(for: "room_control_projections")
        let shadowTimeline = snapshotShadowTable(for: "timeline_activity_projections")
        let shadowAnnouncements = snapshotShadowTable(for: "group_announcements")
        let shadowRolePolicies = snapshotShadowTable(for: "group_role_policies")
        let shadowMemberRoles = snapshotShadowTable(for: "group_member_roles")
        let shadowPermissionRevisions = snapshotShadowTable(for: "group_permission_revisions")
        // Preserve the independent room log for every currently authorized room.

        // A personal snapshot may precede the independent room log. Preserve a
        // newer owner only when its exact source is in that retained room log;
        // an absent or unauthorized room in the snapshot cannot be resurrected.
        try db.execute(sql: """
            UPDATE \(shadowRooms) AS incoming
            SET (source_event_id, owner_user_id, membership_revision) =
                (live.source_event_id, live.owner_user_id, live.membership_revision)
            FROM room_profile_projections AS live
            WHERE incoming.room_id=live.room_id AND incoming.is_group_event_authorized=1
              AND live.is_group_event_authorized=1 AND live.membership_revision>incoming.membership_revision
              AND EXISTS (SELECT 1 FROM group_events AS event
                  WHERE event.room_id=live.room_id AND event.source_event_id=live.source_event_id)
            """)

        let authorizedRoomsSQL = """
                    SELECT room_id
                    FROM \(shadowRooms)
                    WHERE is_group_event_authorized = 1
                    UNION
                    SELECT direct.room_id
                    FROM (
                        SELECT room_id FROM \(shadowDirectProfiles)
                        UNION
                        SELECT room_id FROM \(shadowDirectIdentities)
                    ) AS direct
                    LEFT JOIN room_event_authorizations AS authorization
                      ON authorization.room_id = direct.room_id
                    WHERE COALESCE(authorization.is_authorized, 1) = 1
            """
        func copyRoomRows(table: String, shadow: String, positiveSequence: String? = nil) throws {
            if let column = positiveSequence {
                if try Bool.fetchOne(db, sql: """
                    WITH room_log_rooms AS (\(authorizedRoomsSQL))
                    SELECT EXISTS (
                        SELECT 1 FROM (
                            SELECT \(column) AS value FROM \(shadow)
                            UNION ALL SELECT live.\(column) FROM \(table) AS live
                            JOIN room_log_rooms AS room ON room.room_id = live.room_id
                        ) WHERE typeof(value) <> 'integer' OR value <= 0
                    )
                    """) == true { throw ClientProjectionError.invalidMessagePayload }
            }
            try db.execute(sql: """
                WITH room_log_rooms AS (\(authorizedRoomsSQL))
                INSERT INTO \(shadow)
                SELECT live.*
                FROM \(table) AS live
                JOIN room_log_rooms AS room ON room.room_id = live.room_id
                ON CONFLICT DO NOTHING
                """)
        }

        if try Bool.fetchOne(db, sql: """
            WITH authorized AS (\(authorizedRoomsSQL))
            SELECT EXISTS (
                SELECT 1 FROM (
                    SELECT room_sequence, timeline_sequence, message_revision FROM \(shadowMessages)
                    UNION ALL
                    SELECT live.room_sequence, live.timeline_sequence, live.message_revision
                    FROM message_projections AS live JOIN authorized AS room ON room.room_id = live.room_id
                ) WHERE typeof(room_sequence) <> 'integer' OR room_sequence <= 0
                    OR typeof(timeline_sequence) <> 'integer' OR timeline_sequence < 0
                    OR typeof(message_revision) <> 'integer' OR message_revision <= 0
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try copyRoomRows(table: "message_projections", shadow: shadowMessages)
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM (
                    SELECT message_revision FROM \(shadowTombstones)
                    UNION ALL SELECT tombstone.message_revision FROM message_tombstones AS tombstone
                    JOIN \(shadowMessages) AS message ON message.message_id = tombstone.message_id
                ) WHERE typeof(message_revision) <> 'integer' OR message_revision <= 1
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try db.execute(sql: """
            INSERT INTO \(shadowTombstones)
            SELECT tombstone.*
            FROM message_tombstones AS tombstone
            JOIN \(shadowMessages) AS message ON message.message_id = tombstone.message_id
            ON CONFLICT DO NOTHING
            """)
        try preserveMessageEffectsInSnapshot(db: db)
        try copyRoomRows(table: "moderation_projections", shadow: shadowModeration, positiveSequence: "room_sequence")
        try copyRoomRows(table: "room_control_projections", shadow: shadowRoomControl, positiveSequence: "room_sequence")
        try copyRoomRows(table: "timeline_activity_projections", shadow: shadowTimeline, positiveSequence: "timeline_sequence")
        try preservePinnedMessagesInSnapshot(db: db)
        try copyRoomRows(table: "group_announcements", shadow: shadowAnnouncements)
        try preserveGroupAvatarInvalidations(authorizedRoomsSQL: authorizedRoomsSQL, db: db)
        try preserveGroupNicknameInvalidations(authorizedRoomsSQL: authorizedRoomsSQL, db: db)
        try preserveContactAliasInvalidations(db: db)
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM (
                    SELECT revision, room_sequence FROM \(shadowAnnouncements)
                    UNION ALL SELECT revision, room_sequence FROM \(snapshotShadowTable(for: "announcement_effects"))
                    UNION ALL SELECT effect.revision, effect.room_sequence FROM announcement_effects AS effect
                    JOIN \(shadowAnnouncements) AS state ON state.room_id = effect.room_id
                ) WHERE typeof(revision) <> 'integer' OR revision <= 0
                    OR (room_sequence IS NOT NULL AND (typeof(room_sequence) <> 'integer' OR room_sequence <= 0))
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try db.execute(sql: """
            INSERT INTO \(snapshotShadowTable(for: "announcement_effects"))
            SELECT effect.* FROM announcement_effects AS effect
            JOIN \(shadowAnnouncements) AS state ON state.room_id = effect.room_id
            WHERE effect.revision <= state.revision
              AND (effect.revision < state.revision OR
                   (effect.source_event_id = state.source_event_id AND effect.canonical_digest = state.canonical_digest))
            ON CONFLICT DO NOTHING
            """)
        let shadowPolicyBaselines = snapshotShadowTable(for: "group_role_policy_baselines")
        // Validate candidates before membership comparisons can silently discard corruption.
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM group_role_policy_baselines AS baseline
                JOIN room_profile_projections AS live ON live.room_id = baseline.room_id
                JOIN \(shadowRooms) AS incoming ON incoming.room_id = baseline.room_id
                WHERE live.is_group_event_authorized = 1 AND incoming.is_group_event_authorized = 1
                  AND (typeof(baseline.permission_revision) <> 'integer' OR baseline.permission_revision <= 0
                    OR typeof(baseline.membership_revision) <> 'integer' OR baseline.membership_revision <= 0
                    OR typeof(baseline.room_sequence) <> 'integer' OR baseline.room_sequence < 0
                    OR typeof(live.membership_revision) <> 'integer' OR live.membership_revision <= 0
                    OR typeof(incoming.membership_revision) <> 'integer' OR incoming.membership_revision <= 0)
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try db.execute(sql: """
            INSERT INTO \(shadowPolicyBaselines)
            SELECT baseline.* FROM group_role_policy_baselines AS baseline
            JOIN room_profile_projections AS live ON live.room_id = baseline.room_id
            JOIN \(shadowRooms) AS incoming ON incoming.room_id = baseline.room_id
            WHERE live.is_group_event_authorized = 1 AND incoming.is_group_event_authorized = 1
              AND live.membership_revision = incoming.membership_revision AND live.source_event_id = incoming.source_event_id
              AND baseline.membership_revision <= incoming.membership_revision
            ON CONFLICT DO NOTHING
            """)
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM \(shadowRolePolicies) AS policy JOIN \(shadowPolicyBaselines) AS baseline ON baseline.room_id = policy.room_id
                WHERE policy.revision = baseline.permission_revision AND policy.permissions <>
                    CASE policy.role WHEN 'admin' THEN baseline.admin_permissions ELSE baseline.member_permissions END
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try preserveRolePoliciesInSnapshot(db: db)
        let shadowPolicyEffects = snapshotShadowTable(for: "role_policy_effects")
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM (
                    SELECT revision, room_sequence FROM \(shadowPolicyEffects)
                    UNION ALL SELECT effect.revision, effect.room_sequence FROM role_policy_effects AS effect
                    WHERE EXISTS (SELECT 1 FROM \(shadowRolePolicies) AS state
                        WHERE state.room_id = effect.room_id AND state.role = effect.role)
                       OR EXISTS (SELECT 1 FROM \(shadowPolicyBaselines) AS baseline WHERE baseline.room_id = effect.room_id)
                       OR EXISTS (SELECT 1 FROM \(shadowPolicyEffects) AS incoming
                        WHERE incoming.room_id = effect.room_id AND incoming.source_event_id = effect.source_event_id)
                ) WHERE typeof(revision) <> 'integer' OR revision <= 0
                    OR (room_sequence IS NOT NULL AND (typeof(room_sequence) <> 'integer' OR room_sequence <= 0))
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM role_policy_effects AS live
                LEFT JOIN \(shadowRolePolicies) AS state ON state.room_id = live.room_id AND state.role = live.role
                LEFT JOIN \(shadowPolicyBaselines) AS baseline ON baseline.room_id = live.room_id
                JOIN \(shadowPolicyEffects) AS incoming ON incoming.source_event_id = live.source_event_id AND incoming.room_id = live.room_id
                WHERE live.revision <= MAX(COALESCE(state.revision, 0), COALESCE(baseline.permission_revision, 0)) AND (
                    live.role <> incoming.role OR live.revision <> incoming.revision OR live.canonical_digest <> incoming.canonical_digest
                    OR (live.room_sequence IS NOT NULL AND incoming.room_sequence IS NOT NULL AND live.room_sequence <> incoming.room_sequence)
                )
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try db.execute(sql: """
            INSERT INTO \(shadowPolicyEffects)
            SELECT effect.* FROM role_policy_effects AS effect
            LEFT JOIN \(shadowRolePolicies) AS state ON state.room_id = effect.room_id AND state.role = effect.role
            LEFT JOIN \(shadowPolicyBaselines) AS baseline ON baseline.room_id = effect.room_id
            WHERE effect.revision <= MAX(COALESCE(state.revision, 0), COALESCE(baseline.permission_revision, 0))
              AND (effect.revision <= COALESCE(baseline.permission_revision, 0) OR effect.revision < state.revision OR
                   (effect.source_event_id = state.source_event_id AND effect.canonical_digest = state.canonical_digest))
            ON CONFLICT(source_event_id, room_id) DO UPDATE SET room_sequence = COALESCE(\(shadowPolicyEffects).room_sequence, excluded.room_sequence)
            """)
        let shadowMemberEffects = snapshotShadowTable(for: "member_effects")
        // Validate source history before conflict joins and newest-member reduction.
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM (
                    SELECT membership_revision, room_sequence, projection_sequence FROM \(shadowMemberEffects)
                    UNION ALL
                    SELECT live.membership_revision, live.room_sequence, live.projection_sequence
                    FROM member_effects AS live
                    WHERE EXISTS (SELECT 1 FROM \(shadowRooms) AS room
                        WHERE room.room_id = live.room_id AND room.is_group_event_authorized = 1)
                       OR EXISTS (SELECT 1 FROM \(shadowMemberEffects) AS incoming
                        WHERE (incoming.source_event_id = live.source_event_id AND incoming.user_id = live.user_id))
                ) WHERE typeof(membership_revision) <> 'integer' OR membership_revision <= 0
                    OR typeof(projection_sequence) <> 'integer' OR projection_sequence <= 0
                    OR (room_sequence IS NOT NULL AND (typeof(room_sequence) <> 'integer' OR room_sequence <= 0))
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM member_effects AS live
                JOIN \(shadowRooms) AS room ON room.room_id = live.room_id AND room.is_group_event_authorized = 1
                JOIN \(shadowMemberEffects) AS incoming ON (incoming.source_event_id = live.source_event_id AND incoming.user_id = live.user_id)
                    OR (incoming.room_id = live.room_id AND incoming.user_id = live.user_id AND incoming.membership_revision = live.membership_revision)
                WHERE incoming.source_event_id <> live.source_event_id OR incoming.canonical_digest <> live.canonical_digest
                    OR (incoming.room_sequence IS NOT NULL AND live.room_sequence IS NOT NULL AND incoming.room_sequence <> live.room_sequence)
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try copyRoomRows(table: "member_effects", shadow: shadowMemberEffects)
        try db.execute(sql: """
            UPDATE \(shadowMemberEffects) SET room_sequence = (
                SELECT live.room_sequence FROM member_effects AS live WHERE live.source_event_id = \(shadowMemberEffects).source_event_id AND live.user_id = \(shadowMemberEffects).user_id
            ) WHERE room_sequence IS NULL
            """)
        // The merged source history, including removals and re-additions, is
        // authoritative for each member; copying role rows alone resurrects roles.
        try db.execute(sql: "DELETE FROM \(shadowMemberRoles)")
        try db.execute(sql: """
            INSERT INTO \(shadowMemberRoles) (room_id, user_id, role, membership_revision, room_sequence)
            SELECT effect.room_id, effect.user_id, effect.role, effect.membership_revision,
                   COALESCE(effect.room_sequence, effect.projection_sequence)
            FROM \(shadowMemberEffects) AS effect
            WHERE effect.action = 'role' AND NOT EXISTS (
                SELECT 1 FROM \(shadowMemberEffects) AS newer
                WHERE newer.room_id = effect.room_id AND newer.user_id = effect.user_id
                  AND newer.membership_revision > effect.membership_revision
            )
            """)
        try copyRoomRows(table: "group_permission_revisions", shadow: shadowPermissionRevisions)

        let shadowEvents = snapshotShadowTable(for: "group_events")
        let shadowCursors = snapshotShadowTable(for: "group_event_cursors")
        if try Bool.fetchOne(db, sql: """
            WITH authorized AS (\(authorizedRoomsSQL))
            SELECT EXISTS (
                SELECT 1 FROM group_events AS event JOIN authorized AS room ON room.room_id = event.room_id
                WHERE typeof(event.room_sequence) <> 'integer' OR event.room_sequence <= 0
                UNION ALL
                SELECT 1 FROM group_event_cursors AS cursor JOIN authorized AS room ON room.room_id = cursor.room_id
                WHERE typeof(cursor.applied_room_sequence) <> 'integer' OR cursor.applied_room_sequence < 0
                   OR typeof(cursor.log_trimmed_through_room_sequence) <> 'integer' OR cursor.log_trimmed_through_room_sequence < 0
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try db.execute(sql: """
            WITH room_log_rooms AS (
                SELECT room_id
                FROM \(shadowRooms)
                WHERE is_group_event_authorized = 1
                UNION
                SELECT direct.room_id
                FROM (
                    SELECT room_id FROM \(shadowDirectProfiles)
                    UNION
                    SELECT room_id FROM \(shadowDirectIdentities)
                ) AS direct
                LEFT JOIN room_event_authorizations AS authorization
                  ON authorization.room_id = direct.room_id
                WHERE COALESCE(authorization.is_authorized, 1) = 1
            )
            INSERT INTO \(shadowEvents)
            SELECT event.*
            FROM group_events AS event
            JOIN room_log_rooms AS room ON room.room_id = event.room_id
            """)
        try db.execute(sql: """
            WITH room_log_rooms AS (
                SELECT room_id
                FROM \(shadowRooms)
                WHERE is_group_event_authorized = 1
                UNION
                SELECT direct.room_id
                FROM (
                    SELECT room_id FROM \(shadowDirectProfiles)
                    UNION
                    SELECT room_id FROM \(shadowDirectIdentities)
                ) AS direct
                LEFT JOIN room_event_authorizations AS authorization
                  ON authorization.room_id = direct.room_id
                WHERE COALESCE(authorization.is_authorized, 1) = 1
            )
            INSERT INTO \(shadowCursors)
            SELECT cursor.*
            FROM group_event_cursors AS cursor
            JOIN room_log_rooms AS room ON room.room_id = cursor.room_id
            """)
    }

    static func snapshotShadowTable(for table: String) -> String {
        "snapshot_shadow_" + table
    }

    private static func snapshotRetiredTable(for table: String) -> String {
        "snapshot_retired_" + table
    }

    private static func createSnapshotShadowTable(for table: String, db: Database) throws {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
            arguments: [table]
        ), let createSQL: String = row["sql"] else {
            throw ClientSyncError.snapshotProjectionConflict
        }
        let plainPrefix = "CREATE TABLE \(table)"
        let quotedPrefix = "CREATE TABLE \"\(table)\""
        let prefix: String
        if createSQL.hasPrefix(plainPrefix) {
            prefix = plainPrefix
        } else if createSQL.hasPrefix(quotedPrefix) {
            prefix = quotedPrefix
        } else {
            throw ClientSyncError.snapshotProjectionConflict
        }
        let shadowSQL = "CREATE TABLE \(snapshotShadowTable(for: table))" + createSQL.dropFirst(prefix.count)
        try db.execute(sql: shadowSQL)
    }

    private static func validateSnapshotMembershipFences(table: String, db: Database) throws {
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM \(table)
                WHERE typeof(membership_revision) <> 'integer' OR membership_revision <= 0)
            """) == true { throw ClientProjectionError.invalidMessagePayload }
    }

    private static func createSnapshotShadowTables(db: Database) throws {
        try validateSnapshotMembershipFences(table: "room_membership_states", db: db)
        for table in snapshotOrdinaryBankTables {
            try createSnapshotShadowTable(for: table, db: db)
        }
        try db.execute(sql: "INSERT INTO \(snapshotShadowTable(for: "room_membership_states")) SELECT * FROM room_membership_states")
        try db.execute(sql: """
            CREATE VIRTUAL TABLE \(snapshotShadowTable(for: "contact_profile_search")) USING fts5(
                display_unigrams,
                display_bigrams,
                handle_unigrams,
                handle_bigrams,
                tokenize = 'ascii',
                detail = full,
                columnsize = 0
            )
            """)
    }

    static func dropSnapshotShadowTables(db: Database) throws {
        for table in snapshotVirtualBankTables.reversed() {
            try db.execute(sql: "DROP TABLE IF EXISTS \(snapshotShadowTable(for: table))")
        }
        for table in snapshotOrdinaryBankTables.reversed() {
            try db.execute(sql: "DROP TABLE IF EXISTS \(snapshotShadowTable(for: table))")
        }
    }

    private static func dropRetiredSnapshotTables(db: Database) throws {
        for table in snapshotVirtualBankTables.reversed() {
            try db.execute(sql: "DROP TABLE IF EXISTS \(snapshotRetiredTable(for: table))")
        }
        for table in snapshotOrdinaryBankTables.reversed() {
            try db.execute(sql: "DROP TABLE IF EXISTS \(snapshotRetiredTable(for: table))")
        }
    }

    private static func snapshotShadowTablesExist(db: Database) throws -> Bool {
        for table in snapshotOrdinaryBankTables + snapshotVirtualBankTables {
            guard try Row.fetchOne(
                db,
                sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
                arguments: [snapshotShadowTable(for: table)]
            ) != nil else { return false }
        }
        return true
    }

    private static func prepareMessageSearchControlShadow(db: Database) throws {
        let state = snapshotShadowTable(for: "message_search_state")
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT index_version, generation FROM message_search_state WHERE singleton = 1"
        ) else { throw ClientSyncError.snapshotProjectionConflict }
        let generation = try storageInteger(row, column: "generation")
        let indexVersion = try storageInteger(row, column: "index_version")
        guard generation > 0, indexVersion > 0 else { throw ClientProjectionError.invalidMessagePayload }
        guard generation < Int64.max else { throw ClientSyncError.storageRangeExceeded }
        try db.execute(
            sql: "INSERT INTO \(state) (singleton, index_version, state, generation) VALUES (1, ?, 'building', ?)",
            arguments: [indexVersion, generation + 1]
        )
    }

    private static func createSnapshotShadowIndexes(db: Database) throws {
        guard let snapshotID: String = try Row.fetchOne(
            db,
            sql: "SELECT snapshot_id FROM snapshot_import LIMIT 1"
        )?["snapshot_id"] else { throw ClientSyncError.snapshotMismatch }
        let suffix = snapshotID.replacingOccurrences(of: "-", with: "")
        for table in snapshotOrdinaryBankTables {
            let shadow = snapshotShadowTable(for: table)
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT name, sql FROM sqlite_master
                WHERE type = 'index' AND tbl_name = ? AND sql IS NOT NULL
                ORDER BY name
                """,
                arguments: [table]
            )
            for (offset, row) in rows.enumerated() {
                let name: String = row["name"]
                let createSQL: String = row["sql"]
                let tableComponent = table
                let shadowName = "snapshot_\(suffix)_\(tableComponent)_\(offset)_idx"
                let indexToken = "INDEX \(name)"
                let plainTableToken = " ON \(table)"
                let quotedTableToken = " ON \"\(table)\""
                guard let indexRange = createSQL.range(of: indexToken, options: .caseInsensitive),
                      let tableRange = createSQL.range(of: plainTableToken, options: .caseInsensitive)
                        ?? createSQL.range(of: quotedTableToken, options: .caseInsensitive)
                else { throw ClientSyncError.snapshotProjectionConflict }
                var rewritten = createSQL.replacingCharacters(in: tableRange, with: " ON \(shadow)")
                guard let rewrittenIndexRange = rewritten.range(of: indexToken, options: .caseInsensitive) else {
                    throw ClientSyncError.snapshotProjectionConflict
                }
                rewritten.replaceSubrange(rewrittenIndexRange, with: "INDEX \(shadowName)")
                // Confirm the original range was meaningful before executing
                // dynamically reconstructed schema SQL.
                _ = indexRange
                try db.execute(sql: rewritten)
            }
        }
    }

    private static func suspendApplicationTriggers(db: Database) throws -> [(name: String, sql: String)] {
        let triggers: [(name: String, sql: String)] = try Row.fetchAll(
            db,
            sql: "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND sql IS NOT NULL ORDER BY name"
        ).map { ($0["name"] as String, $0["sql"] as String) }
        for trigger in triggers {
            try db.execute(sql: "DROP TRIGGER \(trigger.name)")
        }
        return triggers
    }

    private static func restoreApplicationTriggers(
        _ triggers: [(name: String, sql: String)],
        db: Database
    ) throws {
        for trigger in triggers { try db.execute(sql: trigger.sql) }
    }

    private static func applySnapshotItem(_ item: SnapshotProjectionItem, db: Database) throws {
        try requirePersonalProjection(item.key.projectionKind)
        let derivedKey: SnapshotProjectionKey
        let recordKind: String
        do {
            let wire = try ClientWirePayloadDecoder.decodePersonalPayload(item.payload)
            derivedKey = try wire.snapshotProjectionKey(sourceEventID: item.sourceEventID)
            guard let kind = wire.projectionKind else {
                throw ClientSyncError.snapshotProjectionConflict
            }
            recordKind = kind
        } catch {
            throw ClientSyncError.snapshotProjectionConflict
        }
        guard derivedKey == item.key else { throw ClientSyncError.snapshotProjectionConflict }
        let record = try ClientSyncRecord(
            sequence: item.sequence,
            sourceEventID: item.sourceEventID,
            projectionKind: recordKind,
            payload: item.payload
        )
        switch item.key.projectionKind {
        case "relationship": try applyRelationship(record, target: .snapshotShadow, db: db)
        case "user_block": try applyUserBlock(record, target: .snapshotShadow, db: db)
        case "stranger_message_permission": try applyStrangerMessagePermission(record, target: .snapshotShadow, db: db)
        case "user_add_permission": try applyUserAddPermission(record, target: .snapshotShadow, db: db)
        case "live_activity_preferences": try applyLiveActivityPreference(record,target:.snapshotShadow,db:db)
        case "direct_read_receipt": try applyDirectReadReceipt(record, target: .snapshotShadow, db: db)
        case "own_read_watermark": try applyOwnReadWatermark(record, target: .snapshotShadow, db: db)
        case "read_receipt_preferences": try applyReadReceiptPreference(record, target: .snapshotShadow, db: db)
        case "conversation_state": try persist(ClientConversationState(record: record), target: .snapshotShadow, db: db)
        case "favorite_snapshot": try applyFavoriteSnapshot(record, target: .snapshotShadow, db: db)
        case "contact_alias": try applyContactAliasInvalidation(record, target: .snapshotShadow, db: db)
        case "room_head": try applyAccountRoomHead(record, target: .snapshotShadow, db: db)
        case "room": try applyMembershipAwareRoomProjection(record, target: .snapshotShadow, isRoomEvent: false, db: db)
        case "direct_room_profile": try persist(ClientDirectRoomProfileProjection(record: record), target: .snapshotShadow, db: db)
        case "timeline_activity": try persist(ClientTimelineActivityProjection(record: record), target: .snapshotShadow, db: db)
        case "direct_sending_capability": try persist(ClientDirectSendingCapability(record: record), target: .snapshotShadow, db: db)
        case "profile_invalidation": try persist(ClientProfileInvalidation(record: record), target: .snapshotShadow, db: db)
        default: throw ClientSyncError.snapshotProjectionConflict
        }
    }

    private static func validatePersistable(_ manifest: ClientSnapshotManifest) throws {
        _ = try storageInteger(manifest.reset.generation)
        _ = try storageInteger(manifest.reset.baseSequence)
    }

    private static func matchesSnapshotImport(_ manifest: ClientSnapshotManifest, db: Database) throws -> Bool {
        try validatePersistable(manifest)
        guard let row = try Row.fetchOne(db, sql: "SELECT snapshot_id, generation, base_sequence, root_digest, next_sync_token, receipt, capability_profile, page_count, total_items, total_bytes FROM snapshot_import LIMIT 1") else {
            return false
        }
        let snapshotID: String = row["snapshot_id"]
        let generation = try storageInteger(row, column: "generation")
        let baseSequence = try storageInteger(row, column: "base_sequence")
        let digest: String = row["root_digest"]
        let token: String = row["next_sync_token"]
        let receipt: String = row["receipt"]
        let profile: String = row["capability_profile"]
        let pageCount = try storageInteger(row, column: "page_count")
        let totalItems = try storageInteger(row, column: "total_items")
        let totalBytes = try storageInteger(row, column: "total_bytes")
        let expectedGeneration = try storageInteger(manifest.reset.generation)
        let expectedBaseSequence = try storageInteger(manifest.reset.baseSequence)
        let expectedTotalItems = try storageInteger(manifest.totalItems)
        let expectedTotalBytes = try storageInteger(manifest.totalBytes)
        return snapshotID == manifest.reset.snapshotID.rawValue &&
            generation == expectedGeneration &&
            baseSequence == expectedBaseSequence &&
            digest == manifest.rootDigest &&
            token == manifest.nextSyncToken.rawValue &&
            receipt == manifest.receipt.rawValue &&
            profile == manifest.capabilityProfile &&
            pageCount == Int64(manifest.pageCount) &&
            totalItems == expectedTotalItems &&
            totalBytes == expectedTotalBytes
    }
}
