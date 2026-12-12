import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// PostgreSQL 游标与重置栅栏。
///
/// 拉取与确认绝不信任客户端提供的序号超出设备游标的代次范围或持久化日志水位。
public struct PostgresSyncStore: SyncStore {
    package static let preparedSQLPrefixes = [
        "/* im_sync_pull_page */", "/* im_sync_issue_capabilities */", "/* im_sync_ack */"
    ]

    private let database: any Database
    private let schema: String
    private let makeUUID: @Sendable () -> UUID
    private let capabilityLifetime: TimeInterval
    private let capabilityProfile: String
    /// 单个同步批次内编码后 `records` 重复字段的字节预算。
    ///
    /// 网关会把帧内其余字节留给信封、令牌、回执、代次与能力元数据。
    private let maximumEncodedRecordsBytes: Int

    /// 校验并保存数据库、schema 与批次预算。
    ///
    /// - Parameters:
    ///   - database: 存放设备游标与用户同步日志的数据库。
    ///   - schema: 目标 schema，需符合 `^[A-Za-z_][A-Za-z0-9_]*$`。
    ///   - capabilityProfile: 能力档位标识，需非空。
    ///   - maximumEncodedRecordsBytes: 单批编码记录字节上限，需大于零。
    ///   - makeUUID: 令牌与回执标识生成方式。
    ///   - capabilityLifetime: 快照与令牌能力存活秒数，需大于零。
    ///
    /// 参数越界时直接失败，避免出现越界分页或非法 schema 拼接。
    public init(
        database: any Database,
        schema: String = "im",
        capabilityProfile: String = "base",
        maximumEncodedRecordsBytes: Int = 48 * 1_024,
        makeUUID: @escaping @Sendable () -> UUID = { UUID() },
        capabilityLifetime: TimeInterval = 86_400
    ) {
        precondition(
            capabilityLifetime > 0 &&
            !capabilityProfile.isEmpty &&
            maximumEncodedRecordsBytes > 0
        )
        precondition(schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil)
        self.database = database
        self.schema = schema
        self.makeUUID = makeUUID
        self.capabilityLifetime = capabilityLifetime
        self.capabilityProfile = capabilityProfile
        self.maximumEncodedRecordsBytes = maximumEncodedRecordsBytes
    }

