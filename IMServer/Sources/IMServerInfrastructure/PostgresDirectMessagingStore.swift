import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit

/// 私聊房间与陌生人偏好的 PostgreSQL 边界。
///
/// 以用户对为范围的咨询锁使「尚不存在私聊对」的场景可串行化：
/// 两个调用方并发发起同一会话时，不会凭空产生一个无人引用的孤立房间。
public struct PostgresDirectMessagingStore: Sendable {
    private let database: any Database
    private let identityReader: any DirectRoomIdentityReading
    private let projectionDelivery: any UserShardProjectionDelivering
    private let wakePublisher: any UserSyncWakePublishing

    /// 组合数据库与当前用户分片投影投递器。
    ///
    /// - Parameters:
    ///   - database: 存放私聊房间、操作记录与偏好设置的数据库。
    ///   - projectionDelivery: 用于把控制面投影投递到当前用户分片的实现。
    ///   - wakePublisher: 事务提交后的个人同步唤醒发布器。
    public init(
        database: any Database,
        identityReader: any DirectRoomIdentityReading,
        projectionDelivery: any UserShardProjectionDelivering,
        wakePublisher: any UserSyncWakePublishing = UserSyncWakeBroadcaster.shared
    ) {
        self.database = database
        self.identityReader = identityReader
        self.projectionDelivery = projectionDelivery
        self.wakePublisher = wakePublisher
    }

