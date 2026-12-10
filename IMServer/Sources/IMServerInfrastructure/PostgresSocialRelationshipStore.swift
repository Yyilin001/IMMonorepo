import IMActorContracts
import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit

/// Social operation entrypoint. Policy mutations always execute through the bound Owner.
public struct PostgresSocialRelationshipStore: Sendable {
    private let persistence: PostgresSocialRelationshipPersistence
    private let policyOwners: any PolicyMutationExecuting

    package init(
        database: any Database,
        projectionDelivery: any UserShardProjectionDelivering,
        policyOwners: any PolicyMutationExecuting,
        wakePublisher: any UserSyncWakePublishing = UserSyncWakeBroadcaster.shared
    ) {
        persistence = .init(database: database, projectionDelivery: projectionDelivery, wakePublisher: wakePublisher)
        self.policyOwners = policyOwners
    }

    public func socialOperationSnapshot(actorUserID: UserID, targetUserID: UserID) async throws -> SocialOperationSnapshot {
        try await persistence.socialOperationSnapshot(actorUserID: actorUserID, targetUserID: targetUserID)
    }

    public func recoverSocialOperation(_ request: SocialOperationRecoveryRequest, now: Date) async throws -> SocialOperationRecoveryResult {
        try await persistence.recoverSocialOperation(request, now: now)
    }

    public func submitSocialOperation(_ command:SocialOperationCommand) async throws -> SocialOperationRecoveryResult {
        let result: SocialOperationRecoveryResult
        do {
            guard case .social(let value) = try await policyOwners.change(.social(command)) else {
                throw SocialRelationshipStoreError.corruptPersistenceState
            }
            result = value
        } catch PolicyAuthorizationLifecycleError.identityConflict { result = .fingerprintConflict }
        if case .receipt(let receipt)=result,case .applied=receipt.outcome {
            try await persistence.deliverProjection(users:[command.actorUserID,command.targetUserID],operationID:command.identity.operation.rawOperationID,kinds:["relationship","user_block"])
        }
        return result
    }
}