    /// 拉取同步记录或要求设备重置。
    ///
    /// - Parameters:
    ///   - userID: 目标用户。
    ///   - deviceID: 发起同步的设备。
    ///   - syncToken: 上次同步令牌。
    ///   - maxRecords: 本次最多返回的记录数。
    ///   - requireSnapshot: 是否要求以快照方式同步。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 拉取结果。
    /// - Throws: 设备已吊销、令牌非法或持久化失败时抛出。
    public func pull(userID: UserID, deviceID: DeviceID, syncToken: SyncToken?, maxRecords: Int, position: PersonalSyncPosition = .initial, requireSnapshot: Bool = false, now: Date) async throws -> SyncPullResult {
        guard maxRecords > 0, maxRecords < Int.max else { throw SyncStoreError.invalidRecordLimit }
        guard postgresTimestampCanEncode(now) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        guard position.generation > 0, let localGeneration = Int64(exactly: position.generation),
              let applied = Int64(exactly: position.appliedSequence) else { throw SyncServiceError.invalidRequest }
        let userUUID = try uuid(userID)
        let deviceUUID = try uuid(deviceID)
        let capabilityExpiry = postgresFutureTimestamp(now: now, interval: capabilityLifetime)
        let renewBefore = postgresFutureTimestamp(now: now, interval: capabilityLifetime / 2)
        return try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw RoomWriteStoreError.corruptPersistenceState }
            let metadata = try await preparePullPage(sql: sql, userID: userUUID, deviceID: deviceUUID,
                syncToken: syncToken, maxRecords: maxRecords, requireSnapshot: requireSnapshot,
                localGeneration: localGeneration, applied: applied,
                now: now, capabilityExpiry: capabilityExpiry, renewBefore: renewBefore)
            let cursor = metadata.cursor
            if cursor.state == "reset_preparing" {
                guard let snapshotID = cursor.pendingSnapshotID else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                return .resetPreparing(
                    snapshotID: try SnapshotID(snapshotID.uuidString),
                    generation: try unsigned(cursor.resetGeneration),
                    retryAfter: 1
                )
            }
            if cursor.state == "reset_pending" {
                guard let snapshotID = cursor.pendingSnapshotID,
                      let base = cursor.pendingBaseSequence,
                      let snapshot = try await sql.raw("""
                    SELECT LEAST(artifact.expires_at, reset.expires_at) AS expires_at
                    FROM \(unsafeRaw: table("sync_snapshot_artifacts")) AS artifact
                    JOIN \(unsafeRaw: table("device_snapshot_resets")) AS reset
                      ON reset.snapshot_id = artifact.snapshot_id
                    WHERE artifact.snapshot_id = \(bind: snapshotID) AND artifact.user_id = \(bind: userUUID)
                      AND reset.user_id = \(bind: userUUID) AND reset.device_id = \(bind: deviceUUID)
                      AND reset.reset_generation = \(bind: cursor.resetGeneration)
                      AND artifact.state = 'published' AND reset.state = 'ready'
                    """).first(decoding: SnapshotMetadataRow.self)
                else { throw RoomWriteStoreError.corruptPersistenceState }
                guard postgresTimestampCanEncode(snapshot.expiresAt) else { throw RoomWriteStoreError.corruptPersistenceState }
                return .resetRequired(
                    snapshotID: try SnapshotID(snapshotID.uuidString),
                    generation: try unsigned(cursor.resetGeneration),
                    baseSequence: try unsigned(base),
                    expiresAt: snapshot.expiresAt
                )
            }
            guard cursor.state == "ready" else { throw RoomWriteStoreError.corruptPersistenceState }
            // 待处理的重置只报告其既有分配。
            // 签发能力或暂存重置时须设置新的截止时间。
            guard let expiresAt = capabilityExpiry else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let generation = try unsigned(cursor.resetGeneration)
            guard let startSequence = metadata.startSequence else {
                throw SyncStoreError.invalidOrExpiredSyncToken
            }
            let retainedFloor = metadata.retainedFloor
            // Never promote a device generation or acknowledgement from a client claim.
            guard localGeneration <= cursor.resetGeneration else { throw SyncStoreError.generationMismatch }
            let needsBaseline = requireSnapshot || localGeneration != cursor.resetGeneration
                || (applied == 0 && cursor.acknowledgedSequence > 0)
            if needsBaseline {
                // 空账号没有同步日志触发器来初始化检查点。
                // 首个事件前基准值为零有效；已确认的非零游标
                // 由下方的压缩下界保护。
                try await sql.raw("""
                    INSERT INTO \(unsafeRaw: table("user_projection_checkpoints")) (user_id, projected_sequence, updated_at)
                    SELECT \(bind: userUUID), 0, \(bind: now)
                    WHERE NOT EXISTS (SELECT 1 FROM \(unsafeRaw: table("user_sync_sequences")) WHERE user_id = \(bind: userUUID) AND next_sequence > 0)
                    ON CONFLICT (user_id) DO NOTHING
                    """).run()
            }
            func prepareReset() async throws -> SyncPullResult {
                let reset = try await PostgresSnapshotResetStager.stage(
                    sql: sql, schema: schema,
                    userID: userUUID, deviceID: deviceUUID,
                    currentGeneration: cursor.resetGeneration,
                    retainedFloor: max(retainedFloor, cursor.acknowledgedSequence),
                    capabilityProfile: capabilityProfile,
                    capabilityLifetime: capabilityLifetime,
                    now: now, makeUUID: makeUUID
                )
                return .resetPreparing(
                    snapshotID: try SnapshotID(reset.snapshotID.uuidString),
                    generation: try unsigned(reset.generation), retryAfter: 1
                )
            }
            if needsBaseline || startSequence < retainedFloor { return try await prepareReset() }
            let rows = metadata.records
            let replaying = startSequence < cursor.acknowledgedSequence
            // A replay must cover the prior ACK in this page. A shorter page would
            // require a regressing ACK, which the receipt fence correctly rejects.
            if replaying && (rows.last?.sequence ?? startSequence) < cursor.acknowledgedSequence {
                return try await prepareReset()
            }
            if rows.isEmpty {
                guard let empty = metadata.emptyCapabilities else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                return .ready(generation: generation, records: [], nextSyncToken: empty.token,
                    receipt: empty.receipt, hasMore: false)
            }
            let candidates = try rows.prefix(maxRecords).map {
                try SyncRecord(sequence: try unsigned($0.sequence), sourceEventID: try EventID($0.sourceEventID.uuidString), projectionKind: $0.projectionKind, payload: $0.payload)
            }
            var records: [SyncRecord] = []
            records.reserveCapacity(candidates.count)
            var encodedRecordsBytes = 0
            var previousSequence = startSequence
            for candidate in candidates {
                let candidateBytes = encodedSyncBatchRecordFieldBytes(candidate)
                if replaying && candidate.sequence != UInt64(previousSequence) + 1 {
                    return try await prepareReset()
                }
                guard candidateBytes <= maximumEncodedRecordsBytes else {
                    // 保留可发送的前缀。超大的记录留在下一页开头，不能跳过。
                    if replaying && records.isEmpty { return try await prepareReset() }
                    guard !records.isEmpty else { throw SyncStoreError.syncRecordTooLarge }
                    break
                }
                guard encodedRecordsBytes <= maximumEncodedRecordsBytes - candidateBytes else {
                    break
                }
                // 签发能力前校验返回的整个前缀。
                // 尚未发送的预读记录属于后续拉取。
                let (expectedSequence, overflow) = previousSequence.addingReportingOverflow(1)
                guard !overflow, expectedSequence > 0,
                      candidate.sequence == UInt64(expectedSequence) else {
                    throw SyncStoreError.syncLogSequenceGap
                }
                records.append(candidate)
                encodedRecordsBytes += candidateBytes
                previousSequence = expectedSequence
            }
            if previousSequence < cursor.acknowledgedSequence { return try await prepareReset() }
            let hasMore = rows.count > records.count
            let lastSequence = try records.last.map { try signed($0.sequence) } ?? startSequence
            let firstSequence = try records.first.map { try signed($0.sequence) } ?? startSequence
            let nextToken = try SyncToken(makeUUID().uuidString)
            let receipt = try SyncReceipt(makeUUID().uuidString)
            try await sql.raw("""
                /* im_sync_issue_capabilities */
                WITH issued_token AS (
                    INSERT INTO \(unsafeRaw: table("sync_tokens"))
                        (token, user_id, device_id, reset_generation, watermark, expires_at, created_at)
                    VALUES (\(bind: nextToken.rawValue), \(bind: userUUID), \(bind: deviceUUID),
                            \(bind: cursor.resetGeneration), \(bind: lastSequence), \(bind: expiresAt), \(bind: now))
                    RETURNING 1
                )
                INSERT INTO \(unsafeRaw: table("sync_receipts"))
                    (receipt, user_id, device_id, reset_generation, first_sequence,
                     last_sequence, expires_at, created_at)
                SELECT \(bind: receipt.rawValue), \(bind: userUUID), \(bind: deviceUUID),
                       \(bind: cursor.resetGeneration), \(bind: firstSequence),
                       \(bind: lastSequence), \(bind: expiresAt), \(bind: now)
                FROM issued_token
                """).run()
            return .ready(generation: generation, records: records, nextSyncToken: nextToken, receipt: receipt, hasMore: hasMore)
        }
    }

    /// 确认已连续处理的最高序号。
    ///
    /// - Parameters:
    ///   - userID: 目标用户。
    ///   - deviceID: 发起同步的设备。
    ///   - generation: 同步代次。
    ///   - highestContiguousSequence: 已连续处理的最高序号。
    ///   - receipt: 本次确认回执。
    ///   - now: 服务端统一授时时刻。
    /// - Throws: 序号超出水印、设备已吊销或持久化失败时抛出。
    public func acknowledge(userID: UserID, deviceID: DeviceID, generation: UInt64, highestContiguousSequence: UInt64, receipt: SyncReceipt, now: Date) async throws {
        guard postgresTimestampCanEncode(now) else { throw RoomWriteStoreError.corruptPersistenceState }
        let userUUID = try uuid(userID)
        let deviceUUID = try uuid(deviceID)
        let generation = try signed(generation)
        let sequence = try signed(highestContiguousSequence)
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            // A valid receipt was issued with an existing cursor. ACK never has
            // to initialize one. Keep advisory waiting in a separate statement
            // so revocation is checked against a fresh authority snapshot.
            try await lockDevice(sql: sql, userID: userUUID, deviceID: deviceUUID)
            guard let row = try await sql.raw("""
                /* im_sync_ack */
                WITH active AS MATERIALIZED (
                    SELECT NOT EXISTS (
                        SELECT 1 FROM \(unsafeRaw: table("revoked_device_projection_tombstones"))
                        WHERE user_id = \(bind: userUUID) AND device_id = \(bind: deviceUUID)
                    ) AS is_active
                ), locked_cursor AS MATERIALIZED (
                    SELECT cursor.* FROM \(unsafeRaw: table("device_sync_cursors")) AS cursor
                    CROSS JOIN active
                    WHERE cursor.user_id = \(bind: userUUID) AND cursor.device_id = \(bind: deviceUUID)
                      AND active.is_active
                    FOR UPDATE OF cursor
                ), authority AS MATERIALIZED (
                SELECT active.is_active, cursor.user_id, cursor.device_id, cursor.state, cursor.reset_generation, cursor.acknowledged_sequence,
                       cursor.pending_snapshot_id, cursor.pending_base_sequence,
                       cursor.completed_snapshot_id, cursor.completed_snapshot_ack_receipt,
                       cursor.completed_snapshot_generation,
                       cursor.completed_snapshot_base_sequence,
                       receipt.first_sequence, receipt.last_sequence
                FROM active LEFT JOIN locked_cursor AS cursor ON TRUE
                LEFT JOIN \(unsafeRaw: table("sync_receipts")) AS receipt
                  ON receipt.receipt = \(bind: receipt.rawValue)
                 AND receipt.user_id = cursor.user_id
                 AND receipt.device_id = cursor.device_id
                 AND receipt.reset_generation = \(bind: generation)
                 AND receipt.expires_at > \(bind: now)
                ), advanced AS (
                    UPDATE \(unsafeRaw: table("device_sync_cursors")) AS target
                    SET acknowledged_sequence = \(bind: sequence)
                    FROM authority
                    WHERE target.user_id = authority.user_id AND target.device_id = authority.device_id
                      AND authority.is_active
                      AND \(bind: sequence) BETWEEN authority.first_sequence AND authority.last_sequence
                      AND \(bind: sequence) > authority.acknowledged_sequence
                      AND ((authority.state = 'ready' AND authority.reset_generation = \(bind: generation))
                        OR (authority.state <> 'ready' AND authority.reset_generation > 1
                            AND authority.reset_generation - 1 = \(bind: generation)
                            AND authority.pending_base_sequence >= \(bind: sequence)))
                    RETURNING 1
                )
                SELECT authority.*, (SELECT count(*) FROM advanced) AS advanced_count FROM authority
                """).first()
            else { throw RoomWriteStoreError.corruptPersistenceState }
            guard try row.decode(column: "is_active", as: Bool.self) else { throw SyncStoreError.deviceRevoked }
            guard try row.decode(column: "state", as: String?.self) != nil else {
                throw SyncStoreError.invalidOrExpiredSyncReceipt
            }
            let cursorAndReceipt = try row.decode(model: DeviceCursorAndReceiptRow.self)
            let cursor = cursorAndReceipt.cursor
            guard let firstSequence = cursorAndReceipt.firstSequence,
                let lastSequence = cursorAndReceipt.lastSequence,
                sequence >= firstSequence, sequence <= lastSequence,
                sequence >= cursor.acknowledgedSequence
            else { throw SyncStoreError.invalidOrExpiredSyncReceipt }
            let nextGeneration = generation.addingReportingOverflow(1)
            let matchesReadyGeneration = cursor.state == "ready" && cursor.resetGeneration == generation
            let matchesImmediatelyPreResetGeneration =
                cursor.state != "ready" &&
                !nextGeneration.overflow &&
                cursor.resetGeneration == nextGeneration.partialValue &&
                (cursor.pendingBaseSequence ?? -1) >= sequence
            guard matchesReadyGeneration || matchesImmediatelyPreResetGeneration else {
                if cursor.state == "ready" { throw SyncStoreError.generationMismatch }
                throw SyncStoreError.resetRequired
            }
            // Repeated confirmations still validate receipt, generation and
            // revocation above, but need not rewrite the cursor row.
            guard sequence > cursor.acknowledgedSequence else { return }
            guard try row.decode(column: "advanced_count", as: Int64.self) == 1 else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
        }
    }

    /// 读取快照清单。
    ///
    /// - Parameters:
    ///   - userID: 目标用户。
    ///   - deviceID: 发起同步的设备。
    ///   - snapshotID: 目标快照标识。
    ///   - generation: 同步代次。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 快照清单。
    /// - Throws: 快照不存在、代次不符或持久化失败时抛出。
    public func fetchSnapshotManifest(userID: UserID, deviceID: DeviceID, snapshotID: SnapshotID, generation: UInt64, now: Date) async throws -> SnapshotManifest {
        guard postgresTimestampCanEncode(now) else { throw RoomWriteStoreError.corruptPersistenceState }
        let userUUID = try uuid(userID)
        let deviceUUID = try uuid(deviceID)
        let snapshotUUID = try uuid(snapshotID)
        let generation = try signed(generation)
        return try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            try await lockActiveDevice(sql: sql, userID: userUUID, deviceID: deviceUUID)
            guard let cursor = try await fetchCursor(sql: sql, userID: userUUID, deviceID: deviceUUID, lock: true),
                  cursor.state == "reset_pending", cursor.resetGeneration == generation, cursor.pendingSnapshotID == snapshotUUID,
                  let manifest = try await sql.raw("""
                    SELECT artifact.base_user_sync_sequence, artifact.root_digest, artifact.schema_version,
                           artifact.capability_profile, artifact.page_count, artifact.item_count,
                           artifact.total_bytes, reset.next_sync_token, reset.snapshot_receipt,
                           LEAST(artifact.expires_at, reset.expires_at) AS expires_at
                    FROM \(unsafeRaw: table("sync_snapshot_artifacts")) AS artifact
                    JOIN \(unsafeRaw: table("device_snapshot_resets")) AS reset
                      ON reset.snapshot_id = artifact.snapshot_id
                    WHERE artifact.snapshot_id = \(bind: snapshotUUID) AND artifact.user_id = \(bind: userUUID)
                      AND reset.user_id = \(bind: userUUID) AND reset.device_id = \(bind: deviceUUID)
                      AND reset.reset_generation = \(bind: generation)
                      AND artifact.state = 'published' AND reset.state = 'ready'
                      AND artifact.expires_at > \(bind: now) AND reset.expires_at > \(bind: now)
                    """).first(decoding: SnapshotManifestRow.self)
            else { throw SyncStoreError.snapshotExpiredOrInvalid }
            guard postgresTimestampCanEncode(manifest.expiresAt) else { throw RoomWriteStoreError.corruptPersistenceState }
            return try .init(
                snapshotID: snapshotID,
                generation: unsigned(generation),
                baseSequence: unsigned(manifest.baseSequence),
                rootDigest: manifest.rootDigest,
                schemaVersion: UInt32(manifest.schemaVersion),
                capabilityProfile: manifest.capabilityProfile,
                pageCount: UInt32(manifest.pageCount),
                totalItems: unsigned(manifest.itemCount),
                totalBytes: unsigned(manifest.totalBytes),
                nextSyncToken: .init(manifest.nextSyncToken),
                receipt: .init(manifest.receipt),
                expiresAt: manifest.expiresAt
            )
        }
    }

    /// 读取快照分页。
    ///
    /// - Parameters:
    ///   - userID: 目标用户。
    ///   - deviceID: 发起同步的设备。
    ///   - snapshotID: 目标快照标识。
    ///   - generation: 同步代次。
    ///   - rootDigest: 期望的根摘要。
    ///   - index: 页序号。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 快照分页。
    /// - Throws: 页面不存在、摘要不符或持久化失败时抛出。
    public func fetchSnapshotPage(userID: UserID, deviceID: DeviceID, snapshotID: SnapshotID, generation: UInt64, rootDigest: String, index: UInt32, now: Date) async throws -> SnapshotPage {
        guard postgresTimestampCanEncode(now) else { throw RoomWriteStoreError.corruptPersistenceState }
        let userUUID = try uuid(userID)
        let deviceUUID = try uuid(deviceID)
        let snapshotUUID = try uuid(snapshotID)
        let generation = try signed(generation)
        guard let index = Int(exactly: index) else { throw SyncStoreError.snapshotExpiredOrInvalid }
        return try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            try await lockActiveDevice(sql: sql, userID: userUUID, deviceID: deviceUUID)
            guard let cursor = try await fetchCursor(sql: sql, userID: userUUID, deviceID: deviceUUID, lock: true),
                  cursor.state == "reset_pending", cursor.resetGeneration == generation, cursor.pendingSnapshotID == snapshotUUID,
                  let page = try await sql.raw("""
                    SELECT page.first_projection_kind, page.first_entity_key,
                           page.last_projection_kind, page.last_entity_key,
                           page.item_count, page.page_digest, page.payload
                    FROM \(unsafeRaw: table("sync_snapshot_pages")) AS page
                    JOIN \(unsafeRaw: table("sync_snapshot_artifacts")) AS artifact
                      ON artifact.snapshot_id = page.snapshot_id
                    JOIN \(unsafeRaw: table("device_snapshot_resets")) AS reset
                      ON reset.snapshot_id = artifact.snapshot_id
                    WHERE page.snapshot_id = \(bind: snapshotUUID) AND page.page_index = \(bind: index)
                      AND artifact.user_id = \(bind: userUUID) AND artifact.root_digest = \(bind: rootDigest)
                      AND artifact.state = 'published' AND artifact.expires_at > \(bind: now)
                      AND reset.user_id = \(bind: userUUID) AND reset.device_id = \(bind: deviceUUID)
                      AND reset.reset_generation = \(bind: generation) AND reset.state = 'ready'
                      AND reset.expires_at > \(bind: now)
                    """).first(decoding: SnapshotPageRow.self)
            else { throw SyncStoreError.snapshotExpiredOrInvalid }
            return try .init(
                snapshotID: snapshotID, generation: unsigned(generation), rootDigest: rootDigest,
                index: UInt32(index),
                firstKey: .init(projectionKind: page.firstProjectionKind, entityKey: page.firstEntityKey),
                lastKey: .init(projectionKind: page.lastProjectionKind, entityKey: page.lastEntityKey),
                itemCount: UInt32(page.itemCount), digest: page.digest, payload: page.payload
            )
        }
    }

    /// 确认快照已接收完成。
    ///
    /// - Parameters:
    ///   - userID: 目标用户。
    ///   - deviceID: 发起同步的设备。
    ///   - snapshotID: 目标快照标识。
    ///   - generation: 同步代次。
    ///   - baseSequence: 快照基准序号。
    ///   - receipt: 本次确认回执。
    ///   - now: 服务端统一授时时刻。
    /// - Throws: 代次或基准序号不符、设备已吊销或持久化失败时抛出。
    public func acknowledgeSnapshot(userID: UserID, deviceID: DeviceID, snapshotID: SnapshotID, generation: UInt64, baseSequence: UInt64, receipt: SyncReceipt, now: Date) async throws {
        guard postgresTimestampCanEncode(now) else { throw RoomWriteStoreError.corruptPersistenceState }
        let userUUID = try uuid(userID)
        let deviceUUID = try uuid(deviceID)
        let snapshotUUID = try uuid(snapshotID)
        let generation = try signed(generation)
        let base = try signed(baseSequence)
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            try await lockActiveDevice(sql: sql, userID: userUUID, deviceID: deviceUUID)
            guard let cursor = try await fetchCursor(
                sql: sql, userID: userUUID, deviceID: deviceUUID, lock: true
            ) else { throw RoomWriteStoreError.corruptPersistenceState }
            if cursor.completedSnapshotID == snapshotUUID,
               cursor.completedSnapshotAckReceipt == receipt.rawValue,
               cursor.completedSnapshotGeneration == generation,
               cursor.completedSnapshotBaseSequence == base
            {
                // 首次 ACK 已提交代次围栏。精确重放已认证的 ACK
                // 可直接视为成功，无须再次移动游标。即使运维操作已暂存下一代次，
                // 这一规则仍成立：客户端可能在服务端首次提交后、
                // 本地影子状态激活前崩溃。
                return
            }
            guard cursor.state == "reset_pending" else { throw SyncStoreError.noResetPending }
            guard cursor.resetGeneration == generation,
                  cursor.pendingSnapshotID == snapshotUUID,
                  cursor.pendingBaseSequence == base
            else { throw SyncStoreError.snapshotFenceMismatch }
            guard let snapshot = try await sql.raw("""
                SELECT artifact.snapshot_id
                FROM \(unsafeRaw: table("sync_snapshot_artifacts")) AS artifact
                JOIN \(unsafeRaw: table("device_snapshot_resets")) AS reset
                  ON reset.snapshot_id = artifact.snapshot_id
                WHERE artifact.snapshot_id = \(bind: snapshotUUID) AND artifact.user_id = \(bind: userUUID)
                  AND artifact.base_user_sync_sequence = \(bind: base) AND artifact.state = 'published'
                  AND reset.user_id = \(bind: userUUID) AND reset.device_id = \(bind: deviceUUID)
                  AND reset.reset_generation = \(bind: generation)
                  AND reset.snapshot_receipt = \(bind: receipt.rawValue) AND reset.state = 'ready'
                  AND artifact.expires_at > \(bind: now) AND reset.expires_at > \(bind: now)
                FOR UPDATE OF reset
                """).first(decoding: SnapshotIDRow.self)
            else { throw SyncStoreError.snapshotExpiredOrInvalid }
            try await sql.raw("""
                UPDATE \(unsafeRaw: table("device_snapshot_resets"))
                SET state = 'acknowledged', acknowledged_at = \(bind: now)
                WHERE user_id = \(bind: userUUID) AND device_id = \(bind: deviceUUID)
                  AND reset_generation = \(bind: generation) AND snapshot_id = \(bind: snapshot.snapshotID)
                """).run()
            try await sql.raw("""
                UPDATE \(unsafeRaw: table("device_sync_cursors"))
                SET state = 'ready', acknowledged_sequence = \(bind: base),
                    pending_snapshot_id = NULL, pending_base_sequence = NULL, pending_snapshot_expires_at = NULL,
                    completed_snapshot_id = \(bind: snapshotUUID), completed_snapshot_ack_receipt = \(bind: receipt.rawValue),
                    completed_snapshot_generation = \(bind: generation), completed_snapshot_base_sequence = \(bind: base)
                WHERE user_id = \(bind: userUUID) AND device_id = \(bind: deviceUUID)
                """).run()
        }
    }

    /// Advisory waiting must end before establishing the authority snapshot. A CTE
    /// dependency orders execution, but cannot refresh a statement's MVCC snapshot.
    private func lockDevice(sql: any SQLDatabase, userID: UUID, deviceID: UUID) async throws {
        try await sql.raw("""
            SELECT pg_advisory_xact_lock(hashtextextended(
                CONCAT(\(bind: userID), ':', \(bind: deviceID)), 684927
            ))
            """).run()
    }

    private func preparePullPage(
        sql: any SQLDatabase, userID: UUID, deviceID: UUID,
        syncToken: SyncToken?, maxRecords: Int, requireSnapshot: Bool,
        localGeneration: Int64, applied: Int64, now: Date, capabilityExpiry: Date?, renewBefore: Date?
    ) async throws -> (cursor: DeviceCursorRow, retainedFloor: Int64, startSequence: Int64?,
        records: [SyncLogRow], emptyCapabilities: (token: SyncToken, receipt: SyncReceipt)?) {
        try await lockDevice(sql: sql, userID: userID, deviceID: deviceID)
        // Existing rows are actually locked. Newly inserted rows are returned by
        // the modifying CTE, never read back from its older statement snapshot.
        // The device advisory lock serializes every supported cursor creator.
        let rows = try await sql.raw("""
            /* im_sync_pull_page */
            WITH active AS MATERIALIZED (
                SELECT NOT EXISTS (
                    SELECT 1 FROM \(unsafeRaw: table("revoked_device_projection_tombstones"))
                    WHERE user_id = \(bind: userID) AND device_id = \(bind: deviceID)
                ) AS is_active
            ), existing AS MATERIALIZED (
                SELECT cursor.* FROM \(unsafeRaw: table("device_sync_cursors")) AS cursor
                CROSS JOIN active
                WHERE cursor.user_id = \(bind: userID) AND cursor.device_id = \(bind: deviceID)
                  AND active.is_active
                FOR UPDATE OF cursor
            ), inserted AS (
                INSERT INTO \(unsafeRaw: table("device_sync_cursors"))
                    (user_id, device_id, state, reset_generation)
                SELECT \(bind: userID), \(bind: deviceID), 'ready', 1 FROM active
                WHERE is_active AND NOT EXISTS (SELECT 1 FROM existing)
                ON CONFLICT (user_id, device_id) DO NOTHING
                RETURNING *
            ), selected AS MATERIALIZED (
                SELECT * FROM existing UNION ALL SELECT * FROM inserted
            ), cursor_barrier AS MATERIALIZED (
                SELECT count(*) AS cursor_count, bool_and(state = 'ready') AS is_ready FROM selected
            ), retention AS MATERIALIZED (
                SELECT retained.compacted_through_sequence
                FROM \(unsafeRaw: table("user_sync_retention")) AS retained
                CROSS JOIN cursor_barrier
                WHERE retained.user_id = \(bind: userID) AND cursor_barrier.cursor_count = 1
                  AND cursor_barrier.is_ready
                FOR SHARE OF retained
            ), position AS MATERIALIZED (
                SELECT active.is_active, cursor_barrier.cursor_count, selected.*,
                       COALESCE(retention.compacted_through_sequence, 0) AS retained_floor,
                       CASE
                         WHEN \(bind: requireSnapshot) OR selected.reset_generation <> \(bind: localGeneration)
                           THEN selected.acknowledged_sequence
                         WHEN \(bind: applied) < selected.acknowledged_sequence THEN \(bind: applied)
                         WHEN \(bind: syncToken == nil) THEN selected.acknowledged_sequence
                         WHEN token.watermark BETWEEN selected.acknowledged_sequence AND \(bind: applied)
                           THEN token.watermark
                       END AS start_sequence
                FROM active CROSS JOIN cursor_barrier
                LEFT JOIN selected ON TRUE LEFT JOIN retention ON TRUE
                LEFT JOIN \(unsafeRaw: table("sync_tokens")) AS token
                  ON token.token = \(bind: syncToken?.rawValue)
                 AND token.user_id = selected.user_id AND token.device_id = selected.device_id
                 AND token.reset_generation = selected.reset_generation AND token.expires_at > \(bind: now)
            ), page AS MATERIALIZED (
                SELECT entries.* FROM position
                CROSS JOIN LATERAL (
                    SELECT log.user_sync_sequence, log.source_event_id, log.projection_kind,
                           log.payload
                    FROM \(unsafeRaw: table("user_sync_log")) AS log
                    WHERE log.user_id = \(bind: userID) AND log.user_sync_sequence > position.start_sequence
                      AND position.state = 'ready' AND NOT \(bind: requireSnapshot)
                      AND position.reset_generation = \(bind: localGeneration)
                      AND (position.start_sequence > 0 OR position.acknowledged_sequence = 0)
                      AND position.start_sequence >= position.retained_floor
                    ORDER BY log.user_sync_sequence LIMIT \(bind: maxRecords + 1)
                ) entries
            ), empty_position AS MATERIALIZED (
                SELECT user_id,device_id,reset_generation,start_sequence FROM position
                WHERE state = 'ready' AND NOT \(bind: requireSnapshot)
                  AND reset_generation = \(bind: localGeneration) AND start_sequence >= acknowledged_sequence
                  AND start_sequence >= retained_floor AND \(bind: capabilityExpiry)::timestamptz IS NOT NULL
                  AND NOT EXISTS (SELECT 1 FROM page)
            ), reusable AS MATERIALIZED (
                SELECT token.token, receipt.receipt
                FROM empty_position e
                CROSS JOIN LATERAL (
                    SELECT recent.token FROM (
                        SELECT token,watermark FROM \(unsafeRaw: table("sync_tokens"))
                        WHERE user_id=e.user_id AND device_id=e.device_id AND reset_generation=e.reset_generation
                          AND expires_at > \(bind: renewBefore)
                        ORDER BY expires_at DESC LIMIT 4
                    ) recent WHERE recent.watermark=e.start_sequence LIMIT 1
                ) token
                CROSS JOIN LATERAL (
                    SELECT recent.receipt FROM (
                        SELECT receipt,first_sequence,last_sequence FROM \(unsafeRaw: table("sync_receipts"))
                        WHERE user_id=e.user_id AND device_id=e.device_id AND reset_generation=e.reset_generation
                          AND expires_at > \(bind: renewBefore)
                        ORDER BY expires_at DESC LIMIT 4
                    ) recent WHERE recent.first_sequence=e.start_sequence AND recent.last_sequence=e.start_sequence LIMIT 1
                ) receipt
            ), issued_empty_token AS (
                INSERT INTO \(unsafeRaw: table("sync_tokens"))
                    (token,user_id,device_id,reset_generation,watermark,expires_at,created_at)
                SELECT gen_random_uuid()::text,user_id,device_id,reset_generation,start_sequence,\(bind: capabilityExpiry),\(bind: now)
                FROM empty_position WHERE NOT EXISTS (SELECT 1 FROM reusable)
                RETURNING token,user_id,device_id,reset_generation,watermark,expires_at,created_at
            ), issued_empty_receipt AS (
                INSERT INTO \(unsafeRaw: table("sync_receipts"))
                    (receipt,user_id,device_id,reset_generation,first_sequence,last_sequence,expires_at,created_at)
                SELECT gen_random_uuid()::text,user_id,device_id,reset_generation,watermark,watermark,expires_at,created_at
                FROM issued_empty_token RETURNING receipt
            ), empty_capabilities AS (
                SELECT token,receipt FROM reusable UNION ALL
                SELECT token,receipt FROM issued_empty_token CROSS JOIN issued_empty_receipt
            )
            SELECT position.*,page.*,empty_capabilities.token AS empty_token,empty_capabilities.receipt AS empty_receipt
            FROM position LEFT JOIN page ON TRUE LEFT JOIN empty_capabilities ON TRUE
            ORDER BY page.user_sync_sequence
            """).all()
        guard let row = rows.first else { throw RoomWriteStoreError.corruptPersistenceState }
        guard try row.decode(column: "is_active", as: Bool.self) else {
            throw SyncStoreError.deviceRevoked
        }
        guard try row.decode(column: "cursor_count", as: Int64.self) == 1 else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let emptyToken = try row.decode(column: "empty_token", as: String?.self)
        let emptyReceipt = try row.decode(column: "empty_receipt", as: String?.self)
        let emptyCapabilities: (SyncToken, SyncReceipt)?
        if let emptyToken, let emptyReceipt {
            emptyCapabilities = try (SyncToken(emptyToken), SyncReceipt(emptyReceipt))
        } else {
            guard emptyToken == nil && emptyReceipt == nil else { throw RoomWriteStoreError.corruptPersistenceState }
            emptyCapabilities = nil
        }
        return (try row.decode(model: DeviceCursorRow.self),
                try row.decode(column: "retained_floor", as: Int64.self),
                try row.decode(column: "start_sequence", as: Int64?.self),
                try rows.compactMap { row in
                    guard try row.decode(column: "user_sync_sequence", as: Int64?.self) != nil else { return nil }
                    return try row.decode(model: SyncLogRow.self)
                }, emptyCapabilities)
    }

    /// 使游标创建与变更同异步吊销清理串行化。
    ///
    /// 一旦单调墓碑提交，任何在途或重试的同步请求都无法重新创建该设备的私有状态。
    ///
    /// - Parameters:
    ///   - sql: 当前事务使用的数据库连接。
    ///   - userID: 目标用户。
    ///   - deviceID: 目标设备。
    /// - Throws: 设备已吊销时抛出 ``SyncStoreError/deviceRevoked``；
    ///   记录异常时抛出 ``RoomWriteStoreError/corruptPersistenceState``。
    private func lockActiveDevice(
        sql: any SQLDatabase,
        userID: UUID,
        deviceID: UUID
    ) async throws {
        try await lockDevice(sql: sql, userID: userID, deviceID: deviceID)
        guard let active = try await sql.raw("""
            SELECT NOT EXISTS (
                SELECT 1
                FROM \(unsafeRaw: table("revoked_device_projection_tombstones"))
                WHERE user_id = \(bind: userID) AND device_id = \(bind: deviceID)
            ) AS is_active
            """).first(decoding: ActiveDeviceRow.self)
        else { throw RoomWriteStoreError.corruptPersistenceState }
        guard active.isActive else { throw SyncStoreError.deviceRevoked }
    }

    private func fetchCursor(sql: any SQLDatabase, userID: UUID, deviceID: UUID, lock: Bool) async throws -> DeviceCursorRow? {
        let suffix = lock ? " FOR UPDATE" : ""
        return try await sql.raw("""
            SELECT state, reset_generation, acknowledged_sequence, pending_snapshot_id, pending_base_sequence,
                   completed_snapshot_id, completed_snapshot_ack_receipt,
                   completed_snapshot_generation, completed_snapshot_base_sequence
            FROM \(unsafeRaw: table("device_sync_cursors"))
            WHERE user_id = \(bind: userID) AND device_id = \(bind: deviceID)\(unsafeRaw: suffix)
            """).first(decoding: DeviceCursorRow.self)
    }

    private func table(_ name: String) -> String { "\(schema).\(name)" }
}