    /// 打开或复用一对用户的私聊房间。
    ///
    /// 操作标识按发起者维度串行化，先取出锁再比对目标，使并发重试能看到已提交的房间与时间戳；
    /// 随后按用户对加锁、校验或创建房间，并把创建结果写入操作记录。
    ///
    /// - Parameters:
    ///   - command: 打开私聊房间命令。
    ///   - capacityProfile: 本次命令使用的容量档位。
    ///   - roomShardID: 创建时选定的房间归属分片。
    ///   - roomID: 预分配的房间标识。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 打开结果。
    /// - Throws: 标识非法、操作标识与目标不一致、准入不足或持久化失败时抛出。
    func applyOpen(command: OpenDirectRoomCommand, capacityProfile: CapacityProfile,
                   roomShardID: String, roomID: RoomID, identitySnapshot: DirectRoomIdentitySnapshot, transaction: any Database, now: Date) async throws -> OpenDirectRoomOutcome {
            guard let sql = transaction as? any SQLDatabase else { throw DirectMessagingStoreError.corruptPersistenceState }
            let actorID = try persistenceUUID(command.actorUserID, invalid: DirectMessagingStoreError.corruptPersistenceState)
            let targetID = try persistenceUUID(command.targetUserID, invalid: DirectMessagingStoreError.corruptPersistenceState)
            let operationID = try persistenceUUID(command.operationID, invalid: DirectMessagingStoreError.corruptPersistenceState)
            // 操作只限定于操作者，与目标关系无关。取得关系锁前先串行化查询，
            // 使并发重试能够看到已提交的房间和时间戳。
            let operationLockKey = "direct-room-operation:" + actorID.uuidString.lowercased() + ":" + operationID.uuidString.lowercased()
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: operationLockKey), 0))").run()

            guard postgresTimestampCanEncode(now) else { throw DirectMessagingStoreError.corruptPersistenceState }
            let pair = directPair(actorID, targetID)
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: pair.lockKey), 0))").run()
            guard identitySnapshot.actorUserID == command.actorUserID, identitySnapshot.targetUserID == command.targetUserID else {
                throw DirectMessagingStoreError.corruptPersistenceState
            }
            guard identitySnapshot.actorIsActive, identitySnapshot.targetIsActive else { return .unavailable }
            if let existingPair = try await sql.raw("SELECT pair.room_id, pair.created_at, room.capacity_profile_id FROM im.direct_room_pairs AS pair INNER JOIN im.rooms AS room ON room.room_id = pair.room_id WHERE pair.lower_user_id = \(bind: pair.lower) AND pair.higher_user_id = \(bind: pair.higher) FOR SHARE OF room").first(decoding: DirectPairRow.self) {
                // 私聊关系在全局唯一，其房间保留创建时选定的不可变容量配置。
                // 不能返回当前部署随后无法写入的房间；调用方可在新的部署配置
                // 恢复预期容量配置后重试。
                guard existingPair.capacityProfileID == capacityProfile.id else {
                    return .unavailable
                }
                guard postgresTimestampCanEncode(existingPair.createdAt) else { throw DirectMessagingStoreError.corruptPersistenceState }
                return .opened(try existingPair.directRoom(actor: command.actorUserID, target: command.targetUserID))
            }

            let createdRoomID = try persistenceUUID(roomID, invalid: DirectMessagingStoreError.corruptPersistenceState)
            guard let profile = identitySnapshot.targetProfile, profile.userID == command.targetUserID,
                  let revision = identitySnapshot.targetRevision, let storedRevision = Int64(exactly: revision),
                  let updatedAt = identitySnapshot.targetUpdatedAt, postgresTimestampCanEncode(updatedAt) else {
                throw DirectMessagingStoreError.corruptPersistenceState
            }
            let targetProfile = DirectPublicProfileRow(userID: targetID, publicHandle: profile.handle.rawValue,
                displayName: profile.displayName, accountKind: profile.accountKind.rawValue, revision: storedRevision, updatedAt: updatedAt)
            try await sql.raw("INSERT INTO im.rooms (room_id, room_kind, room_shard_id, room_sequence, membership_revision, capacity_profile_id, created_at) VALUES (\(bind: createdRoomID), 'direct', \(bind: roomShardID), 0, 1, \(bind: capacityProfile.id), \(bind: now))").run()
            // 打开房间时会立即向操作者投影目标的资料。将该生产端事实与关系一同
            // 持久化，后续发送便无须扫描已压缩和未压缩的同步历史重新发现它。
            // 投影与标记共用此事务，因此两者不会单独存活。
            try await sql.raw("""
                INSERT INTO im.direct_room_pairs
                    (lower_user_id, higher_user_id, room_id, created_at,
                     lower_profile_visible_to_higher, higher_profile_visible_to_lower)
                VALUES
                    (\(bind: pair.lower), \(bind: pair.higher), \(bind: createdRoomID), \(bind: now),
                     \(bind: actorID == pair.higher), \(bind: actorID == pair.lower))
                """).run()
            // Structural rows for the co-located SQL preflight only. Split
            // sends still require their current control authorization grants;
            // these zero defaults are never copied policy authority.
            try await sql.raw("INSERT INTO im.user_direct_send_policy_versions (user_id) VALUES (\(bind: actorID)), (\(bind: targetID)) ON CONFLICT (user_id) DO NOTHING").run()
            try await sql.raw("INSERT INTO im.room_memberships (room_id, user_id, role, joined_revision) VALUES (\(bind: createdRoomID), \(bind: actorID), 'member', 1), (\(bind: createdRoomID), \(bind: targetID), 'member', 1)").run()
            // 私聊房间的 room_sequence 从零开始，因此首个事件出现前此调用无效果。
            // 保留该调用，使双方成员遵循与其他加入路径相同的水位规则。
            try await initializeNewRoomReadWatermarks(
                roomID: createdRoomID, now: now, sql: sql
            )
            try await sql.raw("INSERT INTO im.room_admission (room_id, eligible_member_count) VALUES (\(bind: createdRoomID), 2)").run()
            try await appendDirectRoomProfileProjection(recipientID: actorID, roomID: createdRoomID, profile: targetProfile, sourceEventID: operationID, createdAt: now, sql: sql)
            return .opened(.init(roomID:roomID,actorUserID:command.actorUserID,targetUserID:command.targetUserID,createdAt:now))
    }

    /// 设置被添加好友权限。
    ///
    /// - Parameters:
    ///   - command: 权限变更命令。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 变更结果。
    /// - Throws: 持久化失败时抛出。
    package func setUserAddPermission(command: SetUserAddPermissionCommand, revision: UInt64 = 1, now: Date) async throws -> SetUserAddPermissionOutcome {
        let (outcome, syncSequence) = try await database.transaction { transaction in
            try await applyUserAddPermissionWithSequence(command: command, revision: revision, transaction: transaction, now: now)
        }
        await wakePublisher.notifyCommitted(userID: command.actorUserID, highWatermark: syncSequence)
        return outcome
    }

    func applyUserAddPermission(command:SetUserAddPermissionCommand,revision:UInt64=1,transaction:any Database,now:Date) async throws -> SetUserAddPermissionOutcome {
        try await applyUserAddPermissionWithSequence(command: command, revision: revision, transaction: transaction, now: now).outcome
    }

    func applyUserAddPermissionWithSequence(command:SetUserAddPermissionCommand,revision:UInt64=1,transaction:any Database,now:Date) async throws -> (outcome: SetUserAddPermissionOutcome, syncSequence: UInt64) {
            guard let sql = transaction as? any SQLDatabase,
                  revision > 0, Int64(exactly: revision) != nil else { throw DirectMessagingStoreError.corruptPersistenceState }
            let actorID = try persistenceUUID(command.actorUserID, invalid: DirectMessagingStoreError.corruptPersistenceState)
            let operationID = try persistenceUUID(command.operationID, invalid: DirectMessagingStoreError.corruptPersistenceState)
            let requested = command.permission == .allow
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: userAddPreferenceLockKey(actorID)), 0))").run()
            guard postgresTimestampCanEncode(now),
                  let updatedAtMs = try? gatewayMilliseconds(now) else { throw DirectMessagingStoreError.corruptPersistenceState }
            try await sql.raw("INSERT INTO im.user_add_preferences (user_id, allows_being_added, updated_at) VALUES (\(bind: actorID), \(bind: requested), \(bind: now)) ON CONFLICT (user_id) DO UPDATE SET allows_being_added = EXCLUDED.allows_being_added, updated_at = EXCLUDED.updated_at").run()
            guard let sequence = try await sql.raw("INSERT INTO im.user_sync_sequences (user_id, next_sequence) VALUES (\(bind: actorID), 1) ON CONFLICT (user_id) DO UPDATE SET next_sequence = im.user_sync_sequences.next_sequence + 1 WHERE im.user_sync_sequences.next_sequence < \(bind: Int64.max) RETURNING next_sequence").first(decoding: DirectSyncSequenceRow.self),
                  sequence.nextSequence > 0 else {
                throw DirectMessagingStoreError.corruptPersistenceState
            }
            var item = IMPersonalUserAddPermissionPayload()
            item.allowsBeingAdded = requested
            item.revision = revision
            item.updatedAtMs = updatedAtMs
            var wire = IMPersonalSyncPayload()
            wire.userAddPermission = item
            let payloadData = try wire.serializedDeterministicData()
            try await sql.raw("INSERT INTO im.user_sync_log (user_id, user_sync_sequence, source_event_id, projection_kind, payload, created_at) VALUES (\(bind: actorID), \(bind: sequence.nextSequence), \(bind: operationID), 'user_add_permission', \(bind: payloadData), \(bind: now))").run()
            return (.updated(permission: command.permission, updatedAt: now), UInt64(sequence.nextSequence))
    }

    private func appendDirectRoomProfileProjection(recipientID: UUID, roomID: UUID, profile: DirectPublicProfileRow, sourceEventID: UUID, createdAt: Date, sql: any SQLDatabase) async throws {
        guard profile.revision > 0,
              postgresTimestampCanEncode(profile.updatedAt),
              let accountKind = AccountKind(rawValue: profile.accountKind),
              let updatedAtMs = Int64(exactly: (profile.updatedAt.timeIntervalSince1970 * 1_000).rounded(.towardZero)),
              let roomCreated = try await sql.raw("SELECT floor(extract(epoch FROM created_at) * 1000)::bigint AS value FROM im.rooms WHERE room_id = \(bind: roomID)").first(decoding: DirectCreatedMilliseconds.self)
        else {
            throw DirectMessagingStoreError.corruptPersistenceState
        }
        var item = IMPersonalDirectRoomProfilePayload()
        item.roomID = roomID.wireBytes
        item.targetUserID = profile.userID.wireBytes
        item.publicHandle = profile.publicHandle
        item.displayName = profile.displayName
        item.accountKind = RealtimeWirePrimitivesCodec.encode(accountKind: accountKind)
        item.revision = UInt64(profile.revision)
        item.roomCreatedAtMs = roomCreated.value
        item.updatedAtMs = updatedAtMs
        var wire = IMPersonalSyncPayload()
        wire.directRoomProfile = item
        let payloadData = try wire.serializedDeterministicData()
        try await sql.raw("INSERT INTO im.user_state_event_outbox (user_id, source_event_id, projection_kind, payload, created_at, next_attempt_at, source_room_id) VALUES (\(bind: recipientID), \(bind: sourceEventID), 'direct_room_profile', \(bind: payloadData), \(bind: createdAt), \(bind: createdAt), \(bind: roomID))").run()
    }
}

