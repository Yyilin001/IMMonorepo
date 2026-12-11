import Foundation
import GRDB
import IMCore

/// 本地同步存储。
///
/// 本地数据库是权威的设备端投影，它在单个 SQLite 事务内增量应用同步记录。
public actor GRDBLocalSyncStore: LocalSyncStore, LocalGroupEventStore, ClientProfileProjectionStore {
    /// 全部本地命令仓储共用的 actor 级连接池。
    ///
    /// 扩展方法保持 actor 边界，同时让各个持久化队列各自位于独立源文件中。
    public nonisolated let operationGate = SyncOperationGate()
    var commandTimeAnchor: ServerTimeAnchor?
    public func useCommandTimeAnchor(_ anchor: ServerTimeAnchor) { commandTimeAnchor = anchor }

    nonisolated let databasePool: DatabasePool
    let projectionChangeHub = ProjectionChangeHub()
    /// 搜索使用刻意独立可写的派生数据库。
    ///
    /// 这样可以避免全文检索维护与 `databasePool` 中的权威同步投影写入相互争用。
    public nonisolated let messageSearch: MessageSearchService
    let messageSearchDatabasePool: DatabasePool?
    let databaseURL: URL
    let messageSearchDatabaseURL: URL

    init(databaseURL: URL, installationBinding: LocalInstallationBinding, userID: UserID? = nil, storageScope: AccountStorageScope? = nil) throws {
        self.databaseURL = databaseURL
        let directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try LocalBackupExclusion.apply(to: directory)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            try db.execute(sql: "PRAGMA busy_timeout = 5000")
            db.add(function: Self.contactSearchUnigramsFunction)
            db.add(function: Self.contactSearchBigramsFunction)
        }
        databasePool = try DatabasePool(path: databaseURL.path, configuration: configuration)
        messageSearchDatabaseURL = LocalDatabaseArtifacts(primary: databaseURL).search
        var openedSearchPool: DatabasePool?
        do {
            try databasePool.write { db in try db.execute(sql: "PRAGMA journal_mode = WAL") }
            try Self.migrator.migrate(databasePool)
            try databasePool.read {
                try Self.validateCurrentResourceSchema($0)
                try Self.validateCurrentAccountRoomHeadSchema($0)
            }
            try databasePool.write { db in
                try Self.establishInstallationBinding(installationBinding, userID: userID, db: db)
            }
            let searchPool = try Self.openSearchDatabase(url: messageSearchDatabaseURL, primary: databasePool, configuration: configuration)
            openedSearchPool = searchPool
            try Self.applyBackupExclusion(databaseURL: databaseURL)
            try Self.applyBackupExclusion(databaseURL: messageSearchDatabaseURL)
            messageSearchDatabasePool = searchPool
            messageSearch = try MessageSearchService(primary: databasePool, search: searchPool, writable: true, scope: storageScope)
            let hub = projectionChangeHub
            try databasePool.write { db in
                db.add(transactionObserver: ProjectionTransactionObserver(hub: hub), extent: .databaseLifetime)
                db.add(transactionObserver: SearchCommitObserver(path: databaseURL.path), extent: .databaseLifetime)
            }
        } catch {
            // Bootstrap may erase an untrusted installation after this throws.
            // Explicitly close both handles before allowing that fallback.
            try openedSearchPool?.close()
            try databasePool.close()
            throw error
        }
    }

    /// Opens only an existing, previously bound database. No migration, repair,
    /// search indexing, directory creation, binding write or presentation lease restoration.
    init(localReadOnlyDatabaseURL databaseURL: URL, installationBinding: LocalInstallationBinding, userID: UserID, storageScope: AccountStorageScope? = nil) throws {
        self.databaseURL = databaseURL
        messageSearchDatabaseURL = LocalDatabaseArtifacts(primary: databaseURL).search
        var configuration = Configuration()
        configuration.readonly = true
        let primary = try DatabasePool(path: databaseURL.path, configuration: configuration)
        do {
            try primary.read { db in
                guard let row = try Row.fetchOne(db, sql: "SELECT binding, user_id FROM local_installation WHERE singleton = 1"),
                      (row["binding"] as String) == installationBinding.value.uuidString,
                      (row["user_id"] as String?) == userID.rawValue else {
                    throw OfflineReadBootstrapError.installationBindingMismatch
                }
                try Self.validateCurrentResourceSchema(db)
                try Self.validateCurrentAccountRoomHeadSchema(db)
            }
            // 离线授权只打开就绪且版本和代次匹配的派生库；缺失或损坏时仍可读取账号消息。
            var search: DatabasePool?
            if try primary.read({ try Self.readMessageSearchIndexState(db: $0) == .ready }),
               FileManager.default.fileExists(atPath: messageSearchDatabaseURL.path),
               let existing = try? DatabasePool(path: messageSearchDatabaseURL.path, configuration: configuration) {
                let generation = try primary.read { try Self.messageSearchIndexGeneration(db: $0) }
                if (try? existing.read { try Self.searchPublicationMatches($0, generation: generation) }) == true {
                    search = existing
                } else { try existing.close() }
            }
            messageSearchDatabasePool = search
            databasePool = primary
            messageSearch = try MessageSearchService(primary: primary, search: search, writable: false, scope: storageScope)
        } catch { try? primary.close(); throw error }
    }

    /// 析构时结束变更订阅。
    ///
    /// 该过程发生在 actor 隔离且不在主线程上。GRDB 关闭会排空当前访问并拒绝后续访问，
    /// 包括仍持有该存储的滞后工作；任何错误都必须阻止调用方删除数据库文件。
    deinit { projectionChangeHub.finish() }

    public func close() async throws {
        await messageSearch.close()
        try databasePool.close()
        projectionChangeHub.finish()
        try messageSearchDatabasePool?.close()
    }

    /// 在数据库重新打开后重申并校验「仅本机、不参与设备备份」策略。
    ///
    /// 受管目录、SQLite 文件、WAL 与 SHM 都被排除在设备备份之外，
    /// 因此备份无法恢复出尚未发送的 命令。
    ///
    /// - Throws: 备份排除属性设置或校验失败时抛出。
    public func refreshBackupExclusion() throws {
        try Self.applyBackupExclusion(databaseURL: databaseURL)
        try Self.applyBackupExclusion(databaseURL: messageSearchDatabaseURL)
    }

    private static func applyBackupExclusion(databaseURL: URL) throws {
        let directory = databaseURL.deletingLastPathComponent()
        try LocalBackupExclusion.apply(to: directory)
        for artifact in [databaseURL, URL(fileURLWithPath: databaseURL.path + "-wal"), URL(fileURLWithPath: databaseURL.path + "-shm")] where FileManager.default.fileExists(atPath: artifact.path) {
            try LocalBackupExclusion.apply(to: artifact)
        }
    }

    private static let contactSearchUnigramsFunction = DatabaseFunction(
        "contact_search_unigrams",
        argumentCount: 1,
        pure: true
    ) { values in
        guard let value = String.fromDatabaseValue(values[0]) else { return "" }
        return ContactSearchTokenizer().tokenize(value).unigrams.joined(separator: " ")
    }

    private static let contactSearchBigramsFunction = DatabaseFunction(
        "contact_search_bigrams",
        argumentCount: 1,
        pure: true
    ) { values in
        guard let value = String.fromDatabaseValue(values[0]) else { return "" }
        return ContactSearchTokenizer().tokenize(value).bigrams.joined(separator: " ")
    }

    public func boundAccountID() throws -> UserID? {
        try databasePool.read { db in
            try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton = 1").map(UserID.init)
        }
    }

    public nonisolated func boundInstallationBinding() async throws -> LocalInstallationBinding {
        try await databasePool.read { db in
            guard let value = try String.fetchOne(db, sql: "SELECT binding FROM local_installation WHERE singleton=1"), let id = UUID(uuidString:value) else {throw ClientLocalStorageError.installationBindingMismatch}
            return .init(value:id)
        }
    }

    public nonisolated func cursor() async throws -> LocalSyncCursor? {
        try await databasePool.read { db in try Self.readCursor(db) }
    }

    /// 持久化一次恢复意图，但不擦除当前投影库与任何发件箱。
    ///
    /// - Throws: 数据库写入失败时抛出。
    public func requestSnapshotRebuild() async throws {
        try await databasePool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO sync_rebuild_requests (singleton) VALUES (1)")
        }
    }

    public nonisolated func requiresSnapshotRebuild() async throws -> Bool {
        try await databasePool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sync_rebuild_requests)") == true
        }
    }

    public func discardSyncCapabilities(generation: UInt64) async throws {
        try await databasePool.write { db in
            guard let cursor = try Self.readCursor(db), cursor.state == .ready else {
                throw ClientSyncError.resetPending
            }
            guard cursor.generation == generation else {
                throw ClientSyncError.generationMismatch
            }
            try Self.writeCursor(try .init(
                state: .ready,
                generation: generation,
                appliedSequence: cursor.appliedSequence,
                serverAcknowledgedSequence: cursor.serverAcknowledgedSequence,
                syncToken: nil,
                pendingAcknowledgementReceipt: nil,
                pendingAcknowledgementSequence: nil,
                pendingReset: nil
            ), db: db)
        }
    }

    static func requireProjectionWritesUnfenced(db: Database) throws {
        let prepared = try Bool.fetchOne(
            db,
            sql: "SELECT activation_prepared FROM snapshot_import LIMIT 1"
        ) ?? false
        guard !prepared else { throw ClientSyncError.resetPending }
    }

    /// 快照分页写入的目标表路由。
    ///
    /// 显式路由让每个快照分页都走普通 DML，从而避免 schema 重写与 schema 锁失效，
    /// 使实时投影在可续传导入期间始终可读。
    enum ProjectionTableTarget {
        case live
        case snapshotShadow

        func table(_ liveName: String) -> String {
            switch self {
            case .live: liveName
            case .snapshotShadow: GRDBLocalSyncStore.snapshotShadowTable(for: liveName)
            }
        }
    }

    /// 把无符号整数转换为本地可持久化的有符号整数。
    ///
    /// PostgreSQL 的 `BIGINT` 与 SQLite 的 `INTEGER` 都是有符号类型；
    /// 更宽的协议 `uint64` 域止步于传输边界，任何取值在进入本地持久化状态之前都必须通过失败关闭。
    ///
    /// - Parameter value: 待转换的无符号整数。
    /// - Returns: 对应的有符号整数。
    /// - Throws: 超出 `Int64` 表示范围时抛出
    ///   ``ClientProjectionError/invalidMessagePayload``。
    static func storageInteger(_ value: UInt64) throws -> Int64 {
        guard let result = Int64(exactly: value) else {
            throw ClientSyncError.storageRangeExceeded
        }
        return result
    }

    /// Decode the actual SQLite integer storage class before converting it.
    /// Signed values are retained so each caller can apply its domain checks.
    static func storageInteger(_ row: Row, column: String) throws -> Int64 {
        let value: DatabaseValue = row[column]
        guard case .int64(let integer) = value.storage else {
            throw ClientSyncError.storageRangeExceeded
        }
        return integer
    }

    static func storageUnsigned(_ row: Row, column: String) throws -> UInt64 {
        try storageUnsigned(storageInteger(row, column: column))
    }

    static func storageUnsigned(_ value: Int64) throws -> UInt64 {
        guard value >= 0 else { throw ClientSyncError.storageRangeExceeded }
        return UInt64(value)
    }

    static func projectionStorageUnsigned(_ row: Row, column: String) throws -> UInt64 {
        let value: DatabaseValue = row[column]
        guard case .int64(let integer) = value.storage else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return try projectionStorageUnsigned(integer)
    }

    static func projectionStorageUnsigned(_ value: Int64) throws -> UInt64 {
        guard let result = UInt64(exactly: value) else { throw ClientProjectionError.invalidMessagePayload }
        return result
    }

    static func effectInteger(_ row: Row, _ column: String) throws -> Int64 {
        let value: DatabaseValue = row[column]
        guard case .int64(let integer) = value.storage, integer > 0 else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return integer
    }

    static func optionalEffectInteger(_ row: Row, _ column: String) throws -> Int64? {
        let value: DatabaseValue = row[column]
        return try value.isNull ? nil : effectInteger(row, column)
    }

    private static func establishInstallationBinding(_ binding: LocalInstallationBinding, userID: UserID?, db: Database) throws {
        if let row = try Row.fetchOne(db, sql: "SELECT binding, user_id FROM local_installation WHERE singleton = 1") {
            let stored: String = row["binding"]
            let storedUserID: String? = row["user_id"]
            guard stored == binding.value.uuidString,
                  userID == nil || storedUserID == nil || storedUserID == userID?.rawValue
            else { throw ClientLocalStorageError.installationBindingMismatch }
            if storedUserID == nil, let userID {
                try db.execute(sql: "UPDATE local_installation SET user_id = ? WHERE singleton = 1", arguments: [userID.rawValue])
            }
            return
        }
        try db.execute(sql: "INSERT INTO local_installation (singleton, binding, user_id) VALUES (1, ?, ?)", arguments: [binding.value.uuidString, userID?.rawValue])
    }

    static func readCursor(_ db: Database) throws -> LocalSyncCursor? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM sync_cursor WHERE singleton = 1") else { return nil }
        let state = try LocalSyncCursor.State(rawValue: row["state"] as String).unwrap(or: ClientSyncError.generationMismatch)
        let generation = try storedCursorSequence(row["generation"])
        let applied = try storedCursorSequence(row["applied_sequence"])
        let acknowledged = try storedCursorSequence(row["server_acknowledged_sequence"])
        let token = try (row["sync_token"] as String?).map(SyncToken.init)
        let pendingReceipt = try (row["pending_ack_receipt"] as String?).map(SyncReceipt.init)
        let pendingValue: DatabaseValue = row["pending_ack_sequence"]
        let pendingSequence = try pendingValue.isNull ? nil : storedCursorSequence(pendingValue)
        if state == .ready {
            return try .init(
                state: state,
                generation: generation,
                appliedSequence: applied,
                serverAcknowledgedSequence: acknowledged,
                syncToken: token,
                pendingAcknowledgementReceipt: pendingReceipt,
                pendingAcknowledgementSequence: pendingSequence,
                pendingReset: nil
            )
        }
        guard let snapshotRaw: String = row["pending_snapshot_id"],
              !(row["pending_base_sequence"] as DatabaseValue).isNull,
              let expires: Double = row["pending_expires_at"]
        else { throw ClientSyncError.resetFenceMismatch }
        return try .init(
            state: state,
            generation: generation,
            appliedSequence: applied,
            serverAcknowledgedSequence: acknowledged,
            syncToken: token,
            pendingAcknowledgementReceipt: nil,
            pendingAcknowledgementSequence: nil,
            pendingReset: .init(snapshotID: .init(snapshotRaw), generation: generation, baseSequence: try storedCursorSequence(row["pending_base_sequence"]), expiresAt: Date(timeIntervalSince1970: expires))
        )
    }

    private static func storedCursorSequence(_ value: DatabaseValue) throws -> UInt64 {
        guard case .int64(let stored) = value.storage else { throw ClientSyncError.storageRangeExceeded }
        return try storageUnsigned(stored)
    }

    static func writeCursor(_ cursor: LocalSyncCursor, db: Database) throws {
        let reset = cursor.pendingReset
        try db.execute(
            sql: """
            INSERT INTO sync_cursor
                (singleton, state, generation, applied_sequence, server_acknowledged_sequence,
                 sync_token, pending_ack_receipt, pending_ack_sequence,
                 pending_snapshot_id, pending_base_sequence, pending_expires_at)
            VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(singleton) DO UPDATE SET state = excluded.state, generation = excluded.generation,
                applied_sequence = excluded.applied_sequence, server_acknowledged_sequence = excluded.server_acknowledged_sequence,
                sync_token = excluded.sync_token, pending_ack_receipt = excluded.pending_ack_receipt,
                pending_ack_sequence = excluded.pending_ack_sequence,
                pending_snapshot_id = excluded.pending_snapshot_id, pending_base_sequence = excluded.pending_base_sequence,
                pending_expires_at = excluded.pending_expires_at
            """,
            arguments: [cursor.state.rawValue, try storageInteger(cursor.generation), try storageInteger(cursor.appliedSequence), try storageInteger(cursor.serverAcknowledgedSequence), cursor.syncToken?.rawValue, cursor.pendingAcknowledgementReceipt?.rawValue, try cursor.pendingAcknowledgementSequence.map(storageInteger), reset?.snapshotID.rawValue, try reset.map { try storageInteger($0.baseSequence) }, reset?.expiresAt.timeIntervalSince1970]
        )
    }

    private static let migrator: DatabaseMigrator = {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("createCurrentSchema") { db in
            try db.execute(sql: currentSchemaSQL)
            try db.execute(sql: operationWorkSchemaSQL)
            try db.execute(sql: profileIntentSchemaSQL)
            try db.execute(sql: personalPreferenceIntentSchemaSQL)
            try db.execute(sql: nameOperationSchemaSQL)
            try db.execute(sql: readReceiptWorkSchemaSQL)
            try db.execute(sql: messageMutationWorkSchemaSQL)
            try db.execute(sql: socialOperationWorkSchemaSQL)
            try db.execute(sql: socialProposalSchemaSQL)
            try db.execute(sql: accountPreferenceWorkSchemaSQL)
            try db.execute(sql: accountPreferenceDraftSchemaSQL)
            try db.execute(sql: accountPreferenceAuthorityCacheSchemaSQL)
            try db.execute(sql: messageSendWorkSchemaSQL)
            try db.execute(sql: forwardPlanWorkSchemaSQL)
            try db.execute(sql: memberAdministrationWorkSchemaSQL)
            try db.execute(sql: membershipWorkSchemaSQL)
            try db.execute(sql: invitationWorkSchemaSQL)
            try db.execute(sql: groupCapabilityWorkSchemaSQL)
            try db.execute(sql: groupCreationWorkSchemaSQL)
            try db.execute(sql: directRoomWorkSchemaSQL)
            try db.execute(sql: messageModerationWorkSchemaSQL)
            for statement in resourceSchemaStatements { try db.execute(sql: statement) }
            try db.execute(sql: groupAvatarInvalidationSchemaSQL)
            try db.execute(sql: groupAvatarIntentsSchemaSQL)
            try db.execute(sql: groupNicknameInvalidationSchemaSQL)
            try db.execute(sql: localDirectMessagesSchemaSQL)
            try db.execute(sql: localProfileDisplaySchemaSQL)
            try db.execute(sql: favoriteSchemaSQL)
            try db.execute(sql: """
                CREATE TABLE local_avatar_thumbnails (
                    media_id TEXT PRIMARY KEY, image BLOB NOT NULL, saved_at REAL NOT NULL
                );
                CREATE TABLE local_group_avatar_display (
                    room_id TEXT PRIMARY KEY, revision INTEGER NOT NULL, media_id TEXT NOT NULL
                );
                CREATE TABLE room_event_gaps (
                    room_id TEXT NOT NULL,
                    start_seq INTEGER NOT NULL CHECK (start_seq > 0),
                    end_seq INTEGER NOT NULL CHECK (end_seq >= start_seq),
                    PRIMARY KEY (room_id, start_seq)
                );
                CREATE INDEX room_event_gaps_room_end_idx
                    ON room_event_gaps (room_id, end_seq DESC);
                CREATE TABLE room_event_tail_cursors (
                    room_id TEXT PRIMARY KEY,
                    tail_applied_room_sequence INTEGER NOT NULL CHECK (tail_applied_room_sequence >= 0),
                    updated_at REAL NOT NULL
                );
                """)
        }
        migrator.registerMigration("addLocalVideoMetadata") { db in
            try db.execute(sql: localVideoMetadataMigrationSQL)
        }
        return migrator
    }()

    static let searchDatabaseSchema = """
            CREATE TABLE search_documents (
                message_id TEXT PRIMARY KEY,
                message_revision INTEGER NOT NULL CHECK (message_revision > 0),
                generation INTEGER NOT NULL CHECK (generation > 0),
                room_id TEXT NOT NULL,
                room_sequence INTEGER NOT NULL CHECK (room_sequence > 0),
                sender_user_id TEXT NOT NULL,
                indexed_commit INTEGER NOT NULL CHECK (indexed_commit > 0),
                job_id TEXT,
                media_presentations TEXT NOT NULL,
                server_created_at REAL NOT NULL
            );
            CREATE INDEX search_documents_room_order_idx
                ON search_documents (room_id, room_sequence DESC, message_id DESC);
            CREATE INDEX search_documents_global_order_idx
                ON search_documents (server_created_at DESC, message_id DESC);
            CREATE INDEX search_documents_sender_order_idx
                ON search_documents (sender_user_id, server_created_at DESC, message_id DESC);
            CREATE TABLE search_publication (
                singleton INTEGER PRIMARY KEY CHECK (singleton=1),
                generation INTEGER NOT NULL CHECK (generation>0),
                commit_sequence INTEGER NOT NULL CHECK (typeof(commit_sequence)='integer' AND commit_sequence>=0)
            );
            INSERT INTO search_publication VALUES (1,1,0);
            \(messageFTSSchema);
        """

    static let messageSearchMigrator: DatabaseMigrator = {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("createCurrentMessageSearchSchema") { db in
            try db.execute(sql: searchDatabaseSchema)
        }
        return migrator
    }()
}

private extension Optional where Wrapped == LocalSyncCursor.State {
    func unwrap(or error: @autoclosure () -> Error) throws -> Wrapped {
        guard let self else { throw error() }
        return self
    }
}