/// 计算单个 `IMSyncBatch.records` 重复字段的精确 protobuf 线路字节数。
///
/// 把该估算与游标推进放在一起，可避免已签发的令牌跳过后被传输边界裁剪掉的记录。
///
/// - Parameter record: 待估算的同步记录。
/// - Returns: 该记录编码后的字节数。
func encodedSyncBatchRecordFieldBytes(_ record: SyncRecord) -> Int {
    let sequenceBytes = record.sequence == 0 ? 0 : (1 + protobufVarintBytes(record.sequence))
    let sourceCount = record.sourceEventID.wireBytes?.count ?? 0
    let sourceEventBytes = sourceCount == 0 ? 0 : protobufLengthDelimitedBytes(sourceCount)
    let payloadBytes = protobufLengthDelimitedBytes(record.payload.count)
    let recordBytes = sequenceBytes + sourceEventBytes + payloadBytes
    return 1 + protobufVarintBytes(UInt64(recordBytes)) + recordBytes
}

private func protobufLengthDelimitedBytes(_ payloadBytes: Int) -> Int {
    1 + protobufVarintBytes(UInt64(payloadBytes)) + payloadBytes
}

private func protobufVarintBytes(_ value: UInt64) -> Int {
    var remaining = value
    var count = 1
    while remaining >= 0x80 {
        remaining >>= 7
        count += 1
    }
    return count
}