private struct DirectPairRow: Decodable {
    let roomID: UUID; let createdAt: Date; let capacityProfileID: String
    enum CodingKeys: String, CodingKey { case roomID = "room_id", createdAt = "created_at", capacityProfileID = "capacity_profile_id" }
    func directRoom(actor: UserID, target: UserID) throws -> DirectRoom { .init(roomID: try .init(roomID.uuidString), actorUserID: actor, targetUserID: target, createdAt: createdAt) }
}
private func userAddPreferenceLockKey(_ userID: UUID) -> String { "user-add-preference:\(userID.uuidString.lowercased())" }
private struct DirectPublicProfileRow: Decodable {
    let userID: UUID
    let publicHandle: String
    let displayName: String
    let accountKind: String
    let revision: Int64
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case publicHandle = "public_handle"
        case displayName = "display_name"
        case accountKind = "account_kind"
        case revision
        case updatedAt = "updated_at"
    }
}
private struct DirectSyncSequenceRow: Decodable { let nextSequence: Int64; enum CodingKeys: String, CodingKey { case nextSequence = "next_sequence" } }

private func directPair(_ lhs: UUID, _ rhs: UUID) -> (lower: UUID, higher: UUID, lockKey: String) { let left = lhs.uuidString.lowercased(); let right = rhs.uuidString.lowercased(); return left < right ? (lhs, rhs, "\(left)|\(right)") : (rhs, lhs, "\(right)|\(left)") }