/// 好友关系与拉黑状态的 PostgreSQL 权威实现。
///
/// 同一用户对的所有变更都会获取与私聊房间创建相同的咨询锁，
/// 因此拉黑、关系跃迁与私聊准入观察到的是同一份有序状态，而不是一组尽力而为的读取结果。
package struct PostgresSocialRelationshipPersistence: Sendable {
    private let database: any Database
    private let projectionDelivery: any UserShardProjectionDelivering
    private let wakePublisher: any UserSyncWakePublishing

    /// 组合数据库与当前用户分片投影投递器。
    ///
    /// - Parameters:
    ///   - database: 存放关系、拉黑与偏好设置的数据库。
    ///   - projectionDelivery: 用于把控制面投影投递到当前用户分片的实现。
    ///   - wakePublisher: 事务提交后的个人同步唤醒发布器。
    package init(
        database: any Database,
        projectionDelivery: any UserShardProjectionDelivering,
        wakePublisher: any UserSyncWakePublishing = UserSyncWakeBroadcaster.shared
    ) {
        self.database = database
        self.projectionDelivery = projectionDelivery
        self.wakePublisher = wakePublisher
    }

    /// 应用一次关系变更。
    ///
    /// 调用方已在同一事务中完成幂等检查并持有用户对锁。事务内会确认发起者账号有效，
    /// 对请求与接受动作额外校验目标账号有效，检查双向拉黑；发起好友请求时还会读取目标的
    /// 被添加偏好，偏好被锁定后按同一顺序继续处理。
    ///
    /// - Parameters:
    ///   - command: 关系变更命令。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 关系变更结果。
    /// - Throws: 标识非法、时刻不可编码或连接不支持 SQL 时抛出
    ///   ``SocialRelationshipStoreError/corruptPersistenceState``；
    ///   发起者账号无效时抛出 ``SocialRelationshipStoreError/actorInactive``。
    private func applyRelationshipWithPairLocked(_ command:ChangeRelationshipCommand,transaction:any Database,now:Date) async throws -> RelationshipOutcome {
            guard let sql = transaction as? any SQLDatabase else { throw SocialRelationshipStoreError.corruptPersistenceState }
            let actorID = try persistenceUUID(command.actorUserID, invalid: SocialRelationshipStoreError.corruptPersistenceState)
            let targetID = try persistenceUUID(command.targetUserID, invalid: SocialRelationshipStoreError.corruptPersistenceState)
            let operationID = try persistenceUUID(command.operationID, invalid: SocialRelationshipStoreError.corruptPersistenceState)
            guard postgresTimestampCanEncode(now) else { throw SocialRelationshipStoreError.corruptPersistenceState }
            let pair = socialPair(actorID, targetID)
            guard try await socialUserIsActive(actorID, sql: sql) else {
                throw SocialRelationshipStoreError.actorInactive
            }
            if command.action == .request || command.action == .accept {
                guard try await socialUserIsActive(targetID, sql: sql) else { return .forbidden }
            }
            let blocked = try await isBlocked(actorID, targetID, sql: sql)
            guard !blocked else { return .forbidden }
            if command.action == .request {
                // 申请之间共享读锁；设置写入持有同键排他锁直到提交。
                try await sql.raw("SELECT pg_advisory_xact_lock_shared(hashtextextended(\(bind: socialUserAddPreferenceLockKey(targetID)), 0))").run()
                let allowsBeingAdded = try await sql.raw("SELECT COALESCE((SELECT allows_being_added FROM im.user_add_preferences WHERE user_id = \(bind: targetID)), TRUE) AS value").first(decoding: SocialBooleanRow.self)?.value ?? false
                guard allowsBeingAdded else { return .forbidden }
            }
            let existing = try await sql.raw("SELECT state, requested_by_user_id, updated_at FROM im.user_relationships WHERE lower_user_id = \(bind: pair.lower) AND higher_user_id = \(bind: pair.higher) FOR UPDATE").first(decoding: RelationshipRow.self)
            let result: (state: RelationshipState, requestedBy: UUID?)
            switch command.action {
            case .request:
                guard existing == nil else { return .invalidState }
                try await sql.raw("INSERT INTO im.user_relationships (lower_user_id, higher_user_id, state, requested_by_user_id, updated_at) VALUES (\(bind: pair.lower), \(bind: pair.higher), 'pending', \(bind: actorID), \(bind: now))").run()
                result = (.pending, actorID)
            case .accept:
                guard let existing, existing.state == "pending", existing.requestedByUserID == targetID else { return .invalidState }
                try await sql.raw("UPDATE im.user_relationships SET state = 'accepted', updated_at = \(bind: now) WHERE lower_user_id = \(bind: pair.lower) AND higher_user_id = \(bind: pair.higher)").run()
                result = (.accepted, nil)
            case .reject:
                guard let existing, existing.state == "pending", existing.requestedByUserID == targetID else { return .invalidState }
                try await sql.raw("DELETE FROM im.user_relationships WHERE lower_user_id = \(bind: pair.lower) AND higher_user_id = \(bind: pair.higher)").run()
                result = (.none, nil)
            case .remove:
                guard existing != nil else { return .invalidState }
                try await sql.raw("DELETE FROM im.user_relationships WHERE lower_user_id = \(bind: pair.lower) AND higher_user_id = \(bind: pair.higher)").run()
                result = (.none, nil)
            }
            try await advanceRevision(kind:.relationship,actor:actorID,target:targetID,sql:sql)
            let updatedAtMilliseconds = try gatewayMilliseconds(now)
            try await bumpDirectPairPolicyRevision(pair: pair, sql: sql)
            let sequences = try await reserveSyncSequences(
                counts: [actorID: 1, targetID: 1], sql: sql
            )
            guard let actorSequence = sequences[actorID]?.firstSequence,
                  let targetSequence = sequences[targetID]?.firstSequence
            else { throw SocialRelationshipStoreError.corruptPersistenceState }
            try await appendRelationshipProjection(userID: actorID, sequence: actorSequence, targetID: targetID, requestedBy: result.requestedBy, state: result.state, sourceEventID: operationID, updatedAtMilliseconds: updatedAtMilliseconds, now: now, sql: sql)
            try await appendRelationshipProjection(userID: targetID, sequence: targetSequence, targetID: actorID, requestedBy: result.requestedBy, state: result.state, sourceEventID: operationID, updatedAtMilliseconds: updatedAtMilliseconds, now: now, sql: sql)
            return .changed(.init(actorUserID:command.actorUserID,targetUserID:command.targetUserID,action:command.action,resultingState:result.state,updatedAt:now))
    }

    /// 应用一次用户拉黑变更。
    ///
    /// 调用方持有与好友变更、私聊建房相同的用户对锁，直至事务提交。
    ///
    /// - Parameters:
    ///   - command: 拉黑变更命令。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 拉黑变更结果。
    /// - Throws: 标识非法、时刻不可编码或连接不支持 SQL 时抛出
    ///   ``SocialRelationshipStoreError/corruptPersistenceState``；
    ///   发起者账号无效时抛出 ``SocialRelationshipStoreError/actorInactive``。
    private func applyUserBlockWithPairLocked(_ command:ChangeUserBlockCommand,transaction:any Database,now:Date) async throws -> UserBlockOutcome {
            guard let sql = transaction as? any SQLDatabase else { throw SocialRelationshipStoreError.corruptPersistenceState }
            let actorID = try persistenceUUID(command.actorUserID, invalid: SocialRelationshipStoreError.corruptPersistenceState)
            let targetID = try persistenceUUID(command.targetUserID, invalid: SocialRelationshipStoreError.corruptPersistenceState)
            let operationID = try persistenceUUID(command.operationID, invalid: SocialRelationshipStoreError.corruptPersistenceState)
            guard postgresTimestampCanEncode(now) else { throw SocialRelationshipStoreError.corruptPersistenceState }
            let pair = socialPair(actorID, targetID)
            guard try await socialUserIsActive(actorID, sql: sql) else {
                throw SocialRelationshipStoreError.actorInactive
            }
            var relationshipWasRemoved = false
            if command.action == .block {
                relationshipWasRemoved = try await sql.raw("DELETE FROM im.user_relationships WHERE lower_user_id = \(bind: pair.lower) AND higher_user_id = \(bind: pair.higher) RETURNING lower_user_id").first(decoding: DeletedRelationshipRow.self) != nil
                try await sql.raw("INSERT INTO im.user_blocks (blocker_user_id, blocked_user_id, created_at) VALUES (\(bind: actorID), \(bind: targetID), \(bind: now)) ON CONFLICT DO NOTHING").run()
            } else {
                try await sql.raw("DELETE FROM im.user_blocks WHERE blocker_user_id = \(bind: actorID) AND blocked_user_id = \(bind: targetID)").run()
            }
            let isBlocked = command.action == .block
            try await advanceRevision(kind:.userBlock,actor:actorID,target:targetID,sql:sql)
            if relationshipWasRemoved { try await advanceRevision(kind:.relationship,actor:actorID,target:targetID,sql:sql) }
            let updatedAtMilliseconds = try gatewayMilliseconds(now)
            try await bumpDirectPairPolicyRevision(pair: pair, sql: sql)
            let sequences = try await reserveSyncSequences(
                counts: relationshipWasRemoved
                    ? [actorID: 2, targetID: 1]
                    : [actorID: 1],
                sql: sql
            )
            guard let actorSequence = sequences[actorID]?.firstSequence else {
                throw SocialRelationshipStoreError.corruptPersistenceState
            }
            try await appendBlockProjection(userID: actorID, sequence: actorSequence, targetID: targetID, isBlocked: isBlocked, sourceEventID: operationID, updatedAtMilliseconds: updatedAtMilliseconds, now: now, sql: sql)
            if relationshipWasRemoved {
                // 目标方只观察到普通的关系移除，
                // 无法将其与用户主动解除好友区分开。
                guard let targetSequence = sequences[targetID]?.firstSequence else {
                    throw SocialRelationshipStoreError.corruptPersistenceState
                }
                try await appendRelationshipProjection(userID: actorID, sequence: actorSequence + 1, targetID: targetID, requestedBy: nil, state: .none, sourceEventID: operationID, updatedAtMilliseconds: updatedAtMilliseconds, now: now, sql: sql)
                try await appendRelationshipProjection(userID: targetID, sequence: targetSequence, targetID: actorID, requestedBy: nil, state: .none, sourceEventID: operationID, updatedAtMilliseconds: updatedAtMilliseconds, now: now, sql: sql)
            }
            return .changed(.init(actorUserID:command.actorUserID,targetUserID:command.targetUserID,action:command.action,isBlocked:isBlocked,updatedAt:now))
    }

    private func isBlocked(_ lhs: UUID, _ rhs: UUID, sql: any SQLDatabase) async throws -> Bool {
        try await sql.raw("SELECT EXISTS (SELECT 1 FROM im.user_blocks WHERE (blocker_user_id = \(bind: lhs) AND blocked_user_id = \(bind: rhs)) OR (blocker_user_id = \(bind: rhs) AND blocked_user_id = \(bind: lhs))) AS value").first(decoding: SocialBooleanRow.self)?.value ?? true
    }

    private func bumpDirectPairPolicyRevision(
        pair: (lower: UUID, higher: UUID, lockKey: String),
        sql: any SQLDatabase
    ) async throws {
        // 活跃的同址房间保留其修订围栏。冻结的源副本不可变：
        // 配置的目标发送会直接读取控制策略，因此撤销不能依赖修改该副本。
        // 与所有者写入一致，先取得房间锁，再取得关系锁。
        guard try await sql.raw("""
            WITH writable_room AS MATERIALIZED (
                SELECT room.room_id FROM im.rooms room
                JOIN im.direct_room_pairs pair ON pair.room_id = room.room_id
                WHERE pair.lower_user_id = \(bind: pair.lower) AND pair.higher_user_id = \(bind: pair.higher)

                FOR SHARE OF room
            ), candidate AS MATERIALIZED (
                SELECT pair.room_id FROM im.direct_room_pairs pair
                JOIN writable_room ON writable_room.room_id = pair.room_id
                FOR UPDATE OF pair
            ), advanced AS (
                UPDATE im.direct_room_pairs AS pair
                SET direct_policy_revision = pair.direct_policy_revision + 1
                FROM candidate
                WHERE pair.room_id = candidate.room_id
                  AND pair.direct_policy_revision < \(bind: Int64.max)
                RETURNING pair.room_id
            )
            SELECT (SELECT count(*) FROM candidate) = (SELECT count(*) FROM advanced) AS value
            """).first(decoding: SocialBooleanRow.self)?.value == true else {
            throw SocialRelationshipStoreError.corruptPersistenceState
        }
    }

    private func appendRelationshipProjection(userID: UUID, sequence: Int64, targetID: UUID, requestedBy: UUID?, state: RelationshipState, sourceEventID: UUID, updatedAtMilliseconds: Int64, now: Date, sql: any SQLDatabase) async throws {
        var item = IMPersonalRelationshipPayload()
        item.targetUserID = targetID.wireBytes
        item.state = RealtimeWirePrimitivesCodec.encode(relationshipState: state)
        if let requestedBy {
            item.requestedByUserID = requestedBy.wireBytes
        }
        item.updatedAtMs = updatedAtMilliseconds
        var wire = IMPersonalSyncPayload()
        wire.relationship = item
        let payloadData = try wire.serializedDeterministicData()
        try await sql.raw("INSERT INTO im.user_sync_log (user_id, user_sync_sequence, source_event_id, projection_kind, payload, created_at) VALUES (\(bind: userID), \(bind: sequence), \(bind: sourceEventID), 'relationship', \(bind: payloadData), \(bind: now))").run()
    }

    // This identifier belongs only to the blocker's own durable record. It is
    // not a profile grant and is never published to the blocked user.
    private func appendBlockProjection(userID: UUID, sequence: Int64, targetID: UUID, isBlocked: Bool, sourceEventID: UUID, updatedAtMilliseconds: Int64, now: Date, sql: any SQLDatabase) async throws {
        let targetHandle = try await sql.raw("SELECT public_handle FROM im.public_user_profiles WHERE user_id=\(bind: targetID)").first(decoding: SocialTargetHandleRow.self)?.publicHandle
        var item = IMPersonalUserBlockPayload()
        item.targetUserID = targetID.wireBytes
        if let targetHandle {
            item.targetHandle = targetHandle
        }
        item.isBlocked = isBlocked
        item.updatedAtMs = updatedAtMilliseconds
        var wire = IMPersonalSyncPayload()
        wire.userBlock = item
        let payloadData = try wire.serializedDeterministicData()
        try await sql.raw("INSERT INTO im.user_sync_log (user_id, user_sync_sequence, source_event_id, projection_kind, payload, created_at) VALUES (\(bind: userID), \(bind: sequence), \(bind: sourceEventID), 'user_block', \(bind: payloadData), \(bind: now))").run()
    }

    /// 按 UUID 顺序预留每个用户的序号区间。
    ///
    /// 任何需要多个用户序号的事务都必须使用单条有序语句，
    /// 这样方向相反的发起者/目标命令不会以相反顺序获取同一批行，从而避免死锁。
    ///
    /// - Parameters:
    ///   - counts: 每个用户本次需要预留的序号数量。
    ///   - sql: 参与当前事务的数据库连接。
    /// - Returns: 每个用户对应的序号预留结果。
    /// - Throws: 持久化状态损坏或写入失败时抛出。
    private func reserveSyncSequences(
        counts: [UUID: Int], sql: any SQLDatabase
    ) async throws -> [UUID: SocialSequenceReservationRow] {
        guard !counts.isEmpty, counts.values.allSatisfy({ $0 > 0 }) else {
            throw SocialRelationshipStoreError.corruptPersistenceState
        }
        let inputs = counts.map {
            SocialSequenceReservationInput(userID: $0.key, sequenceCount: Int64($0.value))
        }.sorted { $0.userID.uuidString < $1.userID.uuidString }
        let userIDs = inputs.map(\.userID)
        let sequenceCounts = inputs.map(\.sequenceCount)
        let rows = try await sql.raw("""
            WITH requested AS (
                SELECT user_id, sequence_count
                FROM unnest(\(bind: userIDs)::uuid[], \(bind: sequenceCounts)::bigint[])
                     AS value(user_id, sequence_count)
            ), reserved AS (
                INSERT INTO im.user_sync_sequences AS sequence (user_id, next_sequence)
                SELECT user_id, sequence_count
                FROM requested
                ORDER BY user_id
                ON CONFLICT (user_id) DO UPDATE
                SET next_sequence = sequence.next_sequence + EXCLUDED.next_sequence
                WHERE sequence.next_sequence <= \(bind: Int64.max) - EXCLUDED.next_sequence
                RETURNING user_id, next_sequence
            )
            SELECT reserved.user_id,
                   reserved.next_sequence - requested.sequence_count + 1 AS first_sequence,
                   reserved.next_sequence AS last_sequence
            FROM reserved
            JOIN requested USING (user_id)
            """).all(decoding: SocialSequenceReservationRow.self)
        guard rows.count == inputs.count else {
            throw SocialRelationshipStoreError.corruptPersistenceState
        }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.userID, $0) })
    }

    fileprivate func deliverProjection(users: [UserID], operationID: String, kinds: Set<String>) async throws {
        let eventID = try EventID(operationID)
        var wakes: [UserSyncWake] = []
        for userID in Set(users) {
            if let liveSequence = try await projectionDelivery.deliverToCurrentShard(userID: userID, sourceEventID: eventID, projectionKinds: kinds) {
                wakes.append(UserSyncWake(userID: userID.rawValue, highWatermark: liveSequence))
            }
        }
        if !(projectionDelivery is PostgresUserShardProjectionDelivery) {
            await wakePublisher.notifyCommitted(wakes)
        }
    }
}

