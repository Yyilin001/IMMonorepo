import Foundation
import GRDB

extension GRDBLocalSyncStore {
    /// 订阅本地投影变更。
    ///
    /// 订阅会立即给出一次全量失效，因此打开页面时不需要依赖观察到订阅之前已经提交的事务。
    ///
    /// - Returns: 变更订阅句柄。
    public nonisolated func installNetworkDiagnostics(_ diagnostics: NetworkDiagnostics) { projectionChangeHub.installDiagnostics(diagnostics) }

    public func projectionChanges() -> ProjectionChangeSubscription { projectionChangeHub.subscribe() }
}

/// 投影事务观察者。
///
/// 该对象只在 GRDB 写入队列上创建并持有：跨队列传递的只有 `Sendable` 的变更中枢与不可变变更摘要，
/// 观察者实例与可变待定值都不跨界。GRDB 会缓存保存点期间的变更并在提交或回滚时回调，
/// 因此推测性写入不会传给订阅者。
final class ProjectionTransactionObserver: TransactionObserver {
    private let hub: ProjectionChangeHub
    private var pending = ProjectionChange.none
    private var roomRows: [String: Set<Int64>] = [:]
    private var hasUnscopedRoomChange = false
    // 只记录有限数量的 rowid，提交后按表批量读取。删除或范围不明时保守地重新鉴权。
    private static let presentationColumns = [
        "profile_views": "user_id", "profile_invalidations": "user_id",
        "relationship_projections": "target_user_id",
        "direct_room_profile_projections": "target_user_id", "direct_room_identities": "target_user_id",
        "group_avatar_invalidations": "room_id", "group_member_roles": "room_id"
    ]
    private var presentationRows: [String: Set<Int64>]? = [:]

    private func presentationChanges(_ db: Database) -> PresentationChanges {
        guard let presentationRows else { return .all }
        var users = Set<String>(), rooms = Set<String>()
        for (table, rows) in presentationRows {
            guard let column = Self.presentationColumns[table] else { return .all }
            let marks = Array(repeating: "?", count: rows.count).joined(separator: ",")
            guard let ids = try? String.fetchAll(db,
                sql: "SELECT \(column) FROM \(table) WHERE rowid IN (\(marks))",
                arguments: StatementArguments(rows.sorted())), ids.count == rows.count else { return .all }
            if column == "room_id" { rooms.formUnion(ids) } else { users.formUnion(ids) }
        }
        return .subjects(users: users, rooms: rooms)
    }

    private var willCommit: ContinuousClock.Instant?
    /// 以变更中枢构造观察者。
    ///
    /// - Parameter hub: 接收已提交变更的中枢。
    init(hub: ProjectionChangeHub) { self.hub = hub }

