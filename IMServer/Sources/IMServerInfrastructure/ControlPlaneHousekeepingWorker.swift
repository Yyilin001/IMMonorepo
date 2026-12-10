import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// 单轮控制面维护统计。
public struct ControlPlaneHousekeepingReport: Equatable, Sendable {
    /// 删除的终态簿记行数。
    public let deletedRows: Int
    /// 清理的幂等记录行数。
    public let purgedIdempotencyRows: Int
    /// 清理的过期凭据重放记录行数。
    public let purgedExpiredCredentialReplayRows: Int
    /// 清理的过期刷新历史行数。
    public let purgedExpiredRefreshHistoryRows: Int
    /// 清理的过期连接租约行数。
    public let purgedExpiredConnectionLeaseRows: Int
    /// 已归档迁移到范围分区冷表 `message_send_completions_archive` 的发送回执数。
    public let archivedSendCompletionRows: Int
    /// 已整月 `DROP TABLE` 回收的过期发送回执归档分区数。
    public let droppedSendCompletionArchivePartitions: Int
    /// 已回收的已撤回消息或已解散房间 `message_edit_visibility` 行数。
    public let purgedObsoleteEditVisibilityRows: Int

    /// 保存维护统计；各项计数为负时按零处理。
    ///
    /// - Parameters:
    ///   - deletedRows: 删除行数。
    ///   - purgedIdempotencyRows: 幂等记录行数。
    ///   - purgedExpiredCredentialReplayRows: 凭据重放记录行数。
    ///   - purgedExpiredRefreshHistoryRows: 刷新历史行数。
    ///   - purgedExpiredConnectionLeaseRows: 过期连接租约行数。
    ///   - archivedSendCompletionRows: 已归档到范围分区表的发送回执数。
    ///   - droppedSendCompletionArchivePartitions: 已整月回收的过期发送回执归档分区数。
    ///   - purgedObsoleteEditVisibilityRows: 已回收的失效编辑可见性记录数。
    public init(
        deletedRows: Int,
        purgedIdempotencyRows: Int = 0,
        purgedExpiredCredentialReplayRows: Int = 0,
        purgedExpiredRefreshHistoryRows: Int = 0,
        purgedExpiredConnectionLeaseRows: Int = 0,
        archivedSendCompletionRows: Int = 0,
        droppedSendCompletionArchivePartitions: Int = 0,
        purgedObsoleteEditVisibilityRows: Int = 0
    ) {
        self.deletedRows = max(0, deletedRows)
        self.purgedIdempotencyRows = max(0, purgedIdempotencyRows)
        self.purgedExpiredCredentialReplayRows = max(0, purgedExpiredCredentialReplayRows)
        self.purgedExpiredRefreshHistoryRows = max(0, purgedExpiredRefreshHistoryRows)
        self.purgedExpiredConnectionLeaseRows = max(0, purgedExpiredConnectionLeaseRows)
        self.archivedSendCompletionRows = max(0, archivedSendCompletionRows)
        self.droppedSendCompletionArchivePartitions = max(0, droppedSendCompletionArchivePartitions)
        self.purgedObsoleteEditVisibilityRows = max(0, purgedObsoleteEditVisibilityRows)
    }
    /// 本轮是否删除了终态簿记或归档/回收了过期发送回执分区。
    public var didWork: Bool {
        deletedRows > 0
            || archivedSendCompletionRows > 0
            || droppedSendCompletionArchivePartitions > 0
    }
}

/// 控制面维护的持久化能力。
public protocol ControlPlaneHousekeepingStore: Sendable {
    /// 清理止于终态的簿记数据。
    ///
    /// - Parameters:
    ///   - now: 本次判定的服务端时刻。
    ///   - retention: 终态簿记的保留时长。
    ///   - idempotencyRetention: 幂等记录的最短保留时长。
    ///   - limit: 本轮最多处理的数量。
    /// - Returns: 本轮维护统计。
    /// - Throws: 持久化失败时抛出。
    func purgeTerminal(
        now: Date,
        retention: TimeInterval,
        idempotencyRetention: TimeInterval,
        limit: Int
    ) async throws -> ControlPlaneHousekeepingReport
}

/// 控制面维护工作器。
public struct ControlPlaneHousekeepingWorker: Sendable {
    private let store: any ControlPlaneHousekeepingStore
    private let retention: TimeInterval
    private let idempotencyRetention: TimeInterval
    private let now: @Sendable () -> Date

    /// 组合维护存储与保留策略。
    ///
    /// - Parameters:
    ///   - store: 执行清理的持久化存储。
    ///   - retention: 终态簿记保留秒数，需为正的有限值，默认 7 天。
    ///   - idempotencyRetention: 幂等记录保留秒数，需不短于幂等策略下限。
    ///   - now: 可注入的当前时刻读取函数。
    ///
    /// 保留时长越界或幂等保留期过短时直接失败，避免误删仍可能被重放依赖的记录。
    public init(
        store: any ControlPlaneHousekeepingStore,
        retention: TimeInterval = 7 * 86_400,
        idempotencyRetention: TimeInterval = IdempotencyPolicy.minimumServerRetention,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        precondition(retention.isFinite && retention > 0)
        precondition(
            idempotencyRetention.isFinite &&
                idempotencyRetention >= IdempotencyPolicy.minimumServerRetention
        )
        self.store = store
        self.retention = retention
        self.idempotencyRetention = idempotencyRetention
        self.now = now
    }

    /// 执行一轮有界控制面维护。
    ///
    /// - Parameter limit: 本轮最多处理的数量，需大于零。
    /// - Returns: 本轮维护统计。
    /// - Throws: 上限非正时抛出
    ///   ``ControlPlaneHousekeepingError/invalidLimit``；其余错误来自存储实现。
    public func runOnce(limit: Int) async throws -> ControlPlaneHousekeepingReport {
        guard limit > 0 else { throw ControlPlaneHousekeepingError.invalidLimit }
        return try await store.purgeTerminal(
            now: now(),
            retention: retention,
            idempotencyRetention: idempotencyRetention,
            limit: limit
        )
    }
}