private struct RelationshipRow: Decodable { let state: String; let requestedByUserID: UUID; let updatedAt: Date; enum CodingKeys: String, CodingKey { case state; case requestedByUserID = "requested_by_user_id"; case updatedAt = "updated_at" } }

private struct DeletedRelationshipRow: Decodable { let lowerUserID: UUID; enum CodingKeys: String, CodingKey { case lowerUserID = "lower_user_id" } }
private struct SocialBooleanRow: Decodable { let value: Bool }
private struct SocialTargetHandleRow: Decodable {
    let publicHandle: String?
    enum CodingKeys: String, CodingKey { case publicHandle = "public_handle" }
}
private struct SocialSequenceReservationInput {
    let userID: UUID
    let sequenceCount: Int64
}
private struct SocialSequenceReservationRow: Decodable {
    let userID: UUID
    let firstSequence: Int64
    let lastSequence: Int64
    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case firstSequence = "first_sequence"
        case lastSequence = "last_sequence"
    }
}
private func socialUserIsActive(_ userID: UUID, sql: any SQLDatabase) async throws -> Bool {
    try await sql.raw("SELECT EXISTS (SELECT 1 FROM im.public_user_profiles AS profile WHERE profile.user_id = \(bind: userID) AND profile.state = 'active' AND NOT EXISTS (SELECT 1 FROM im.account_disables AS disabled WHERE disabled.user_id = profile.user_id)) AS value").first(decoding: SocialBooleanRow.self)?.value ?? false
}