extension PostgresDirectMessagingStore {
    /// The proof and room facts commit in one owner transaction. Recovery never
    /// mistakes the current pair or current permission for the original outcome.
    public func submitDirectRoomOperation(_ command: DirectRoomOperationCommand,
        roomID: RoomID, roomShardID: String, capacityProfile: CapacityProfile,
        now: Date) async throws -> DirectRoomOperationResult {
        let identity = try command.identity; let fingerprint = try command.fingerprint
        let started = ContinuousClock.now
        guard let proofSQL = database as? any SQLDatabase else { throw DirectMessagingStoreError.corruptPersistenceState }
        if let prior = try await directProof(identity, sql: proofSQL) {
            return prior.fingerprint == fingerprint ? .receipt(prior) : .fingerprintConflict
        }
        return try await withPostgresTransactionRetry(database: database) { tx in
            guard let sql = tx as? any SQLDatabase else { throw DirectMessagingStoreError.corruptPersistenceState }
            try await directProofLock(identity, sql: sql)
            if let receipt = try await directProof(identity, sql: sql) {
                return receipt.identity == identity && receipt.fingerprint == fingerprint ? .receipt(receipt) : .fingerprintConflict
            }
            // Obtain the domain pair lock before the deadline check. Waiting for
            // another pair operation does not extend the user's confirmation.
            let pair = try directPair(command.actorUserID.requireUUID(), try command.targetUserID.requireUUID())
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: pair.lockKey),0))").run()
            // Read the current authority only after both owner locks are held.
            // The reader runs one plain control query; it never holds a control
            // transaction across an owner call. Every transaction retry reads
            // afresh, and its waiting time remains in the original deadline.
            let snapshot = try await identityReader.read(actorUserID: command.actorUserID, targetUserID: command.targetUserID)
            guard snapshot.actorUserID == command.actorUserID, snapshot.targetUserID == command.targetUserID else {
                throw DirectMessagingStoreError.corruptPersistenceState
            }
            let elapsed = started.duration(to: .now).components
            let current = now.addingTimeInterval(Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            let ms = try directProofMilliseconds(current)
            let normalized = Date(timeIntervalSince1970: Double(ms) / 1000)
            let outcome: DirectRoomOperationTerminalOutcome
            if command.firstSubmissionDeadlineMilliseconds <= ms { outcome = .rejected(.firstSubmissionExpired) }
            else if command.firstSubmissionDeadlineMilliseconds - ms > 600_000 { outcome = .rejected(.invalidDeadline) }
            else if !snapshot.actorIsActive || !snapshot.targetIsActive { outcome = .rejected(.permissionDenied) }
            else {
                let domain = try OpenDirectRoomCommand(actorUserID: command.actorUserID,
                    operationID: command.operationID, targetUserID: command.targetUserID)
                switch try await applyOpen(command: domain, capacityProfile: capacityProfile,
                    roomShardID: roomShardID, roomID: roomID, identitySnapshot: snapshot, transaction: tx, now: normalized) {
                case .opened(let room), .idempotent(let room):
                    // Both projection and proof use the authority's room timestamp.
                    guard let authoritative = try await sql.raw("SELECT floor(extract(epoch FROM created_at)*1000)::bigint AS value FROM im.rooms WHERE room_id=\(bind: try room.roomID.requireUUID())").first(decoding:DirectCreatedMilliseconds.self),authoritative.value>0 else { throw DirectMessagingStoreError.corruptPersistenceState }
                    outcome = .opened(roomID: room.roomID, createdAtMilliseconds: UInt64(authoritative.value))
                case .unavailable:
                    // Capacity/admission outages are temporary, not a permanent
                    // denial of the original operation.
                    return .unresolved
                case .idempotencyConflict: throw DirectMessagingStoreError.corruptPersistenceState
                }
            }
            let receipt = try DirectRoomOperationReceipt(identity: identity, fingerprint: fingerprint,
                outcome: outcome, resolvedAtMilliseconds: ms)
            try await insertDirectProof(receipt, sql: sql)
            return .receipt(receipt)
        }
    }
    public func recoverDirectRoomOperation(_ request: DirectRoomOperationRecoveryRequest,
        now: Date) async throws -> DirectRoomOperationResult {
        try await database.transaction { tx in
            guard let sql = tx as? any SQLDatabase else { throw DirectMessagingStoreError.corruptPersistenceState }
            try await directProofLock(request.identity, sql: sql)
            if let receipt = try await directProof(request.identity, sql: sql) {
                return receipt.identity == request.identity && receipt.fingerprint == request.fingerprint ? .receipt(receipt) : .fingerprintConflict
            }
            guard request.action == .closeIfAbsent else { return .unresolved }
            let receipt = try DirectRoomOperationReceipt(identity: request.identity, fingerprint: request.fingerprint,
                outcome: .closed, resolvedAtMilliseconds: try directProofMilliseconds(now))
            try await insertDirectProof(receipt, sql: sql)
            return .receipt(receipt)
        }
    }
}
private struct DirectProofJSON: Decodable { let payload: String }
private func directProofLock(_ identity: OperationIdentity, sql: any SQLDatabase) async throws {
    let key = "direct-room-proof:" + identity.accountID.rawValue + ":" + identity.operation.rawOperationID
    try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: key),0))").run()
}
private func directProof(_ identity: OperationIdentity, sql: any SQLDatabase) async throws -> DirectRoomOperationReceipt? {
    guard let payload = try await PostgresOperationLedger.loadAccountReceiptJSON(domain: .directRoomOwner, actorUserID: try identity.accountID.requireUUID(), operationID: try (identity.operation.rawOperationID).requireUUID(), sql: sql) else { return nil }
    let receipt = try decodePersistenceJSON(DirectRoomOperationReceipt.self, from: payload)
    guard receipt.identity.accountID == identity.accountID,receipt.identity.operation.rawOperationID == identity.operation.rawOperationID else { throw DirectMessagingStoreError.corruptPersistenceState }
    return receipt
}
private func insertDirectProof(_ receipt: DirectRoomOperationReceipt, sql: any SQLDatabase) async throws {
    let json = try encodePersistenceJSON(receipt)
    try await PostgresOperationLedger.insertAccountReceipt(domain: .directRoomOwner, actorUserID: try receipt.identity.accountID.requireUUID(), operationID: try (receipt.identity.operation.rawOperationID).requireUUID(), payloadJSON: json, sql: sql)
}

private struct DirectCreatedMilliseconds: Decodable { let value: Int64 }

/// New proofs require a positive, database-representable clock. Historical
/// receipts are returned before this conversion and remain recoverable.
private func directProofMilliseconds(_ date: Date) throws -> UInt64 {
    guard postgresTimestampCanEncode(date),
          let signed = try? gatewayMilliseconds(date), signed > 0,
          let value = UInt64(exactly: signed)
    else { throw DirectMessagingStoreError.corruptPersistenceState }
    return value
}