/// 控制面维护错误。
public enum ControlPlaneHousekeepingError: Error, Equatable, Sendable {
    /// 单轮上限为非正值。
    case invalidLimit
    /// 持久化状态损坏。
    case corruptPersistenceState
}

/// 控制面维护的 PostgreSQL 实现。
///
/// 它保留权威房间事件与消息，只删除有界的终态工作器簿记。
/// 终态工作行按外键依赖顺序删除，不绕过仍在进行的投递。
/// 房间自有的操作台账与审核任务不在此处删除，而是由持有激活租约的房间
/// 维护回合（``PostgresRoomBookkeepingStore``）清理，每类删除只有一个物理归属。
public struct PostgresControlPlaneHousekeepingStore: ControlPlaneHousekeepingStore {
    private let database: any Database

    // 供启动就绪检查与事务执行共用（12 类常规删除 + 发送回执分区归档 + 受控操作回执清理 + 失效编辑可见性清理）。
    private static let categoryCount = 15
    static var housekeepingRotationPeriod: Int64 {
        Int64(categoryCount * idempotencyTables.count * fencedReceiptTargets.count)
    }

    /// 组合数据库。
    ///
    /// - Parameters:
    ///   - database: 存放终态簿记与控制面状态的数据库。
    public init(database: any Database) {
        self.database = database
    }

    /// 清理止于终态的簿记数据。
    ///
    /// - Parameters:
    ///   - now: 本次判定的服务端时刻。
    ///   - retention: 终态簿记保留时长。
    ///   - idempotencyRetention: 幂等记录最短保留时长。
    ///   - limit: 本轮最多处理的数量。
    /// - Returns: 本轮维护统计。
    /// - Throws: 持久化失败时抛出。
    public func purgeTerminal(
        now: Date,
        retention: TimeInterval,
        idempotencyRetention: TimeInterval,
        limit: Int
    ) async throws -> ControlPlaneHousekeepingReport {
        guard limit > 0, retention.isFinite, retention > 0,
              idempotencyRetention.isFinite,
              idempotencyRetention >= IdempotencyPolicy.minimumServerRetention
        else {
            throw ControlPlaneHousekeepingError.invalidLimit
        }
        guard let cutoff = postgresPastTimestamp(now: now, interval: retention),
              let notificationCutoff = postgresPastTimestamp(now: now, interval: max(retention, 7 * 86_400)),
              let idempotencyCutoff = postgresPastTimestamp(now: now, interval: idempotencyRetention) else {
            throw ControlPlaneHousekeepingError.corruptPersistenceState
        }
        return try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw ControlPlaneHousekeepingError.corruptPersistenceState
            }
            // 持久化事务槽位避免时钟与执行节奏产生周期重合，
            // 并串行化并发维护者。清理失败时会回滚该槽位。
            guard let slot = try await sql.raw("""
                SELECT rotation AS value FROM im.control_housekeeping_cursor
                WHERE singleton = TRUE FOR UPDATE
                """).first(decoding: ControlHousekeepingRotationRow.self),
                slot.value >= 0, slot.value < Self.housekeepingRotationPeriod else {
                throw ControlPlaneHousekeepingError.corruptPersistenceState
            }
            let rotation = UInt(slot.value)
            let next = slot.value == Self.housekeepingRotationPeriod - 1 ? 0 : slot.value + 1
            try await sql.raw("""
                UPDATE im.control_housekeeping_cursor SET rotation = \(bind: next)
                WHERE singleton = TRUE
                """).run()
            // `limit` 是整个事务的行数预算，而非每张表各用一次的乘数。
            // 将其公平分配给各清理类别，使单轮锁与 WAL 开销可预测；
            // 预算足以覆盖全部类别时，冷表也不会被持续繁忙的工作表饿死。
            var budget = ControlHousekeepingDeletionBudget(
                total: limit,
                categoryCount: Self.categoryCount,
                rotation: rotation
            )
            var count = 0
            count += try await deleteSimple(
                sql: sql, table: "media_scan_outbox", identity: "media_id",
                where: "state = 'completed' AND completed_at <= ", order: "completed_at, media_id",
                cutoff: cutoff, limit: budget.take()
            )
            count += try await deleteSimple(
                sql: sql, table: "media_purge_outbox", identity: "media_id",
                where: "state = 'completed' AND completed_at <= ", order: "completed_at, media_id",
                cutoff: cutoff, limit: budget.take()
            )
            // Publication logs expire independently of durable security delivery.
            // Readers detect retention gaps and refresh their bounded visible set.
            count += try await deleteSimple(
                sql: sql, table: "author_presentation_control_changes", identity: "publication_sequence",
                where: "created_at <= ", order: "created_at, publication_sequence",
                cutoff: notificationCutoff, limit: budget.take()
            )
            count += try await deleteSimple(
                sql: sql, table: "profile_security_invalidation_outbox", identity: "source_event_id",
                where: "state = 'completed' AND completed_at <= ", order: "completed_at, source_event_id",
                cutoff: cutoff, limit: budget.take()
            )
            count += try await deleteSimple(
                sql: sql, table: "public_profile_update_outbox", identity: "publication_sequence",
                where: "created_at <= ", order: "created_at, publication_sequence",
                cutoff: notificationCutoff, limit: budget.take()
            )
            let readReceiptPropagationLimit = budget.take()
            count += try await sql.raw("""
                WITH candidates AS (
                    SELECT actor_user_id, operation_id
                    FROM im.read_receipt_preference_propagation_outbox
                    WHERE state = 'completed' AND completed_at <= \(bind: cutoff)
                    ORDER BY completed_at, actor_user_id, operation_id
                    LIMIT \(bind: readReceiptPropagationLimit)
                    FOR UPDATE SKIP LOCKED
                )
                DELETE FROM im.read_receipt_preference_propagation_outbox AS outbox
                USING candidates
                WHERE outbox.actor_user_id = candidates.actor_user_id
                  AND outbox.operation_id = candidates.operation_id
                RETURNING 1 AS value
                """).all(decoding: ControlHousekeepingDeletedRow.self).count
            count += try await deleteSimple(
                sql: sql, table: "account_notification_deliveries", identity: "ctid",
                where: "delivered_at <= ", order: "delivered_at, user_id, source_event_id, device_id",
                cutoff: cutoff, limit: budget.take()
            )

