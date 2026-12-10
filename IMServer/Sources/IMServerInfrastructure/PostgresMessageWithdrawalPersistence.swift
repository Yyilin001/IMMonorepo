import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit

/// 消息撤回的 PostgreSQL 实现。
///
/// 消息墓碑与其投递工作在同一个事务内持久化。加锁顺序为
/// 操作咨询锁 → 房间 → 消息 → 房间准入 → 分片池，
/// 因此一次被接受的撤回不会留下部分可见的墓碑。
package struct PostgresMessageWithdrawalPersistence: Sendable {
    private let database: any Database
    /// 组合数据库。
    ///
    /// - Parameter transaction: 存放消息、房间、准入与撤回记录的数据库。
    package init(transaction: any Database) throws {
        guard transaction.inTransaction else { throw MessageWithdrawalStoreError.corruptPersistenceState }
        self.database = transaction
    }

    /// 执行一次消息撤回（由外层 Operation Store 校验房间归属并管理事务）。
    ///
    /// - Parameters:
    ///   - command: 撤回命令。
    ///   - capacityProfile: 本次命令使用的容量档位。
    ///   - eventID: 命令幂等标识。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 撤回结果。
    /// - Throws: 无权限、修订冲突或持久化失败时抛出。
    package func withdraw(command: WithdrawMessageCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> MessageWithdrawalOutcome {
        let transaction = database
        guard let sql = transaction as? any SQLDatabase else { throw MessageWithdrawalStoreError.corruptPersistenceState }
        let roomID = try persistenceUUID(command.roomID, invalid: MessageWithdrawalStoreError.corruptPersistenceState)
        let actorID = try persistenceUUID(command.actorUserID, invalid: MessageWithdrawalStoreError.corruptPersistenceState)
        let operationID = try persistenceUUID(command.operationID, invalid: MessageWithdrawalStoreError.corruptPersistenceState)
        let messageID = try persistenceUUID(command.messageID, invalid: MessageWithdrawalStoreError.corruptPersistenceState)
        let lockKey = actorID.uuidString + ":" + operationID.uuidString
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: lockKey), 0))").run()

        guard postgresTimestampCanEncode(now) else { throw MessageWithdrawalStoreError.corruptPersistenceState }
        guard let room = try await sql.raw("""
            SELECT room_shard_id, room_sequence, membership_revision, capacity_profile_id, capacity_class
            FROM im.rooms WHERE room_id = \(bind: roomID) FOR UPDATE
            """).first(decoding: WithdrawalRoomRow.self) else { throw MessageWithdrawalStoreError.roomNotFound }
        guard room.capacityProfileID == capacityProfile.id else { throw MessageWithdrawalStoreError.corruptPersistenceState }
        guard let message = try await sql.raw("""
            SELECT room_id, sender_user_id, content_revision, withdrawn_at
            FROM im.messages WHERE message_id = \(bind: messageID) FOR UPDATE
            """).first(decoding: WithdrawalMessageRow.self) else { throw MessageWithdrawalStoreError.messageNotFound }
        guard message.roomID == roomID else { throw MessageWithdrawalStoreError.messageNotFound }
        guard message.senderUserID == actorID else { throw MessageWithdrawalStoreError.actorNotAuthor }
        guard try persistenceUnsigned(message.contentRevision, invalid: MessageWithdrawalStoreError.corruptPersistenceState) == command.expectedMessageRevision else {
            return .revisionConflict(current: try persistenceUnsigned(message.contentRevision, invalid: MessageWithdrawalStoreError.corruptPersistenceState))
        }
        guard message.withdrawnAt == nil else { return .alreadyWithdrawn }

        let acceptance = try await messageAcceptanceFact(messageID: messageID, roomID: roomID, sql: sql)
        guard let admission = try await sql.raw("""
            SELECT eligible_member_count, command_window_limit, command_window_used,
                   shard_lease_id, shard_lease_generation
            FROM im.room_admission WHERE room_id = \(bind: roomID) FOR UPDATE
            """).first(decoding: WithdrawalAdmissionRow.self),
              let shard = try await sql.raw("""
            SELECT lease_id, generation, valid_until, command_window_limit, command_window_used
            FROM im.shard_admission_pools
            WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID)
            FOR UPDATE
            """).first(decoding: WithdrawalShardRow.self) else { throw MessageWithdrawalStoreError.corruptPersistenceState }
        guard admission.shardLeaseID == shard.leaseID, admission.shardLeaseGeneration == shard.generation else {
            throw MessageWithdrawalStoreError.corruptPersistenceState
        }

        let reservation = try CommandAdmissionEvaluator.reserve(
            profile: capacityProfile.limits,
            roomState: try admission.state(),
            shardState: try shard.state(),
            now: now
        )
        let nextRoom: RoomAdmissionState
        let nextShard: ShardAdmissionState
        switch reservation {
        case .rateLimited(let seconds): return .rateLimited(retryAfterSeconds: seconds)
        case .unavailable(let reason): return .unavailable(reason)
        case .accepted(_, let reservedRoom, let reservedShard):
            nextRoom = reservedRoom
            nextShard = reservedShard
        }
        guard let lease = nextShard.lease,
              room.roomSequence < Int64.max,
              message.contentRevision < Int64.max
        else { throw MessageWithdrawalStoreError.corruptPersistenceState }
        let nextRoomSequence = room.roomSequence + 1
        let nextMessageRevision = message.contentRevision + 1
        let eventUUID = try persistenceUUID(eventID, invalid: MessageWithdrawalStoreError.corruptPersistenceState)
        let previousProjectionState = try await PostgresMessageProjectionStateRepository()
            .loadCurrentOrMaterialize(
                messageID: messageID,
                revision: message.contentRevision,
                sql: sql
            )
        guard previousProjectionState.originEventID == acceptance.eventID,
              previousProjectionState.roomID == roomID,
              try previousProjectionState.state.acceptedRoomSequence == persistenceUnsigned(acceptance.roomSequence, invalid: MessageWithdrawalStoreError.corruptPersistenceState)
        else { throw MessageWithdrawalStoreError.corruptPersistenceState }
        let removedProjectionState = try previousProjectionState.state.applyingRemoval(
            revision: persistenceUnsigned(nextMessageRevision, invalid: MessageWithdrawalStoreError.corruptPersistenceState)
        )

        // 新响应和事件载荷使用 PostgreSQL 解码后的时间戳；
        // 所有存储绑定仍使用原始时钟值。
        guard let timestamp = try await sql.raw("UPDATE im.rooms SET room_sequence = \(bind: nextRoomSequence) WHERE room_id = \(bind: roomID) RETURNING \(bind: now)::timestamptz AS created_at").first(decoding: WithdrawalCommittedTimestampRow.self) else { throw MessageWithdrawalStoreError.corruptPersistenceState }
        let createdAtMilliseconds = try gatewayMilliseconds(timestamp.createdAt)
        try await sql.raw("""
            UPDATE im.messages
            SET content_revision = \(bind: nextMessageRevision), withdrawn_at = \(bind: now), withdrawn_by_user_id = \(bind: actorID)
            WHERE message_id = \(bind: messageID)
            """).run()
        try await sql.raw("""
            UPDATE im.room_admission
            SET command_window_used = \(bind: nextRoom.commandWindow.used),
                shard_lease_id = \(bind: try persistenceUUID(lease.id, invalid: MessageWithdrawalStoreError.corruptPersistenceState)), shard_lease_generation = \(bind: try persistenceSigned(lease.generation, invalid: MessageWithdrawalStoreError.corruptPersistenceState))
            WHERE room_id = \(bind: roomID)
            """).run()
        try await sql.raw("""
            UPDATE im.shard_admission_pools
            SET command_window_used = \(bind: lease.commandWindow.used)
            WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID)
              AND lease_id = \(bind: try persistenceUUID(lease.id, invalid: MessageWithdrawalStoreError.corruptPersistenceState)) AND generation = \(bind: try persistenceSigned(lease.generation, invalid: MessageWithdrawalStoreError.corruptPersistenceState))
            """).run()
        var withdrawnPayload = IMRoomEventPayload()
        withdrawnPayload.messageTombstone = .with {
            $0.kind = .withdrawn
            $0.roomID = roomID.wireBytes
            $0.roomSequence = UInt64(nextRoomSequence)
            $0.messageID = messageID.wireBytes
            $0.messageRevision = UInt64(nextMessageRevision)
            $0.actorUserID = actorID.wireBytes
            $0.serverCreatedAtMs = createdAtMilliseconds
        }
        let withdrawnPayloadBytes = try withdrawnPayload.serializedDeterministicData()
        try await sql.raw("""
            INSERT INTO im.room_events
                (event_id, room_id, room_sequence, event_type, actor_user_id, payload, committed_membership_revision, created_at, message_id, message_revision)
            VALUES (\(bind: eventUUID), \(bind: roomID), \(bind: nextRoomSequence), 'message.withdrawn', \(bind: actorID),
                    \(bind: withdrawnPayloadBytes), \(bind: room.membershipRevision), \(bind: now), \(bind: messageID), \(bind: nextMessageRevision))
            """).run()
        try await PostgresMessageProjectionStateRepository().persist(
            try .init(
                state: removedProjectionState,
                originEventID: previousProjectionState.originEventID,
                stateEventID: eventUUID,
                createdAt: now
            ),
            sql: sql
        )
        return .withdrawn(try .init(roomID: command.roomID, messageID: command.messageID,
                                    messageRevision: persistenceUnsigned(nextMessageRevision, invalid: MessageWithdrawalStoreError.corruptPersistenceState), roomSequence: persistenceUnsigned(nextRoomSequence, invalid: MessageWithdrawalStoreError.corruptPersistenceState),
                                    eventID: eventID, createdAt: timestamp.createdAt))
    }
}