    /// 判断是否需要观察该类型的事件。
    ///
    /// - Parameter kind: 数据库事件类型。
    /// - Returns: 该表的插入事件会映射到至少一个可见作用域时为 `true`。
    func observes(eventsOfKind kind: DatabaseEventKind) -> Bool {
        !Self.change(table: kind.tableName, kind: .insert).scopes.isEmpty
    }
    /// 累积本次事务内的变更。
    ///
    /// - Parameter event: 数据库变更事件。
    func databaseDidChange(with event: DatabaseEvent) {
        let change = Self.change(table: event.tableName, kind: event.kind)
        pending = pending.merging(change)
        if change.scopes.contains(.presentations), presentationRows != nil {
            if event.kind == .delete || Self.presentationColumns[event.tableName] == nil {
                presentationRows = nil
            } else {
                presentationRows?[event.tableName, default: []].insert(event.rowID)
                if (presentationRows?.values.reduce(0) { $0 + $1.count } ?? 0) > 256 { presentationRows = nil }
            }
        }
        if change.scopes.contains(.conversationTimeline), Self.roomScopedTables.contains(event.tableName) {
            if event.kind == .delete { hasUnscopedRoomChange = true }
            else {
                if !hasUnscopedRoomChange {
                    roomRows[event.tableName, default: []].insert(event.rowID)
                    if roomRows.values.reduce(0, { $0 + $1.count }) > 256 { hasUnscopedRoomChange = true; roomRows.removeAll() }
                }
            }
        } else if change.scopes.contains(.conversationDetails) || change.scopes.contains(.conversationMetadata) {
            hasUnscopedRoomChange = true
        }
    }
    func databaseWillCommit() throws {
        willCommit = .now
    }
    /// 事务提交后发布累积的变更。
    ///
    /// - Parameter db: 已提交的数据库。
    func databaseDidCommit(_ db: Database) {
        let didCommit = ContinuousClock.now
        var committed = pending
        if !roomRows.isEmpty, !hasUnscopedRoomChange {
            var rooms = Set<String>()
            for (table, rowIDs) in roomRows {
                let placeholders = Array(repeating: "?", count: rowIDs.count).joined(separator: ",")
                guard let roomIDs = try? String.fetchAll(db, sql: "SELECT DISTINCT room_id FROM \(table) WHERE rowid IN (\(placeholders))", arguments: StatementArguments(rowIDs.sorted())) else {
                    hasUnscopedRoomChange = true; break
                }
                rooms.formUnion(roomIDs)
                if rooms.count > 32 { hasUnscopedRoomChange = true; break }
            }
            if !hasUnscopedRoomChange { committed = .init(scopes: committed.scopes, requiresImmediateRefresh: committed.requiresImmediateRefresh, roomIDs: rooms) }
        }
        pending = .none
        roomRows.removeAll(keepingCapacity: true)
        let unscoped = hasUnscopedRoomChange
        hasUnscopedRoomChange = false
        let sink = hub.diagnosticSink()
        if !committed.scopes.isEmpty, let willCommit, let sink {
            let duration = willCommit.duration(to: didCommit).components
            sink.record(.init(phase: .willCommitToDidCommit,
                elapsed: Double(duration.seconds) + Double(duration.attoseconds) / 1e18, scopes: committed.scopes))
        }
        willCommit = nil
        let stamp: ConversationCommitMeasurement?
        if committed.scopes.contains(.conversations), let sink {
            stamp = .init(committedAt: didCommit, diagnostics: sink)
        } else { stamp = nil }
        let presentations = committed.scopes.contains(.presentations) ? presentationChanges(db) : .none
        presentationRows = [:]
        hub.publish(.init(scopes: committed.scopes, requiresImmediateRefresh: committed.requiresImmediateRefresh, conversationCommit: stamp,
            roomIDs: unscoped ? nil : committed.roomIDs, presentations: presentations))
    }
    /// 事务回滚后丢弃累积的变更。
    ///
    /// - Parameter db: 已回滚的数据库。
    func databaseDidRollback(_ db: Database) { pending = .none; presentationRows = [:]; roomRows.removeAll(); hasUnscopedRoomChange = false; willCommit = nil }

    private static let roomScopedTables: Set<String> = [
        "message_projections",
        "direct_read_receipt_projections",
        "room_read_watermarks",
        "read_receipt_intents",
        "read_receipt_operations"
    ]