private struct DeviceCursorRow: Decodable {
    let state: String; let resetGeneration: Int64; let acknowledgedSequence: Int64; let pendingSnapshotID: UUID?; let pendingBaseSequence: Int64?; let completedSnapshotID: UUID?; let completedSnapshotAckReceipt: String?; let completedSnapshotGeneration: Int64?; let completedSnapshotBaseSequence: Int64?
    enum CodingKeys: String, CodingKey {
        case state, resetGeneration = "reset_generation", acknowledgedSequence = "acknowledged_sequence"
        case pendingSnapshotID = "pending_snapshot_id", pendingBaseSequence = "pending_base_sequence"
        case completedSnapshotID = "completed_snapshot_id", completedSnapshotAckReceipt = "completed_snapshot_ack_receipt"
        case completedSnapshotGeneration = "completed_snapshot_generation", completedSnapshotBaseSequence = "completed_snapshot_base_sequence"
    }
}
private struct DeviceCursorAndReceiptRow: Decodable {
    let state: String
    let resetGeneration: Int64
    let acknowledgedSequence: Int64
    let pendingSnapshotID: UUID?
    let pendingBaseSequence: Int64?
    let completedSnapshotID: UUID?
    let completedSnapshotAckReceipt: String?
    let completedSnapshotGeneration: Int64?
    let completedSnapshotBaseSequence: Int64?
    let firstSequence: Int64?
    let lastSequence: Int64?