private struct WithdrawalRoomRow: Decodable { let roomShardID: String; let roomSequence: Int64; let membershipRevision: Int64; let capacityProfileID: String; let capacityClass: GroupCapacityClass; enum CodingKeys: String, CodingKey { case roomShardID = "room_shard_id", roomSequence = "room_sequence", membershipRevision = "membership_revision", capacityProfileID = "capacity_profile_id", capacityClass = "capacity_class" } }
private struct WithdrawalMessageRow: Decodable { let roomID: UUID; let senderUserID: UUID; let contentRevision: Int64; let withdrawnAt: Date?; enum CodingKeys: String, CodingKey { case roomID = "room_id", senderUserID = "sender_user_id", contentRevision = "content_revision", withdrawnAt = "withdrawn_at" } }
private struct WithdrawalCommittedTimestampRow: Decodable {
    let createdAt: Date
    enum CodingKeys: String, CodingKey { case createdAt = "created_at" }
}
private struct WithdrawalAdmissionRow { let eligibleMemberCount: Int; let commandWindowLimit: Int; let commandWindowUsed: Int; let shardLeaseID: UUID; let shardLeaseGeneration: Int64 }
extension WithdrawalAdmissionRow: Decodable { enum CodingKeys: String, CodingKey { case eligibleMemberCount = "eligible_member_count", commandWindowLimit = "command_window_limit", commandWindowUsed = "command_window_used", shardLeaseID = "shard_lease_id", shardLeaseGeneration = "shard_lease_generation" }; func state() throws -> RoomAdmissionState { try .init(eligibleMemberCount: eligibleMemberCount, commandWindow: .init(limit: commandWindowLimit, used: commandWindowUsed)) } }
private struct WithdrawalShardRow { let leaseID: UUID; let generation: Int64; let validUntil: Date; let commandWindowLimit: Int; let commandWindowUsed: Int; }
extension WithdrawalShardRow: Decodable { enum CodingKeys: String, CodingKey { case leaseID = "lease_id", generation, validUntil = "valid_until", commandWindowLimit = "command_window_limit", commandWindowUsed = "command_window_used" }; func state() throws -> ShardAdmissionState { try .init(lease: .init(id: .init(leaseID.uuidString), generation: persistenceUnsigned(generation, invalid: MessageWithdrawalStoreError.corruptPersistenceState), validUntil: validUntil, commandWindow: .init(limit: commandWindowLimit, used: commandWindowUsed))) } }