    /// 把单张表的变更映射到可见作用域。
    ///
    /// 影子库表在激活期间原子切换 `snapshots` 之前不可见，全文索引维护另有就绪观察者，
    /// 因此这些表一律返回无变更。派生汇总行可能因普通新消息被删除重建，
    /// 其来源投影会单独触发立即刷新。未知表默认返回全量变更，避免未来的投影被静默延迟或隐藏。
    ///
    /// - Parameters:
    ///   - table: 表名。
    ///   - kind: 事件类型。
    /// - Returns: 该表变更对应的作用域与刷新要求。
    static func change(table: String, kind: DatabaseEvent.Kind) -> ProjectionChange {
        // Shadow banks are not visible until snapshots is atomically changed
        // during activation. FTS maintenance has its own index-ready observer.
        if table.hasPrefix("snapshot_shadow_") || table.hasPrefix("snapshot_retired_") ||
            table.hasPrefix("contact_profile_search") || table.hasPrefix("sqlite_") { return .none }
        let conversation: ProjectionScopes = [.conversations, .conversationDetails]
        switch table {
        case "favorite_snapshots", "favorite_pending": return .none
        case "profile_intents":
            return .init(scopes: .resources, requiresImmediateRefresh: false)
        case "operation_work", "operation_dependencies", "own_profile_snapshot",
             "personal_preference_intents", "personal_preference_confirmed", "name_operations", "name_confirmed":
            // These are observed by their owning intent/editor streams. Retry
            // metadata cannot revoke every visible profile's authorization.
            return .none
        case "resource_files", "resource_file_consumers", "resource_file_pins", "resource_local_assets", "resource_entries", "resource_cached_versions",
             "resource_variants", "resource_retention_intents",
             "resource_storage_policy", "resource_download_network_preferences", "resource_projection_index_jobs",
             "resource_background_upload_sources",
             "resource_transfer_jobs", "resource_import_jobs", "resource_download_jobs",
             "background_transfer_tasks":
            return .init(scopes: .resources, requiresImmediateRefresh: false)
        case "resource_references", "resource_access_generation", "resource_room_denials":
            return .init(scopes: .resources, requiresImmediateRefresh: true)
        case "local_profile_display", "local_avatar_thumbnails", "local_group_avatar_display",
             "resource_file_operations", "resource_query_checkpoints": return .none
        case "resource_transfer_staging": return .init(scopes: .resources, requiresImmediateRefresh: false)
        // Account heads schedule recovery. Only the resulting room state,
        // messages and permission changes affect visible projections.
        case "account_room_heads", "room_recovery_work", "room_recovery_scan", "send_intent_dependencies", "send_intent_import_dependencies":
            return .none
        case "room_sync_states", "room_latest_visible":
            return .init(scopes: conversation, requiresImmediateRefresh: kind == .delete)
        case "sync_rebuild_requests", "sync_cursor", "sync_events", "group_events", "group_event_cursors",
             "snapshot_import", "reset_rollback",
             "local_installation", "push_intent", "message_search_jobs", "message_search_state", "message_effects", "announcement_effects", "pin_effects", "role_policy_effects":
            return .none
        // Derived summary rows may be deleted/reinserted for an ordinary new
        // message. Their source projection separately raises urgent changes.
        case "conversation_list_entries", "conversation_summaries":
            return .init(scopes: .conversations, requiresImmediateRefresh: false)
        case "message_projections":
            return .init(scopes: [.conversations, .conversationTimeline], requiresImmediateRefresh: kind != .insert)
        case "direct_room_profile_projections", "direct_room_identities":
            return .init(scopes: [.conversations, .conversationDetails, .presentations], requiresImmediateRefresh: kind != .insert)
        case "room_profile_projections":
            return .init(scopes: [.conversations, .conversationDetails], requiresImmediateRefresh: kind != .insert)
        // 资料由共享节点发布，改名和头像变化无需重读消息时间线。
        case "profile_views", "profile_invalidations":
            return .init(scopes: [.contacts, .conversationMetadata, .presentations],
                         requiresImmediateRefresh: table == "profile_invalidations" || kind != .insert)
        case "role_policy_recovery_requests":
            return .init(scopes: .conversationMetadata, requiresImmediateRefresh: false)
        case "direct_read_receipt_projections":
            return .init(scopes: .conversationTimeline, requiresImmediateRefresh: false)
        case "room_read_watermarks", "read_receipt_intents", "read_receipt_operations":
            return .init(scopes: [.conversations, .conversationTimeline], requiresImmediateRefresh: false)
        case "read_receipt_archives":
            return .init(scopes: [.conversations, .conversationTimeline], requiresImmediateRefresh: false)
        case "send_intents", "message_send_operations", "forward_plan_operations":
            return .init(scopes: [.conversations, .conversationTimeline], requiresImmediateRefresh: false)
        case "group_avatar_effects", "group_nickname_effects": return .none
        case "group_nickname_invalidations":
            return .init(scopes: .groupNicknames, requiresImmediateRefresh: true)
        case "contact_alias_invalidations":
            return .init(scopes: .contactAliases, requiresImmediateRefresh: true)
        case "group_avatar_intents":
            // Local retries/claims only change management status. They cannot
            // invalidate every visible avatar's authorization and cause refetches.
            return .init(scopes: [.conversationDetails, .resources], requiresImmediateRefresh: true)
        case "room_event_authorizations", "group_member_roles", "room_control_projections", "group_avatar_invalidations":
            return .init(scopes: [.conversations, .conversationDetails, .presentations], requiresImmediateRefresh: true)
        case "group_pinned_messages", "timeline_activity_projections", "message_mutation_operations":
            return .init(scopes: [.conversations, .conversationTimeline], requiresImmediateRefresh: true)
        case "message_tombstones", "moderation_projections", "message_moderation_operations":
            return .init(scopes: [.conversations, .conversationDetails], requiresImmediateRefresh: true)
        case "conversation_states", "group_announcements",
             "group_permission_revisions", "group_role_policies", "group_role_policy_baselines",
             "direct_sending_capabilities", "member_administration_intents",
             "membership_intents", "group_capability_intents":
            return .init(scopes: [.conversations, .conversationMetadata], requiresImmediateRefresh: true)
        case "relationship_projections", "social_operations":
            return .init(scopes: [.contacts, .conversations, .conversationDetails, .presentations], requiresImmediateRefresh: true)
        case "account_preference_operations", "read_receipt_preference", "stranger_message_preference", "user_add_preference":
            return .init(scopes: [.privacy, .conversationDetails], requiresImmediateRefresh: true)
        case "user_block_projections", "snapshots":
            return .all
        default:
            // A future projection must not silently become delayed or invisible.
            return .all
        }
    }
}