            // 认证重放记录包含加密的持有者凭据材料；
            // 删除边界由记录自身的重放过期时间决定，
            // 与更长的命令幂等窗口无关。
            let credentialReplays = try await deleteSimple(
                sql: sql, table: "device_credential_operations", identity: "ctid",
                where: "replay_expires_at <= ", order: "replay_expires_at, ctid",
                cutoff: now, limit: budget.take()
            )
            let refreshHistory = try await deleteSimple(
                sql: sql, table: "device_refresh_token_history", identity: "ctid",
                where: "expires_at <= ", order: "expires_at, device_id, family_generation",
                cutoff: now, limit: budget.take()
            )
            let connectionLeases = try await deleteSimple(
                sql: sql, table: "user_live_presence_leases", identity: "connection_id",
                where: "expires_at <= ", order: "expires_at, connection_id",
                cutoff: now, limit: budget.take()
            )
            let remoteBaselines = try await deleteSimple(
                sql: sql, table: "remote_device_revocation_baselines", identity: "baseline_id",
                where: "expires_at <= ", order: "expires_at, baseline_id",
                cutoff: now, limit: budget.take()
            )
            let idempotencyRows = try await purgeIdempotencyResults(
                sql: sql,
                cutoff: idempotencyCutoff,
                // 使用子类别预算时，每个外层周期只推进一次内部表轮转，
                // 避免取模产生周期重合。
                rotation: limit < Self.categoryCount ? rotation / UInt(Self.categoryCount) : rotation,
                limit: budget.take()
            )
            let archivedCompletions = try await archiveExpiredSendCompletions(
                sql: sql,
                now: now,
                retention: MessageSendSubmissionWindow.defaultHotArchivalRetentionSeconds,
                limit: budget.take()
            )
            let droppedPartitions = try await dropExpiredSendCompletionArchivePartitions(
                sql: sql,
                cutoff: idempotencyCutoff
            )
            let fencedOperationReceipts = try await purgeFencedOperationReceipts(
                sql: sql,
                cutoff: idempotencyCutoff,
                rotation: limit < Self.categoryCount ? rotation / UInt(Self.categoryCount) : rotation,
                limit: budget.take()
            )
            let obsoleteEditVisibilities = try await purgeObsoleteEditVisibility(
                sql: sql,
                cutoff: cutoff,
                limit: budget.take()
            )
            let totalIdempotencyRows = idempotencyRows + fencedOperationReceipts
            count += credentialReplays + refreshHistory + connectionLeases + remoteBaselines
                + totalIdempotencyRows + archivedCompletions + obsoleteEditVisibilities
            return .init(
                deletedRows: count,
                purgedIdempotencyRows: totalIdempotencyRows,
                purgedExpiredCredentialReplayRows: credentialReplays,
                purgedExpiredRefreshHistoryRows: refreshHistory,
                purgedExpiredConnectionLeaseRows: connectionLeases,
                archivedSendCompletionRows: archivedCompletions,
                droppedSendCompletionArchivePartitions: droppedPartitions,
                purgedObsoleteEditVisibilityRows: obsoleteEditVisibilities
            )
        }
    }

    /// 普通用户命令台账属于重放结果，而不是权威领域历史。
    ///
    /// 当配置的批量小于表数量时，选取一个轮转子集并把批量分摊到该子集上，
    /// 因此单次维护推进不会把 `limit` 按表数量成倍放大。
    private func purgeIdempotencyResults(
        sql: any SQLDatabase,
        cutoff: Date,
        rotation: UInt,
        limit: Int
    ) async throws -> Int {
        let tables = Self.idempotencyTables.filter { !$0.roomOwned }
        let selectedCount = min(limit, tables.count)
        guard selectedCount > 0 else { return 0 }
        let start = Int(rotation % UInt(tables.count))
        let perTableLimit = max(1, limit / selectedCount)
        var deleted = 0
        for offset in 0 ..< selectedCount {
            let descriptor = tables[(start + offset) % tables.count]
            deleted += try await sql.raw("""
                WITH candidates AS (
                    SELECT target.ctid
                    FROM im.\(unsafeRaw: descriptor.table) AS target
                    WHERE target.\(unsafeRaw: descriptor.timestamp) <= \(bind: cutoff)
                      \(unsafeRaw: descriptor.additionalPredicate)
                    ORDER BY target.\(unsafeRaw: descriptor.timestamp), target.ctid
                    LIMIT \(bind: perTableLimit)
                    FOR UPDATE OF target SKIP LOCKED
                )
                DELETE FROM im.\(unsafeRaw: descriptor.table) AS target
                USING candidates
                WHERE target.ctid = candidates.ctid
                RETURNING 1 AS value
                """).all(decoding: ControlHousekeepingDeletedRow.self).count
        }
        return deleted
    }

    private func deleteSimple(
        sql: any SQLDatabase,
        table: String,
        identity: String,
        where predicate: String,
        order: String,
        cutoff: Date,
        limit: Int
    ) async throws -> Int {
        try await sql.raw("""
            WITH candidates AS (
                SELECT \(unsafeRaw: identity)
                FROM im.\(unsafeRaw: table) AS target
                WHERE \(unsafeRaw: predicate)\(bind: cutoff)
                ORDER BY \(unsafeRaw: order)
                LIMIT \(bind: limit)
                FOR UPDATE OF target SKIP LOCKED
            )
            DELETE FROM im.\(unsafeRaw: table) AS target
            USING candidates
            WHERE target.\(unsafeRaw: identity) = candidates.\(unsafeRaw: identity)
            RETURNING 1 AS value
            """).all(decoding: ControlHousekeepingDeletedRow.self).count
    }

    struct IdempotencyTable: Sendable {
        let table: String
        let timestamp: String
        let additionalPredicate: String
        let roomOwned: Bool

        init(table: String, timestamp: String, additionalPredicate: String, roomOwned: Bool = false) {
            self.table = table
            self.timestamp = timestamp
            self.additionalPredicate = additionalPredicate
            self.roomOwned = roomOwned
        }
    }

    /// 将已越过服务端提交/恢复时间窗且已完成 CDC 房间投递的 `message_send_completions`
    /// 批量迁移至按 `submission_deadline` 月度范围分区的 `message_send_completions_archive`。
    ///
    /// 热表仅保留活跃时间窗，冷分区可按月 `DETACH PARTITION` / `DROP TABLE` 零重写归档。
    public func archiveExpiredSendCompletions(
        sql: any SQLDatabase,
        now: Date,
        retention: TimeInterval = MessageSendSubmissionWindow.defaultHotArchivalRetentionSeconds,
        limit: Int
    ) async throws -> Int {
        guard limit > 0 else { return 0 }
        let effectiveRetention = max(
            retention,
            MessageSendSubmissionWindow.minimumHotArchivalRetentionSeconds
        )
        guard let archivalCutoff = postgresPastTimestamp(now: now, interval: effectiveRetention) else {
            throw ControlPlaneHousekeepingError.corruptPersistenceState
        }
        let months = try await sql.raw("""
            SELECT DISTINCT (date_trunc('month', c.submission_deadline AT TIME ZONE 'UTC') AT TIME ZONE 'UTC') AS month_anchor
            FROM (
                SELECT target.submission_deadline
                FROM im.message_send_completions AS target
                WHERE target.submission_deadline <= \(bind: archivalCutoff)
                  AND (
                      target.rejection_code IS NOT NULL
                      OR EXISTS (
                          SELECT 1 FROM im.room_dispatch_progress AS progress
                          WHERE progress.room_id = target.room_id
                            AND progress.delivered_through >= target.room_sequence
                      )
                  )
                  AND NOT EXISTS (
                      SELECT 1 FROM im.message_forward_inbox AS forward_inbox
                      WHERE forward_inbox.target_room_id = target.room_id
                        AND forward_inbox.actor_user_id = target.sender_user_id
                        AND forward_inbox.target_client_message_id = target.client_message_id
                        AND forward_inbox.state = 'accepted'
                  )
                ORDER BY target.submission_deadline, target.room_id
                LIMIT \(bind: limit)
            ) AS c
            """).all(decoding: ArchiveMonthAnchorRow.self)
        guard !months.isEmpty else { return 0 }
        for month in months {
            try await sql.raw("SELECT im.ensure_send_completion_archive_partition(\(bind: month.monthAnchor))").run()
        }

        try await sql.raw("""
            SELECT set_config('app.allow_send_completion_archive', 'on', true),
                   set_config('app.send_completion_archive_now', (\(bind: now)::timestamptz)::text, true)
            """).run()
        let archived = try await sql.raw("""
            WITH candidates AS (
                SELECT target.ctid
                FROM im.message_send_completions AS target
                WHERE target.submission_deadline <= \(bind: archivalCutoff)
                  AND (
                      target.rejection_code IS NOT NULL
                      OR EXISTS (
                          SELECT 1 FROM im.room_dispatch_progress AS progress
                          WHERE progress.room_id = target.room_id
                            AND progress.delivered_through >= target.room_sequence
                      )
                  )
                  AND NOT EXISTS (
                      SELECT 1 FROM im.message_forward_inbox AS forward_inbox
                      WHERE forward_inbox.target_room_id = target.room_id
                        AND forward_inbox.actor_user_id = target.sender_user_id
                        AND forward_inbox.target_client_message_id = target.client_message_id
                        AND forward_inbox.state = 'accepted'
                  )
                ORDER BY target.submission_deadline, target.ctid
                LIMIT \(bind: limit)
                FOR UPDATE OF target SKIP LOCKED
            ), moved AS (
                DELETE FROM im.message_send_completions AS target
                USING candidates
                WHERE target.ctid = candidates.ctid
                RETURNING
                    target.room_id, target.sender_user_id, target.client_message_id,
                    target.fingerprint_version, target.request_fingerprint,
                    target.message_id, target.event_id, target.room_sequence,
                    target.timeline_sequence, target.accepted_membership_revision,
                    target.group_capacity_class, target.direct_recipient_user_id,
                    target.dispatch_mentioned_user_ids, target.dispatch_mentions_everyone,
                    target.created_at, target.submission_deadline, \(bind: now)::timestamptz AS archived_at,
                    target.operation_fingerprint, target.operation_resolved_at_ms, target.rejection_code
            )
            INSERT INTO im.message_send_completions_archive (
                room_id, sender_user_id, client_message_id,
                fingerprint_version, request_fingerprint,
                message_id, event_id, room_sequence,
                timeline_sequence, accepted_membership_revision,
                group_capacity_class, direct_recipient_user_id,
                dispatch_mentioned_user_ids, dispatch_mentions_everyone,
                created_at, submission_deadline, archived_at,
                operation_fingerprint, operation_resolved_at_ms, rejection_code
            )
            SELECT * FROM moved
            ON CONFLICT (submission_deadline, room_id, sender_user_id, client_message_id) DO NOTHING
            RETURNING 1 AS value
            """).all(decoding: ControlHousekeepingDeletedRow.self).count
        try await sql.raw("SELECT set_config('app.allow_send_completion_archive', 'off', true)").run()
        return archived
    }

    private func dropExpiredSendCompletionArchivePartitions(
        sql: any SQLDatabase,
        cutoff: Date
    ) async throws -> Int {
        guard let row = try await sql.raw("""
            SELECT im.drop_expired_send_completion_archive_partitions(\(bind: cutoff)) AS value
            """).first(decoding: ControlHousekeepingDeletedRow.self) else {
            throw ControlPlaneHousekeepingError.corruptPersistenceState
        }
        return max(0, row.value)
    }

    enum FencedReceiptTarget: Sendable {
        case simple(table: String, timestamp: String, additionalPredicate: String = "")
        case terminalGroupCreations
        case terminalForwardExports
        case terminalForwardInboxes
        case terminalPolicyAuthorizations
        case terminalGroupJoinQuotaIntents
    }

    static let fencedReceiptTargets: [FencedReceiptTarget] = [
        .simple(table: "message_mutation_receipts", timestamp: "resolved_at"),
        .simple(table: "profile_operation_receipts", timestamp: "created_at"),
        .simple(table: "room_operation_admissions", timestamp: "created_at"),
        .simple(table: "room_operation_receipts", timestamp: "created_at"),
        .simple(table: "account_operation_receipts", timestamp: "created_at"),
        .simple(table: "group_creation_owner_receipts", timestamp: "created_at"),
        .simple(table: "group_invitation_control_commands", timestamp: "created_at"),
        .simple(table: "remote_device_revocation_receipts", timestamp: "created_at"),
        .simple(table: "resource_group_avatar_operations", timestamp: "created_at"),
        .simple(table: "resource_group_avatar_closures", timestamp: "closed_at"),
        .simple(table: "resource_import_source_closures", timestamp: "closed_at"),
        .simple(table: "forward_preparation_rejections", timestamp: "created_at"),
        .simple(
            table: "forward_work_replay_audit",
            timestamp: "requested_at",
            additionalPredicate: "AND target.outcome IN ('requeued', 'not_paused')"
        ),
        .simple(
            table: "durable_work_replay_audit",
            timestamp: "requested_at",
            additionalPredicate: "AND target.outcome IN ('requeued', 'not_paused')"
        ),
        .simple(table: "account_password_authentication_audit", timestamp: "occurred_at"),
        .simple(table: "special_account_message_audit", timestamp: "created_at"),
        .simple(
            table: "user_state_event_receipts",
            timestamp: "source_created_at",
            additionalPredicate: "AND NOT EXISTS (SELECT 1 FROM im.user_state_event_outbox AS w WHERE w.user_id = target.user_id AND w.source_event_id = target.source_event_id AND w.projection_kind = target.projection_kind)"
        ),
        .simple(
            table: "group_invite_creation_recovery",
            timestamp: "completed_at",
            additionalPredicate: "AND target.state = 'completed'"
        ),
        .simple(
            table: "group_join_submission_receipts",
            timestamp: "recorded_at"
        ),
        .simple(
            table: "resource_import_holds",
            timestamp: "released_at",
            additionalPredicate: "AND target.released_at IS NOT NULL"
        ),
        .simple(
            table: "resource_imports",
            timestamp: "updated_at",
            additionalPredicate: "AND target.state IN ('ready', 'cancelled', 'failed') AND target.source_released_at IS NOT NULL"
        ),
        .simple(
            table: "device_registration_cancellations",
            timestamp: "created_at",
            additionalPredicate: "AND (target.cancelled_at IS NOT NULL OR (target.session_expires_at IS NOT NULL AND target.session_expires_at <= target.created_at + interval '35 days'))"
        ),
        .simple(
            table: "forward_plan_operations",
            timestamp: "created_at",
            additionalPredicate: "AND target.resolved_json IS NOT NULL"
        ),
        .simple(
            table: "direct_room_operation_handoffs",
            timestamp: "updated_at",
            additionalPredicate: "AND target.phase = 'resolved'"
        ),
        .simple(
            table: "message_forward_operations",
            timestamp: "created_at",
            additionalPredicate: "AND target.result_message_id IS NOT NULL"
        ),
        .terminalGroupCreations,
        .terminalForwardExports,
        .terminalForwardInboxes,
        .terminalPolicyAuthorizations,
        .terminalGroupJoinQuotaIntents,
    ]

    private func purgeFencedOperationReceipts(
        sql: any SQLDatabase,
        cutoff: Date,
        rotation: UInt,
        limit: Int
    ) async throws -> Int {
        guard limit > 0 else { return 0 }
        let sources = Self.fencedReceiptTargets
        let start = Int(rotation % UInt(sources.count))
        try await sql.raw("""
            SELECT set_config('app.allow_operation_receipt_gc', 'on', true),
                   set_config('app.operation_receipt_gc_cutoff', (\(bind: cutoff)::timestamptz)::text, true)
            """).run()
        var deleted = 0
        for offset in 0 ..< sources.count {
            let remaining = limit - deleted
            guard remaining > 0 else { break }
            let source = sources[(start + offset) % sources.count]
            switch source {
            case .simple(let table, let timestamp, let additionalPredicate):
                deleted += try await sql.raw("""
                    WITH candidates AS (
                        SELECT target.ctid
                        FROM im.\(unsafeRaw: table) AS target
                        WHERE target.\(unsafeRaw: timestamp) <= \(bind: cutoff)
                          \(unsafeRaw: additionalPredicate)
                        ORDER BY target.\(unsafeRaw: timestamp), target.ctid
                        LIMIT \(bind: remaining)
                        FOR UPDATE OF target SKIP LOCKED
                    )
                    DELETE FROM im.\(unsafeRaw: table) AS target
                    USING candidates
                    WHERE target.ctid = candidates.ctid
                    RETURNING 1 AS value
                    """).all(decoding: ControlHousekeepingDeletedRow.self).count
            case .terminalGroupCreations:
                deleted += try await purgeTerminalGroupCreations(
                    sql: sql,
                    cutoff: cutoff,
                    limit: remaining
                )
            case .terminalForwardExports:
                deleted += try await purgeTerminalForwardExports(
                    sql: sql,
                    cutoff: cutoff,
                    limit: remaining
                )
            case .terminalForwardInboxes:
                deleted += try await purgeTerminalForwardInboxes(
                    sql: sql,
                    cutoff: cutoff,
                    limit: remaining
                )
            case .terminalPolicyAuthorizations:
                deleted += try await purgeTerminalPolicyAuthorizations(
                    sql: sql,
                    cutoff: cutoff,
                    limit: remaining
                )
            case .terminalGroupJoinQuotaIntents:
                deleted += try await purgeTerminalGroupJoinQuotaIntents(
                    sql: sql,
                    cutoff: cutoff,
                    limit: remaining
                )
            }
        }
        try await sql.raw("SELECT set_config('app.allow_operation_receipt_gc', 'off', true)").run()
        return deleted
    }

    private func purgeTerminalGroupCreations(
        sql: any SQLDatabase,
        cutoff: Date,
        limit: Int
    ) async throws -> Int {
        let candidates = try await sql.raw("""
            SELECT target.actor_user_id, target.operation_id
            FROM im.group_creation_operations AS target
            WHERE target.phase IN ('committed', 'closed', 'rejected')
              AND target.updated_at <= \(bind: cutoff)
            ORDER BY target.updated_at, target.actor_user_id, target.operation_id
            LIMIT \(bind: limit)
            FOR UPDATE OF target SKIP LOCKED
            """).all(decoding: GroupCreationCandidateKeyRow.self)
        guard !candidates.isEmpty else { return 0 }
        var operationsDeleted = 0
        for key in candidates {
            _ = try await sql.raw("""
                DELETE FROM im.group_creation_pages
                WHERE actor_user_id = \(bind: key.actorUserID)
                  AND operation_id = \(bind: key.operationID)
                """).run()
            operationsDeleted += try await sql.raw("""
                DELETE FROM im.group_creation_operations
                WHERE actor_user_id = \(bind: key.actorUserID)
                  AND operation_id = \(bind: key.operationID)
                  AND phase IN ('committed', 'closed', 'rejected')
                  AND updated_at <= \(bind: cutoff)
                RETURNING 1 AS value
                """).all(decoding: ControlHousekeepingDeletedRow.self).count
        }
        return operationsDeleted
    }

    private func purgeTerminalForwardExports(
        sql: any SQLDatabase,
        cutoff: Date,
        limit: Int
    ) async throws -> Int {
        let candidates = try await sql.raw("""
            SELECT target.export_id
            FROM im.message_forward_exports AS target
            WHERE target.delivery_completed_at IS NOT NULL
              AND target.delivery_completed_at <= \(bind: cutoff)
              AND NOT EXISTS (
                  SELECT 1 FROM im.forward_work_replay_audit AS audit
                  WHERE audit.export_id = target.export_id
                    AND audit.outcome = 'processing'
              )
            ORDER BY target.delivery_completed_at, target.export_id
            LIMIT \(bind: limit)
            FOR UPDATE OF target SKIP LOCKED
            """).all(decoding: ForwardExportCandidateKeyRow.self)
        guard !candidates.isEmpty else { return 0 }
        let exportIDs = candidates.map(\.exportID)
        _ = try await sql.raw("""
            DELETE FROM im.message_forward_delivery_jobs
            WHERE export_id = ANY(\(bind: exportIDs))
              AND state = 'completed'
              AND completed_at <= \(bind: cutoff)
            """).run()
        _ = try await sql.raw("""
            DELETE FROM im.message_forward_export_receipts
            WHERE export_id = ANY(\(bind: exportIDs))
              AND recorded_at <= \(bind: cutoff)
            """).run()
        return try await sql.raw("""
            DELETE FROM im.message_forward_exports AS target
            WHERE target.export_id = ANY(\(bind: exportIDs))
              AND target.delivery_completed_at IS NOT NULL
              AND target.delivery_completed_at <= \(bind: cutoff)
              AND NOT EXISTS (
                  SELECT 1 FROM im.message_forward_delivery_jobs AS job
                  WHERE job.export_id = target.export_id
              )
              AND NOT EXISTS (
                  SELECT 1 FROM im.message_forward_export_receipts AS receipt
                  WHERE receipt.export_id = target.export_id
              )
            RETURNING 1 AS value
            """).all(decoding: ControlHousekeepingDeletedRow.self).count
    }

    private func purgeTerminalForwardInboxes(
        sql: any SQLDatabase,
        cutoff: Date,
        limit: Int
    ) async throws -> Int {
        let candidates = try await sql.raw("""
            SELECT target.export_id
            FROM im.message_forward_inbox AS target
            WHERE target.state IN ('completed', 'rejected')
              AND target.completed_at IS NOT NULL
              AND target.completed_at <= \(bind: cutoff)
              AND NOT EXISTS (
                  SELECT 1 FROM im.forward_work_replay_audit AS audit
                  WHERE audit.export_id = target.export_id
                    AND audit.outcome = 'processing'
              )
              AND NOT EXISTS (
                  SELECT 1
                  FROM im.message_forward_media_imports AS mi
                  LEFT JOIN im.media_objects AS mo ON mo.media_id = mi.target_media_id
                  WHERE mi.export_id = target.export_id
                    AND (
                        mi.state NOT IN ('ready', 'failed')
                        OR mi.completed_at IS NULL
                        OR mi.completed_at > \(bind: cutoff)
                        OR (
                            NOT EXISTS (
                                SELECT 1 FROM im.resource_blob_placements AS bp
                                WHERE bp.media_id = mi.target_media_id
                            )
                            AND EXISTS (
                                SELECT 1 FROM im.resource_forward_outputs AS rfo
                                WHERE rfo.export_id = mi.export_id
                                  AND rfo.ordinal = mi.ordinal
                            )
                            AND (
                                mo.state IS DISTINCT FROM 'expired'
                                OR EXISTS (
                                    SELECT 1 FROM im.media_purge_outbox AS mpo
                                    WHERE mpo.media_id = mi.target_media_id
                                      AND mpo.state <> 'completed'
                                )
                            )
                        )
                    )
              )
            ORDER BY target.completed_at, target.export_id
            LIMIT \(bind: limit)
            FOR UPDATE OF target SKIP LOCKED
            """).all(decoding: ForwardExportCandidateKeyRow.self)
        guard !candidates.isEmpty else { return 0 }
        let exportIDs = candidates.map(\.exportID)
        _ = try await sql.raw("""
            DELETE FROM im.resource_forward_outputs
            WHERE export_id = ANY(\(bind: exportIDs))
            """).run()
        _ = try await sql.raw("""
            DELETE FROM im.message_forward_media_imports
            WHERE export_id = ANY(\(bind: exportIDs))
              AND state IN ('ready', 'failed')
              AND completed_at <= \(bind: cutoff)
            """).run()
        _ = try await sql.raw("""
            DELETE FROM im.message_forward_inbox_media AS media
            WHERE media.export_id = ANY(\(bind: exportIDs))
              AND NOT EXISTS (
                  SELECT 1 FROM im.message_forward_media_imports AS mi
                  WHERE mi.export_id = media.export_id
                    AND mi.ordinal = media.ordinal
              )
            """).run()
        return try await sql.raw("""
            DELETE FROM im.message_forward_inbox AS target
            WHERE target.export_id = ANY(\(bind: exportIDs))
              AND target.state IN ('completed', 'rejected')
              AND target.completed_at <= \(bind: cutoff)
              AND NOT EXISTS (
                  SELECT 1 FROM im.message_forward_inbox_media AS media
                  WHERE media.export_id = target.export_id
              )
            RETURNING 1 AS value
            """).all(decoding: ControlHousekeepingDeletedRow.self).count
    }

    private func purgeTerminalPolicyAuthorizations(
        sql: any SQLDatabase,
        cutoff: Date,
        limit: Int
    ) async throws -> Int {
        let candidates = try await sql.raw("""
            SELECT target.operation_key
            FROM im.policy_authorization_changes AS target
            WHERE target.committed
              AND target.committed_at IS NOT NULL
              AND target.committed_at <= \(bind: cutoff)
              AND NOT EXISTS (
                  SELECT 1 FROM im.policy_authorization_outbox AS outbox
                  WHERE outbox.operation_key = target.operation_key
                    AND (outbox.published_at IS NULL OR outbox.published_at > \(bind: cutoff))
              )
            ORDER BY target.committed_at, target.operation_key
            LIMIT \(bind: limit)
            FOR UPDATE OF target SKIP LOCKED
            """).all(decoding: PolicyAuthorizationCandidateKeyRow.self)
        guard !candidates.isEmpty else { return 0 }
        let keys = candidates.map(\.operationKey)
        _ = try await sql.raw("""
            DELETE FROM im.policy_authorization_outbox
            WHERE operation_key = ANY(\(bind: keys))
              AND published_at IS NOT NULL
              AND published_at <= \(bind: cutoff)
            """).run()
        return try await sql.raw("""
            DELETE FROM im.policy_authorization_changes AS target
            WHERE target.operation_key = ANY(\(bind: keys))
              AND target.committed
              AND target.committed_at <= \(bind: cutoff)
              AND NOT EXISTS (
                  SELECT 1 FROM im.policy_authorization_outbox AS outbox
                  WHERE outbox.operation_key = target.operation_key
              )
            RETURNING 1 AS value
            """).all(decoding: ControlHousekeepingDeletedRow.self).count
    }

    private func purgeTerminalGroupJoinQuotaIntents(
        sql: any SQLDatabase,
        cutoff: Date,
        limit: Int
    ) async throws -> Int {
        let candidates = try await sql.raw("""
            SELECT target.applicant_user_id, target.operation_id
            FROM im.group_join_quota_intents AS target
            WHERE target.phase IN ('terminal', 'denied')
              AND target.updated_at <= \(bind: cutoff)
            ORDER BY target.updated_at, target.applicant_user_id, target.operation_id
            LIMIT \(bind: limit)
            FOR UPDATE OF target SKIP LOCKED
            """).all(decoding: GroupJoinQuotaCandidateKeyRow.self)
        guard !candidates.isEmpty else { return 0 }
        var deleted = 0
        for key in candidates {
            _ = try await sql.raw("""
                DELETE FROM im.group_join_quota_aliases
                WHERE applicant_user_id = \(bind: key.applicantUserID)
                  AND canonical_operation_id = \(bind: key.operationID)
                """).run()
            deleted += try await sql.raw("""
                DELETE FROM im.group_join_quota_intents AS target
                WHERE target.applicant_user_id = \(bind: key.applicantUserID)
                  AND target.operation_id = \(bind: key.operationID)
                  AND target.phase IN ('terminal', 'denied')
                  AND target.updated_at <= \(bind: cutoff)
                  AND NOT EXISTS (
                      SELECT 1 FROM im.group_join_quota_aliases AS alias
                      WHERE alias.applicant_user_id = target.applicant_user_id
                        AND alias.canonical_operation_id = target.operation_id
                  )
                RETURNING 1 AS value
                """).all(decoding: ControlHousekeepingDeletedRow.self).count
        }
        return deleted
    }

    private func purgeObsoleteEditVisibility(
        sql: any SQLDatabase,
        cutoff: Date,
        limit: Int
    ) async throws -> Int {
        guard limit > 0 else { return 0 }
        try await sql.raw("SELECT set_config('app.allow_edit_visibility_gc', 'on', true)").run()
        // 由稀疏局部索引（已撤回消息 / 已解散房间 / 已裁剪日志房间）反向定位 message_edit_visibility 主键与唯一键，
        // 避免正常未撤回编辑占绝大多数时每轮对 message_edit_visibility 做全表回表扫描。
        let deleted = try await sql.raw("""
            WITH raw_candidates AS (
                (
                    SELECT ev.ctid
                    FROM im.messages AS m
                    JOIN im.message_edit_visibility AS ev
                      ON ev.message_id = m.message_id AND ev.room_id = m.room_id
                    JOIN im.room_dispatch_progress AS progress
                      ON progress.room_id = ev.room_id
                     AND progress.delivered_through >= ev.room_sequence
                    WHERE m.withdrawn_at IS NOT NULL
                      AND m.withdrawn_at <= \(bind: cutoff)
                    ORDER BY m.withdrawn_at, ev.message_id, ev.message_revision
                    LIMIT \(bind: limit)
                )
                UNION
                (
                    SELECT ev.ctid
                    FROM im.rooms AS r
                    JOIN im.message_edit_visibility AS ev
                      ON ev.room_id = r.room_id
                    JOIN im.room_dispatch_progress AS progress
                      ON progress.room_id = ev.room_id
                     AND progress.delivered_through >= ev.room_sequence
                    WHERE r.dissolved_at IS NOT NULL
                      AND r.dissolved_at <= \(bind: cutoff)
                    ORDER BY r.dissolved_at, ev.room_id, ev.room_sequence
                    LIMIT \(bind: limit)
                )
                UNION
                (
                    SELECT ev.ctid
                    FROM im.rooms AS r
                    JOIN im.message_edit_visibility AS ev
                      ON ev.room_id = r.room_id
                     AND ev.room_sequence <= r.log_trimmed_through_room_sequence
                    JOIN im.room_dispatch_progress AS progress
                      ON progress.room_id = ev.room_id
                     AND progress.delivered_through >= ev.room_sequence
                    WHERE r.log_trimmed_through_room_sequence > 0
                      AND NOT EXISTS (
                          SELECT 1 FROM im.messages AS m
                          WHERE m.message_id = ev.message_id
                      )
                    ORDER BY ev.room_id, ev.room_sequence
                    LIMIT \(bind: limit)
                )
            ), candidates AS (
                SELECT target.ctid
                FROM im.message_edit_visibility AS target
                JOIN raw_candidates ON raw_candidates.ctid = target.ctid
                LIMIT \(bind: limit)
                FOR UPDATE OF target SKIP LOCKED
            )
            DELETE FROM im.message_edit_visibility AS ev
            USING candidates
            WHERE ev.ctid = candidates.ctid
            RETURNING 1 AS value
            """).all(decoding: ControlHousekeepingDeletedRow.self).count
        try await sql.raw("SELECT set_config('app.allow_edit_visibility_gc', 'off', true)").run()
        return deleted
    }

    // message_send_completions 通过上方带提交时间窗、CDC 游标与转发收件箱三重围栏的专用路径归档至
    // 范围分区表 message_send_completions_archive，不走下方无分区归档的普通幂等表直接删除。
    static let idempotencyTables: [IdempotencyTable] = [
        // 即使申请人离开，审批决定仍保留精确的成员关系结果。
        // 匹配操作标识，避免绑定不一致时误删证据。
        .init(table: "room_membership_operations", timestamp: "created_at", additionalPredicate: "AND NOT EXISTS (SELECT 1 FROM im.group_join_requests AS request WHERE request.decided_by_user_id = target.actor_user_id AND request.decision_operation_id = target.operation_id)", roomOwned: true),
        .init(table: "moderation_operations", timestamp: "created_at", additionalPredicate: "AND NOT EXISTS (SELECT 1 FROM im.moderation_audit_entries AS audit WHERE audit.actor_user_id = target.actor_user_id AND audit.operation_id = target.operation_id)", roomOwned: true),
        .init(table: "read_receipt_operations", timestamp: "recorded_at", additionalPredicate: "", roomOwned: true),
        .init(table: "device_session_operations", timestamp: "created_at", additionalPredicate: ""),
        .init(table: "special_account_message_operations", timestamp: "created_at", additionalPredicate: "", roomOwned: true),
    ]
}