private func socialPair(_ lhs: UUID, _ rhs: UUID) -> (lower: UUID, higher: UUID, lockKey: String) { let left = lhs.uuidString.lowercased(); let right = rhs.uuidString.lowercased(); return left < right ? (lhs, rhs, "\(left)|\(right)") : (rhs, lhs, "\(right)|\(left)") }
private func socialUserAddPreferenceLockKey(_ userID: UUID) -> String { "user-add-preference:\(userID.uuidString.lowercased())" }

extension PostgresSocialRelationshipPersistence {
    public func socialOperationSnapshot(actorUserID:UserID,targetUserID:UserID) async throws -> SocialOperationSnapshot {
        guard actorUserID != targetUserID else { throw SocialOperationValidationError.invalidSnapshot }
        return try await withPostgresTransactionRetry(database:database) { transaction in
            guard let sql=transaction as? any SQLDatabase else { throw SocialRelationshipStoreError.corruptPersistenceState }
            let actor=try persistenceUUID(actorUserID, invalid: SocialRelationshipStoreError.corruptPersistenceState),target=try persistenceUUID(targetUserID, invalid: SocialRelationshipStoreError.corruptPersistenceState),pair=socialPair(actor,target)
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind:pair.lockKey),0))").run()
            guard try await socialUserIsActive(actor,sql:sql) else { throw SocialRelationshipStoreError.actorInactive }
            let relation=try await sql.raw("SELECT state,requested_by_user_id,updated_at FROM im.user_relationships WHERE lower_user_id=\(bind:pair.lower) AND higher_user_id=\(bind:pair.higher)").first(decoding:RelationshipRow.self)
            let state=relation.flatMap{RelationshipState(rawValue:$0.state)} ?? .none
            if relation != nil,state == .none { throw SocialRelationshipStoreError.corruptPersistenceState }
            let blocked=try await sql.raw("SELECT EXISTS(SELECT 1 FROM im.user_blocks WHERE blocker_user_id=\(bind:actor) AND blocked_user_id=\(bind:target)) AS value").first(decoding:SocialBooleanRow.self)?.value ?? false
            return try await SocialOperationSnapshot(actorUserID:actorUserID,targetUserID:targetUserID,relationshipState:state,requestedByUserID:state == .pending ? relation.map{UserID(uuid:$0.requestedByUserID)}:nil,relationshipRevision:revision(kind:.relationship,actor:actor,target:target,sql:sql),isBlocked:blocked,blockRevision:revision(kind:.userBlock,actor:actor,target:target,sql:sql))
        }
    }
    package func applyPolicyOperation(_ command: SocialOperationCommand, now: Date,
                                      context: PolicyMutationContext) async throws -> SocialOperationRecoveryResult {
        let mutation = DurablePolicyMutation.social(command)
        try context.require(scope: mutation.scope, operationKey: mutation.operationKey, fingerprint: mutation.fingerprint)
        return try await applySocialOperation(command, now: now, started: .now,
            transaction: context.transaction)
    }

    private func applySocialOperation(_ command: SocialOperationCommand, now: Date, started: ContinuousClock.Instant,
        transaction: any Database) async throws -> SocialOperationRecoveryResult {
            guard let sql=transaction as? any SQLDatabase else { throw SocialRelationshipStoreError.corruptPersistenceState }
            try await lockSocialOperation(command.identity,sql:sql)
            if let prior=try await socialOriginal(command.identity,fingerprint:command.fingerprint,sql:sql) { return prior }
            guard postgresTimestampCanEncode(now),let normalized=try await sql.raw("SELECT \(bind:now)::timestamptz AS value").first(decoding:SocialDateRow.self) else { throw SocialRelationshipStoreError.corruptPersistenceState }
            var clock=normalized.value
            var ms=try gatewayMilliseconds(clock)
            guard ms>0 else { throw SocialRelationshipStoreError.corruptPersistenceState }
            let window=CommandPolicy.registered(for:command.identity.kind).firstSubmissionWindowMilliseconds!
            if command.firstSubmissionDeadlineMilliseconds<=UInt64(ms) { return .receipt(try await socialPersist(command.identity,command.fingerprint,.rejected(.firstSubmissionExpired),at:UInt64(ms),sql:sql)) }
            if command.firstSubmissionDeadlineMilliseconds-UInt64(ms)>window { return .receipt(try await socialPersist(command.identity,command.fingerprint,.rejected(.invalidDeadline),at:UInt64(ms),sql:sql)) }
            let actor=try persistenceUUID(command.actorUserID, invalid: SocialRelationshipStoreError.corruptPersistenceState),target=try persistenceUUID(command.targetUserID, invalid: SocialRelationshipStoreError.corruptPersistenceState),pair=socialPair(actor,target)
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind:pair.lockKey),0))").run()
            let elapsed=started.duration(to:.now).components
            clock=now.addingTimeInterval(Double(elapsed.seconds)+Double(elapsed.attoseconds)/1e18)
            ms=try gatewayMilliseconds(clock)
            guard ms>0 else { throw SocialRelationshipStoreError.corruptPersistenceState }
            if command.firstSubmissionDeadlineMilliseconds<=UInt64(ms) { return .receipt(try await socialPersist(command.identity,command.fingerprint,.rejected(.firstSubmissionExpired),at:UInt64(ms),sql:sql)) }
            guard try await socialUserIsActive(actor,sql:sql) else { return .receipt(try await socialPersist(command.identity,command.fingerprint,.rejected(.permissionDenied),at:UInt64(ms),sql:sql)) }
            let observed=try await revision(kind:command.identity.kind,actor:actor,target:target,sql:sql)
            guard observed==command.expectedRevision else { return .receipt(try await socialPersist(command.identity,command.fingerprint,.rejected(.revisionConflict(currentRevision:observed)),at:UInt64(ms),sql:sql)) }
            let outcome:SocialOperationTerminalOutcome
            switch command.action {
            case .relationship(let action):
                switch try await applyRelationshipWithPairLocked(.init(actorUserID:command.actorUserID,operationID:.init(command.identity.operation.rawOperationID),targetUserID:command.targetUserID,action:action),transaction:transaction,now:clock) {
                case .changed(let value):outcome = .applied(.relationship(state:value.resultingState,revision:observed+1))
                case .invalidState:outcome = .rejected(.invalidState)
                case .forbidden:outcome = .rejected(.permissionDenied)
                case .idempotent,.idempotencyConflict:throw SocialRelationshipStoreError.corruptPersistenceState
                }
            case .userBlock(let action):
                switch try await applyUserBlockWithPairLocked(.init(actorUserID:command.actorUserID,operationID:.init(command.identity.operation.rawOperationID),targetUserID:command.targetUserID,action:action),transaction:transaction,now:clock) {
                case .changed(let value):outcome = .applied(.userBlock(isBlocked:value.isBlocked,revision:observed+1))
                case .idempotent,.idempotencyConflict:throw SocialRelationshipStoreError.corruptPersistenceState
                }
            }
            let receipt=try await socialPersist(command.identity,command.fingerprint,outcome,at:UInt64(ms),sql:sql)
            guard receipt.validates(command:command) else { throw SocialOperationValidationError.invalidReceipt }
            return .receipt(receipt)
    }

    public func recoverSocialOperation(_ request:SocialOperationRecoveryRequest,now:Date) async throws -> SocialOperationRecoveryResult {
        let result:SocialOperationRecoveryResult = try await withPostgresTransactionRetry(database:database) { transaction in
            guard let sql=transaction as? any SQLDatabase else { throw SocialRelationshipStoreError.corruptPersistenceState }
            try await lockSocialOperation(request.identity,sql:sql)
            if let prior=try await socialOriginal(request.identity,fingerprint:request.fingerprint,sql:sql) { return prior }
            guard request.action == .closeIfAbsent else { return .unresolved }
            let ms=try gatewayMilliseconds(now)
            guard ms>0 else { throw SocialRelationshipStoreError.corruptPersistenceState }
            return .receipt(try await socialPersist(request.identity,request.fingerprint,.closed,at:UInt64(ms),sql:sql))
        }
        if case .receipt(let receipt)=result,case .applied=receipt.outcome,case .userPair(let actor,let target)=request.identity.scope {
            try await deliverProjection(users:[actor,target],operationID:request.identity.operation.rawOperationID,kinds:["relationship","user_block"])
        }
        return result
    }
    private func lockSocialOperation(_ identity:OperationIdentity,sql:any SQLDatabase) async throws {
        guard case .userPair(let actor,let target)=identity.scope,actor==identity.accountID,actor != target,actor.uuidValue != nil,target.uuidValue != nil,let op=UUID(uuidString:identity.operation.rawOperationID) else { throw SocialOperationValidationError.invalidCommand }
        let key="social-operation:"+identity.kind.rawValue+":"+(try actor.requireUUID()).uuidString.lowercased()+":"+op.uuidString.lowercased()
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind:key),0))").run()
    }
    private func socialOriginal(_ identity:OperationIdentity,fingerprint:OperationFingerprint,sql:any SQLDatabase) async throws -> SocialOperationRecoveryResult? {
        guard let payload = try await PostgresOperationLedger.loadAccountReceiptJSON(domain: .social, actorUserID: try identity.accountID.requireUUID(), operationID: try (identity.operation.rawOperationID).requireUUID(), kind: identity.kind.rawValue, sql: sql) else { return nil }
        let receipt = try decodePersistenceJSON(SocialOperationReceipt.self, from: payload)
        guard receipt.identity==identity,receipt.fingerprint==fingerprint else { return .fingerprintConflict };return .receipt(receipt)
    }
    private func socialPersist(_ identity:OperationIdentity,_ fingerprint:OperationFingerprint,_ outcome:SocialOperationTerminalOutcome,at:UInt64,sql:any SQLDatabase) async throws -> SocialOperationReceipt {
        let receipt=try SocialOperationReceipt(identity:identity,fingerprint:fingerprint,outcome:outcome,resolvedAtMilliseconds:at)
        let json = try encodePersistenceJSON(receipt)
        try await PostgresOperationLedger.insertAccountReceipt(domain: .social, actorUserID: try identity.accountID.requireUUID(), operationID: try (identity.operation.rawOperationID).requireUUID(), kind: identity.kind.rawValue, payloadJSON: json, sql: sql);return receipt
    }
    private func revision(kind:OperationKind,actor:UUID,target:UUID,sql:any SQLDatabase) async throws -> UInt64 {
        let pair=socialPair(actor,target)
        let value:Int64
        if kind == .relationship { value=try await sql.raw("SELECT revision AS value FROM im.social_relationship_revisions WHERE lower_user_id=\(bind:pair.lower) AND higher_user_id=\(bind:pair.higher)").first(decoding:SocialRevisionRow.self)?.value ?? 0 }
        else { value=try await sql.raw("SELECT revision AS value FROM im.social_block_revisions WHERE actor_user_id=\(bind:actor) AND target_user_id=\(bind:target)").first(decoding:SocialRevisionRow.self)?.value ?? 0 }
        guard value>=0 else { throw SocialRelationshipStoreError.corruptPersistenceState };return UInt64(value)
    }
    private func advanceRevision(kind:OperationKind,actor:UUID,target:UUID,sql:any SQLDatabase) async throws {
        let pair=socialPair(actor,target)
        if kind == .relationship { try await sql.raw("INSERT INTO im.social_relationship_revisions(lower_user_id,higher_user_id,revision) VALUES(\(bind:pair.lower),\(bind:pair.higher),1) ON CONFLICT(lower_user_id,higher_user_id) DO UPDATE SET revision=im.social_relationship_revisions.revision+1").run() }
        else { try await sql.raw("INSERT INTO im.social_block_revisions(actor_user_id,target_user_id,revision) VALUES(\(bind:actor),\(bind:target),1) ON CONFLICT(actor_user_id,target_user_id) DO UPDATE SET revision=im.social_block_revisions.revision+1").run() }
    }
}
private struct SocialDateRow:Decodable { let value:Date }
private struct SocialRevisionRow:Decodable { let value:Int64 }
private struct SocialReceiptRow:Decodable { let payload:String }