    var cursor: DeviceCursorRow {
        .init(
            state: state,
            resetGeneration: resetGeneration,
            acknowledgedSequence: acknowledgedSequence,
            pendingSnapshotID: pendingSnapshotID,
            pendingBaseSequence: pendingBaseSequence,
            completedSnapshotID: completedSnapshotID,
            completedSnapshotAckReceipt: completedSnapshotAckReceipt,
            completedSnapshotGeneration: completedSnapshotGeneration,
            completedSnapshotBaseSequence: completedSnapshotBaseSequence
        )
    }

    enum CodingKeys: String, CodingKey {
        case state
        case resetGeneration = "reset_generation"
        case acknowledgedSequence = "acknowledged_sequence"
        case pendingSnapshotID = "pending_snapshot_id"
        case pendingBaseSequence = "pending_base_sequence"
        case completedSnapshotID = "completed_snapshot_id"
        case completedSnapshotAckReceipt = "completed_snapshot_ack_receipt"
        case completedSnapshotGeneration = "completed_snapshot_generation"
        case completedSnapshotBaseSequence = "completed_snapshot_base_sequence"
        case firstSequence = "first_sequence"
        case lastSequence = "last_sequence"
    }
}
private struct ActiveDeviceRow: Decodable {
    let isActive: Bool
    enum CodingKeys: String, CodingKey { case isActive = "is_active" }
}
private struct SyncLogRow: Decodable {
    let sequence: Int64; let sourceEventID: UUID; let projectionKind: String; let payload: Data
    enum CodingKeys: String, CodingKey { case sequence = "user_sync_sequence", sourceEventID = "source_event_id", projectionKind = "projection_kind", payload }
}
private struct SnapshotMetadataRow: Decodable {
    let expiresAt: Date
    enum CodingKeys: String, CodingKey { case expiresAt = "expires_at" }
}
private struct SnapshotManifestRow: Decodable {
    let baseSequence: Int64
    let rootDigest: String
    let schemaVersion: Int32
    let capabilityProfile: String
    let pageCount: Int32
    let itemCount: Int64
    let totalBytes: Int64
    let nextSyncToken: String
    let receipt: String
    let expiresAt: Date
    enum CodingKeys: String, CodingKey {
        case baseSequence = "base_user_sync_sequence"
        case rootDigest = "root_digest"
        case schemaVersion = "schema_version"
        case capabilityProfile = "capability_profile"
        case pageCount = "page_count"
        case itemCount = "item_count"
        case totalBytes = "total_bytes"
        case nextSyncToken = "next_sync_token"
        case receipt = "snapshot_receipt"
        case expiresAt = "expires_at"
    }
}
private struct SnapshotPageRow: Decodable {
    let firstProjectionKind: String
    let firstEntityKey: String
    let lastProjectionKind: String
    let lastEntityKey: String
    let itemCount: Int32
    let digest: String
    let payload: Data
    enum CodingKeys: String, CodingKey {
        case firstProjectionKind = "first_projection_kind"
        case firstEntityKey = "first_entity_key"
        case lastProjectionKind = "last_projection_kind"
        case lastEntityKey = "last_entity_key"
        case itemCount = "item_count"
        case digest = "page_digest"
        case payload
    }
}
private struct SnapshotIDRow: Decodable { let snapshotID: UUID; enum CodingKeys: String, CodingKey { case snapshotID = "snapshot_id" } }

private func uuid<Tag>(_ identifier: Identifier<Tag>) throws -> UUID where Tag: IdentifierTag {
    guard let value = UUID(uuidString: identifier.rawValue) else { throw RoomWriteStoreError.corruptPersistenceState }
    return value
}
private func signed(_ value: UInt64) throws -> Int64 {
    guard value <= UInt64(Int64.max) else { throw RoomWriteStoreError.corruptPersistenceState }
    return Int64(value)
}
private func unsigned(_ value: Int64) throws -> UInt64 {
    guard value >= 0 else { throw RoomWriteStoreError.corruptPersistenceState }
    return UInt64(value)
}