private struct ControlHousekeepingRotationRow: Decodable { let value: Int64 }
private struct ControlHousekeepingDeletedRow: Decodable { let value: Int }
private struct ArchiveMonthAnchorRow: Decodable {
    let monthAnchor: Date
    enum CodingKeys: String, CodingKey { case monthAnchor = "month_anchor" }
}
private struct GroupCreationCandidateKeyRow: Decodable {
    let actorUserID: UUID
    let operationID: UUID
    enum CodingKeys: String, CodingKey {
        case actorUserID = "actor_user_id"
        case operationID = "operation_id"
    }
}
private struct ForwardExportCandidateKeyRow: Decodable {
    let exportID: UUID
    enum CodingKeys: String, CodingKey { case exportID = "export_id" }
}
private struct PolicyAuthorizationCandidateKeyRow: Decodable {
    let operationKey: String
    enum CodingKeys: String, CodingKey { case operationKey = "operation_key" }
}
private struct GroupJoinQuotaCandidateKeyRow: Decodable {
    let applicantUserID: UUID
    let operationID: UUID
    enum CodingKeys: String, CodingKey {
        case applicantUserID = "applicant_user_id"
        case operationID = "operation_id"
    }
}

/// 分配行数预算时避免在接近 Int.max 的位置进行乘加运算。
/// 小预算会在各类别间轮转，而非总是先服务前面的类别。
struct ControlHousekeepingDeletionBudget {
    private let base: Int
    private let extra: Int
    private let categoryCount: Int
    private let start: Int
    private var index = 0

    init(total: Int, categoryCount: Int, rotation: UInt) {
        precondition(total > 0 && categoryCount > 0)
        self.categoryCount = categoryCount
        base = total / categoryCount
        extra = total % categoryCount
        start = Int(rotation % UInt(categoryCount))
    }

    mutating func take() -> Int {
        guard index < categoryCount else { return 0 }
        let distance = index >= start ? index - start : categoryCount - (start - index)
        index += 1
        return base + (distance < extra ? 1 : 0)
    }
}
