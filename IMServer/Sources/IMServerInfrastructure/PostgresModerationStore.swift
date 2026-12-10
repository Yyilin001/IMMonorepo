import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit

/// 审核功能的第一条纵向实现：审核员显式屏蔽消息。
///
/// 它使用独立的幂等与审计记录，但写入与撤回相同的可见墓碑投影形态，
/// 因此较旧的本地时间线不会把未知的审核事件当成一次有效的消息接受。
public struct PostgresModerationStore: TrustedSafetyModerationStore {
    private let database: any Database
    private var permissionCommit: RoomPermissionCommit?
    package func usingPermissionCommit(_ commit: RoomPermissionCommit?) -> Self {
        var copy = self; copy.permissionCommit = commit; return copy
    }
    private let activationScope: RoomActivationWriteScope?
    private var existingMemberAdministrationTransaction=false
    private var existingMessageModerationTransaction=false
    public init(database: any Database) {
        self.database = database
        activationScope = nil
    }
    public init(database: any Database, activationScope: RoomActivationWriteScope) {
        self.database = database
        self.activationScope = activationScope
    }

    func usingMemberAdministrationTransaction() -> Self {
        var value=self;value.existingMemberAdministrationTransaction=true;return value
    }

    func usingMessageModerationTransaction() -> Self {
        var value=self;value.existingMessageModerationTransaction=true;return value
    }

    func apply(command: ModerationCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> ModerationOutcome {
        switch command.action {
        case .redactMessage:
            guard existingMessageModerationTransaction else { throw ModerationStoreError.unsupportedAction }
            return try await redact(command: command, capacityProfile: capacityProfile, eventID: eventID, now: now)
        case .muteMember:
            guard existingMemberAdministrationTransaction else { throw ModerationStoreError.unsupportedAction }
            return try await mute(command: command, capacityProfile: capacityProfile, eventID: eventID, now: now)
        case .removeMember:
            guard existingMemberAdministrationTransaction else { throw ModerationStoreError.unsupportedAction }
            return try await removeMember(command: command, capacityProfile: capacityProfile, eventID: eventID, now: now)
        case .freezeRoom, .unfreezeRoom:
            throw ModerationStoreError.unsupportedAction
        }
    }

    public func applyTrustedSafety(command: ModerationCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> ModerationOutcome {
        switch command.action {
        case .redactMessage:
            return try await redact(command: command, capacityProfile: capacityProfile, eventID: eventID, now: now, isTrustedSafety: true)
        case .freezeRoom, .unfreezeRoom:
            return try await controlRoom(command: command, capacityProfile: capacityProfile, eventID: eventID, now: now)
        case .removeMember, .muteMember:
            throw ModerationStoreError.unsupportedAction
        }
    }

    private func validatedAuditRetention(now: Date) throws -> Date {
        let retainUntil = now.addingTimeInterval(180 * 86_400)
        guard postgresTimestampCanEncode(now), postgresTimestampCanEncode(retainUntil) else {
            throw ModerationStoreError.corruptPersistenceState
        }
        return retainUntil
    }

    private func controlRoom(command: ModerationCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> ModerationOutcome {
        return try await withRoomPermissionCommit(database: database, permissionCommit: permissionCommit,
            useRoomDeadline: activationScope != nil) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ModerationStoreError.corruptPersistenceState }
            let roomID = try persistenceUUID(command.roomID, invalid: ModerationStoreError.corruptPersistenceState)
            let actorID = try persistenceUUID(command.actorUserID, invalid: ModerationStoreError.corruptPersistenceState)
            let operationID = try persistenceUUID(command.operationID, invalid: ModerationStoreError.corruptPersistenceState)
            let lockKey = actorID.uuidString + ":" + operationID.uuidString
            if activationScope != nil { try await setRoomActivationSQLTimeouts(.default, sql: sql) }
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: lockKey), 0))").run()
            if let activationScope { try await activationScope.require([roomID], sql: sql) }
            if let prior = try await sql.raw("""
                SELECT room_id, action, target_user_id, message_id, resulting_message_revision, mute_until, reason_code,
                       room_sequence, event_id, created_at
                FROM im.moderation_operations
                WHERE actor_user_id = \(bind: actorID) AND operation_id = \(bind: operationID)
                """).first(decoding: ModerationOperationRow.self) {
                guard prior.matchesRoomControl(command, roomID: roomID) else { return .idempotencyConflict }
                return .idempotent(try prior.result(operationID: command.operationID))
            }
            let retainUntil = try validatedAuditRetention(now: now)
            guard let room = try await sql.raw("""
                SELECT room_shard_id, room_sequence, membership_revision, capacity_profile_id, capacity_class, frozen_at
                FROM im.rooms WHERE room_id = \(bind: roomID) FOR NO KEY UPDATE
                """).first(decoding: ModerationControlRoomRow.self) else { throw ModerationStoreError.roomNotFound }
            guard room.capacityProfileID == capacityProfile.id else { throw ModerationStoreError.corruptPersistenceState }
            switch command.action {
            case .freezeRoom:
                guard room.frozenAt == nil else { return .actionAlreadyInDesiredState }
            case .unfreezeRoom:
                guard room.frozenAt != nil else { return .actionAlreadyInDesiredState }
            default:
                throw ModerationStoreError.unsupportedAction
            }
            guard let admission = try await sql.raw("""
                SELECT eligible_member_count, command_window_limit, command_window_used,
                       shard_lease_id, shard_lease_generation
                FROM im.room_admission WHERE room_id = \(bind: roomID) FOR UPDATE
                """).first(decoding: ModerationAdmissionRow.self),
                let shard = try await sql.raw("""
                SELECT lease_id, generation, valid_until, command_window_limit, command_window_used
                FROM im.shard_admission_pools
                WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID)
                FOR UPDATE
                """).first(decoding: ModerationShardRow.self) else { throw ModerationStoreError.corruptPersistenceState }
            guard admission.shardLeaseID == shard.leaseID, admission.shardLeaseGeneration == shard.generation else { throw ModerationStoreError.corruptPersistenceState }
            let reservation = try CommandAdmissionEvaluator.reserve(profile: capacityProfile.limits, roomState: try admission.state(), shardState: try shard.state(), now: now)
            let nextRoom: RoomAdmissionState; let nextShard: ShardAdmissionState
            switch reservation {
            case .rateLimited(let seconds): return .rateLimited(retryAfterSeconds: seconds)
            case .unavailable(let reason): return .unavailable(reason)
            case .accepted(_, let reservedRoom, let reservedShard): nextRoom = reservedRoom; nextShard = reservedShard
            }
            guard let lease = nextShard.lease, room.roomSequence < Int64.max else { throw ModerationStoreError.corruptPersistenceState }
            let roomSequence = room.roomSequence + 1
            let eventUUID = try persistenceUUID(eventID, invalid: ModerationStoreError.corruptPersistenceState)
            let eventType = command.action == .freezeRoom ? "room.frozen" : "room.unfrozen"
            let frozenAt = command.action == .freezeRoom ? now : nil
            let frozenBy = command.action == .freezeRoom ? actorID : nil
            guard let timestamp = try await sql.raw("""
                UPDATE im.rooms SET room_sequence = \(bind: roomSequence),
                    frozen_at = \(bind: frozenAt), frozen_by_user_id = \(bind: frozenBy)
                WHERE room_id = \(bind: roomID)
                RETURNING \(bind: now)::timestamptz AS created_at
                """).first(decoding: ModerationCommittedTimestampRow.self) else {
                throw ModerationStoreError.corruptPersistenceState
            }
            let createdAtMilliseconds = try gatewayMilliseconds(timestamp.createdAt)
            try await sql.raw("""
                UPDATE im.room_admission SET command_window_used = \(bind: nextRoom.commandWindow.used), shard_lease_id = \(bind: try persistenceUUID(lease.id, invalid: ModerationStoreError.corruptPersistenceState)), shard_lease_generation = \(bind: try persistenceSigned(lease.generation, invalid: ModerationStoreError.corruptPersistenceState)) WHERE room_id = \(bind: roomID)
                """).run()
            try await sql.raw("""
                UPDATE im.shard_admission_pools SET command_window_used = \(bind: lease.commandWindow.used) WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID) AND lease_id = \(bind: try persistenceUUID(lease.id, invalid: ModerationStoreError.corruptPersistenceState)) AND generation = \(bind: try persistenceSigned(lease.generation, invalid: ModerationStoreError.corruptPersistenceState))
                """).run()
            var freezeWire = IMRoomFreezeChangedPayload()
            freezeWire.roomID = roomID.wireBytes
            freezeWire.roomSequence = try persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState)
            freezeWire.isFrozen = command.action == .freezeRoom
            freezeWire.actorUserID = actorID.wireBytes
            freezeWire.serverCreatedAtMs = createdAtMilliseconds
            var roomEventPayload = IMRoomEventPayload()
            roomEventPayload.roomFreezeChanged = freezeWire
            let payloadBytes = try roomEventPayload.serializedDeterministicData()
            try await sql.raw("""
                INSERT INTO im.room_events (event_id, room_id, room_sequence, event_type, actor_user_id, payload, committed_membership_revision, created_at)
                VALUES (\(bind: eventUUID), \(bind: roomID), \(bind: roomSequence), \(bind: eventType), \(bind: actorID), \(bind: payloadBytes), \(bind: room.membershipRevision), \(bind: now))
                """).run()
            try await sql.raw("""
                INSERT INTO im.moderation_operations (actor_user_id, operation_id, room_id, action, target_user_id, message_id, resulting_message_revision, mute_until, reason_code, room_sequence, event_id, created_at) VALUES (\(bind: actorID), \(bind: operationID), \(bind: roomID), \(bind: command.action == .freezeRoom ? "freeze_room" : "unfreeze_room"), NULL, NULL, NULL, NULL, \(bind: command.reasonCode.rawValue), \(bind: roomSequence), \(bind: eventUUID), \(bind: now))
                """).run()
            try await sql.raw("""
                INSERT INTO im.moderation_audit_entries (actor_user_id, operation_id, room_id, action, target_user_id, message_id, reason_code, occurred_at, retain_until) VALUES (\(bind: actorID), \(bind: operationID), \(bind: roomID), \(bind: command.action == .freezeRoom ? "freeze_room" : "unfreeze_room"), NULL, NULL, \(bind: command.reasonCode.rawValue), \(bind: now), \(bind: retainUntil))
                """).run()
            return .applied(try .init(roomID: command.roomID, operationID: command.operationID, action: command.action, targetUserID: nil, messageID: nil, muteUntil: nil, roomSequence: persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState), eventID: eventID, createdAt: timestamp.createdAt))
        }
    }

    private func redact(command: ModerationCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date, isTrustedSafety: Bool = false) async throws -> ModerationOutcome {
        return try await withPostgresTransactionRetry(
            database: database, maximumRetryCount: 0,
            classifyCommitFailure: activationScope != nil, useRoomDeadline: activationScope != nil, existingTransaction: existingMessageModerationTransaction
        ) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ModerationStoreError.corruptPersistenceState }
            let roomID = try persistenceUUID(command.roomID, invalid: ModerationStoreError.corruptPersistenceState)
            let actorID = try persistenceUUID(command.actorUserID, invalid: ModerationStoreError.corruptPersistenceState)
            let operationID = try persistenceUUID(command.operationID, invalid: ModerationStoreError.corruptPersistenceState)
            guard let commandMessageID = command.messageID else { throw ModerationStoreError.corruptPersistenceState }
            let messageID = try persistenceUUID(commandMessageID, invalid: ModerationStoreError.corruptPersistenceState)
            let lockKey = actorID.uuidString + ":" + operationID.uuidString
            if activationScope != nil { try await setRoomActivationSQLTimeouts(.default, sql: sql) }
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: lockKey), 0))").run()
            if let activationScope { try await activationScope.require([roomID], sql: sql) }
            if !existingMessageModerationTransaction, let prior = try await sql.raw("""
                SELECT room_id, action, target_user_id, message_id, resulting_message_revision, mute_until, reason_code,
                       room_sequence, event_id, created_at
                FROM im.moderation_operations
                WHERE actor_user_id = \(bind: actorID) AND operation_id = \(bind: operationID)
                """).first(decoding: ModerationOperationRow.self) {
                guard prior.matchesRedaction(command, roomID: roomID, messageID: messageID) else { return .idempotencyConflict }
                return .idempotent(try prior.result(operationID: command.operationID))
            }
            let retainUntil = try validatedAuditRetention(now: now)
            guard let room = try await sql.raw("""
                SELECT room_shard_id, room_sequence, membership_revision, capacity_profile_id, capacity_class
                FROM im.rooms WHERE room_id = \(bind: roomID) FOR NO KEY UPDATE
                """).first(decoding: ModerationRoomRow.self) else { throw ModerationStoreError.roomNotFound }
            guard room.capacityProfileID == capacityProfile.id else { throw ModerationStoreError.corruptPersistenceState }
            if !isTrustedSafety && !existingMessageModerationTransaction {
                guard let role = try await sql.raw("""
                    SELECT role FROM im.room_memberships
                    WHERE room_id = \(bind: roomID) AND user_id = \(bind: actorID)
                      AND joined_revision <= \(bind: room.membershipRevision)
                      AND (left_revision IS NULL OR left_revision > \(bind: room.membershipRevision))
                    FOR UPDATE
                    """).first(decoding: ModerationRoleRow.self),
                    let roleValue = RoomMembershipRole(rawValue: role.role)
                else { throw ModerationStoreError.actorNotAuthorized }
                try ModerationAuthorization.authorize(actorRole: roleValue, action: command.action, now: now, command: command)
            }
            guard let message = try await sql.raw("""
                SELECT room_id, content_revision, withdrawn_at FROM im.messages
                WHERE message_id = \(bind: messageID) FOR UPDATE
                """).first(decoding: ModerationMessageRow.self), message.roomID == roomID
            else { throw ModerationStoreError.messageNotFound }
            guard message.withdrawnAt == nil else { return .messageAlreadyRedacted }
            if let expectedRevision = command.expectedMessageRevision {
                let expectedRevisionValue = try persistenceSigned(expectedRevision, invalid: ModerationStoreError.corruptPersistenceState)
                guard message.contentRevision == expectedRevisionValue else {
                // 此结果在特权边界有意保持不透明。审核工作器复查租约，
                // 并将过期发现标记为已被取代；绝不处理较新的编辑。
                    return .messageAlreadyRedacted
                }
            }
            guard let admission = try await sql.raw("""
                SELECT eligible_member_count, command_window_limit, command_window_used,
                       shard_lease_id, shard_lease_generation
                FROM im.room_admission WHERE room_id = \(bind: roomID) FOR UPDATE
                """).first(decoding: ModerationAdmissionRow.self),
                let shard = try await sql.raw("""
                SELECT lease_id, generation, valid_until, command_window_limit, command_window_used
                FROM im.shard_admission_pools
                WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID)
                FOR UPDATE
                """).first(decoding: ModerationShardRow.self) else { throw ModerationStoreError.corruptPersistenceState }
            guard admission.shardLeaseID == shard.leaseID, admission.shardLeaseGeneration == shard.generation else { throw ModerationStoreError.corruptPersistenceState }
            let reservation = try CommandAdmissionEvaluator.reserve(profile: capacityProfile.limits, roomState: try admission.state(), shardState: try shard.state(), now: now)
            let nextRoom: RoomAdmissionState; let nextShard: ShardAdmissionState
            switch reservation {
            case .rateLimited(let seconds): return .rateLimited(retryAfterSeconds: seconds)
            case .unavailable(let reason): return .unavailable(reason)
            case .accepted(_, let reservedRoom, let reservedShard): nextRoom = reservedRoom; nextShard = reservedShard
            }
            guard let lease = nextShard.lease, room.roomSequence < Int64.max, message.contentRevision < Int64.max else { throw ModerationStoreError.corruptPersistenceState }
            let roomSequence = room.roomSequence + 1; let messageRevision = message.contentRevision + 1
            let eventUUID = try persistenceUUID(eventID, invalid: ModerationStoreError.corruptPersistenceState)
            let previousProjectionState = try await PostgresMessageProjectionStateRepository()
                .loadCurrentOrMaterialize(
                    messageID: messageID,
                    revision: message.contentRevision,
                    sql: sql
                )
            let redactedProjectionState = try previousProjectionState.state.applyingRemoval(
                revision: persistenceUnsigned(messageRevision, invalid: ModerationStoreError.corruptPersistenceState)
            )
            // 只有响应使用解码后的时间戳；持久化仍保留原始 Date。
            guard let timestamp = try await sql.raw("""
                UPDATE im.rooms SET room_sequence = \(bind: roomSequence) WHERE room_id = \(bind: roomID)
                RETURNING \(bind: now)::timestamptz AS created_at
                """).first(decoding: ModerationCommittedTimestampRow.self) else {
                throw ModerationStoreError.corruptPersistenceState
            }
            let createdAtMilliseconds = try gatewayMilliseconds(timestamp.createdAt)
            try await sql.raw("UPDATE im.messages SET content_revision = \(bind: messageRevision), withdrawn_at = \(bind: now), withdrawn_by_user_id = \(bind: actorID) WHERE message_id = \(bind: messageID)").run()
            // 现有授权许可通过消息撤回失效。此次显式撤销还会防止之后复用引用，
            // 并为保留期清理提供确定性的处置标记。
            try await sql.raw("UPDATE im.message_media_references SET revoked_at = \(bind: now) WHERE message_id = \(bind: messageID) AND revoked_at IS NULL").run()
            try await sql.raw("""
                UPDATE im.room_admission SET command_window_used = \(bind: nextRoom.commandWindow.used), shard_lease_id = \(bind: try persistenceUUID(lease.id, invalid: ModerationStoreError.corruptPersistenceState)), shard_lease_generation = \(bind: try persistenceSigned(lease.generation, invalid: ModerationStoreError.corruptPersistenceState)) WHERE room_id = \(bind: roomID)
                """).run()
            try await sql.raw("""
                UPDATE im.shard_admission_pools SET command_window_used = \(bind: lease.commandWindow.used) WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID) AND lease_id = \(bind: try persistenceUUID(lease.id, invalid: ModerationStoreError.corruptPersistenceState)) AND generation = \(bind: try persistenceSigned(lease.generation, invalid: ModerationStoreError.corruptPersistenceState))
                """).run()
            var tombstoneWire = IMRoomMessageTombstonePayload()
            tombstoneWire.kind = .redacted
            tombstoneWire.roomID = roomID.wireBytes
            tombstoneWire.roomSequence = try persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState)
            tombstoneWire.messageID = messageID.wireBytes
            tombstoneWire.messageRevision = try persistenceUnsigned(messageRevision, invalid: ModerationStoreError.corruptPersistenceState)
            tombstoneWire.actorUserID = actorID.wireBytes
            tombstoneWire.serverCreatedAtMs = createdAtMilliseconds
            var roomEventPayload = IMRoomEventPayload()
            roomEventPayload.messageTombstone = tombstoneWire
            let payloadBytes = try roomEventPayload.serializedDeterministicData()
            try await sql.raw("""
                INSERT INTO im.room_events (event_id, room_id, room_sequence, event_type, actor_user_id, payload, committed_membership_revision, created_at, message_id, message_revision)
                VALUES (\(bind: eventUUID), \(bind: roomID), \(bind: roomSequence), 'message.redacted', \(bind: actorID), \(bind: payloadBytes), \(bind: room.membershipRevision), \(bind: now), \(bind: messageID), \(bind: messageRevision))
                """).run()
            try await PostgresMessageProjectionStateRepository().persist(
                try .init(
                    state: redactedProjectionState,
                    originEventID: previousProjectionState.originEventID,
                    stateEventID: eventUUID,
                    createdAt: now
                ),
                sql: sql
            )
            if !existingMessageModerationTransaction { try await sql.raw("""
                INSERT INTO im.moderation_operations (actor_user_id, operation_id, room_id, action, target_user_id, message_id, resulting_message_revision, mute_until, reason_code, room_sequence, event_id, created_at) VALUES (\(bind: actorID), \(bind: operationID), \(bind: roomID), 'redact_message', NULL, \(bind: messageID), \(bind: messageRevision), NULL, \(bind: command.reasonCode.rawValue), \(bind: roomSequence), \(bind: eventUUID), \(bind: now))
                """).run()
            }
            try await sql.raw("""
                INSERT INTO im.moderation_audit_entries (actor_user_id, operation_id, room_id, action, target_user_id, message_id, reason_code, occurred_at, retain_until) VALUES (\(bind: actorID), \(bind: operationID), \(bind: roomID), 'redact_message', NULL, \(bind: messageID), \(bind: command.reasonCode.rawValue), \(bind: now), \(bind: retainUntil))
                """).run()
            return .applied(try .init(roomID: command.roomID, operationID: command.operationID, action: .redactMessage, targetUserID: nil, messageID: commandMessageID, messageRevision: persistenceUnsigned(messageRevision, invalid: ModerationStoreError.corruptPersistenceState), muteUntil: nil, roomSequence: persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState), eventID: eventID, createdAt: timestamp.createdAt))
        }
    }

    private func removeMember(command: ModerationCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> ModerationOutcome {
        return try await withPostgresTransactionRetry(
            database: database, maximumRetryCount: 0,
            classifyCommitFailure: activationScope != nil, useRoomDeadline: activationScope != nil, existingTransaction: existingMemberAdministrationTransaction
        ) { transaction in
            guard let sql = transaction as? any SQLDatabase,
                  let commandTargetID = command.targetUserID
            else { throw ModerationStoreError.corruptPersistenceState }
            let roomID = try persistenceUUID(command.roomID, invalid: ModerationStoreError.corruptPersistenceState)
            let actorID = try persistenceUUID(command.actorUserID, invalid: ModerationStoreError.corruptPersistenceState)
            let targetID = try persistenceUUID(commandTargetID, invalid: ModerationStoreError.corruptPersistenceState)
            let operationID = try persistenceUUID(command.operationID, invalid: ModerationStoreError.corruptPersistenceState)
            let lockKey = actorID.uuidString + ":" + operationID.uuidString
            if activationScope != nil { try await setRoomActivationSQLTimeouts(.default, sql: sql) }
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: lockKey), 0))").run()
            if let activationScope { try await activationScope.require([roomID], sql: sql) }

            let retainUntil = try validatedAuditRetention(now: now)
            guard let room = try await sql.raw("""
                SELECT room_shard_id, room_sequence, membership_revision, capacity_profile_id, capacity_class
                FROM im.rooms WHERE room_id = \(bind: roomID) FOR NO KEY UPDATE
                """).first(decoding: ModerationRoomRow.self) else { throw ModerationStoreError.roomNotFound }
            guard room.capacityProfileID == capacityProfile.id else { throw ModerationStoreError.corruptPersistenceState }
            guard let actor = try await sql.raw("""
                SELECT role FROM im.room_memberships
                WHERE room_id = \(bind: roomID) AND user_id = \(bind: actorID)
                  AND joined_revision <= \(bind: room.membershipRevision)
                  AND (left_revision IS NULL OR left_revision > \(bind: room.membershipRevision))
                FOR UPDATE
                """).first(decoding: ModerationRoleRow.self),
                let actorRole = RoomMembershipRole(rawValue: actor.role)
            else { throw ModerationStoreError.actorNotAuthorized }
            try ModerationAuthorization.authorize(actorRole: actorRole, configuredPermissions: try await resolvedGroupPermissions(roomID:roomID,role:actorRole,sql:sql), action: .removeMember, now: now, command: command)
            let target = try await sql.raw("""
                SELECT user_id, role FROM im.room_memberships
                WHERE room_id = \(bind: roomID) AND user_id = \(bind: targetID)
                  AND joined_revision <= \(bind: room.membershipRevision)
                  AND (left_revision IS NULL OR left_revision > \(bind: room.membershipRevision))
                ORDER BY joined_revision DESC LIMIT 1 FOR UPDATE
                """).first(decoding: ModerationMemberRow.self)
            guard let target else { return .targetNotMember }
            // 单一且不可转让的所有者是当前 权限模型。
            guard target.role != "owner" else { throw ModerationStoreError.actorNotAuthorized }
            guard let admission = try await sql.raw("""
                SELECT eligible_member_count, command_window_limit, command_window_used,
                       shard_lease_id, shard_lease_generation
                FROM im.room_admission WHERE room_id = \(bind: roomID) FOR UPDATE
                """).first(decoding: ModerationAdmissionRow.self),
                let shard = try await sql.raw("""
                SELECT lease_id, generation, valid_until, command_window_limit, command_window_used
                FROM im.shard_admission_pools
                WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID)
                FOR UPDATE
                """).first(decoding: ModerationShardRow.self) else { throw ModerationStoreError.corruptPersistenceState }
            guard admission.shardLeaseID == shard.leaseID, admission.shardLeaseGeneration == shard.generation,
                  admission.eligibleMemberCount > 1
            else { throw ModerationStoreError.corruptPersistenceState }
            let reservation = try CommandAdmissionEvaluator.reserve(profile: capacityProfile.limits, roomState: try admission.state(), shardState: try shard.state(), now: now)
            guard let group = try await sql.raw("""
                SELECT profile.owner_user_id, profile.title, profile.created_at
                FROM im.group_rooms AS profile JOIN im.rooms AS room USING (room_id)
                WHERE profile.room_id = \(bind: roomID)
                """).first(decoding: ModerationGroupProfileRow.self),
                  let groupCreatedAtMilliseconds = try? gatewayMilliseconds(group.createdAt)
            else { throw ModerationStoreError.corruptPersistenceState }
            let reservedRoom: RoomAdmissionState; let reservedShard: ShardAdmissionState
            switch reservation {
            case .rateLimited(let seconds): return .rateLimited(retryAfterSeconds: seconds)
            case .unavailable(let reason): return .unavailable(reason)
            case .accepted(_, let roomState, let shardState):
                reservedRoom = try .init(eligibleMemberCount: admission.eligibleMemberCount - 1, commandWindow: roomState.commandWindow)
                reservedShard = shardState
            }
            guard let lease = reservedShard.lease, room.membershipRevision < Int64.max, room.roomSequence < Int64.max else { throw ModerationStoreError.corruptPersistenceState }
            let membershipRevision = room.membershipRevision + 1
            let roomSequence = room.roomSequence + 1
            let eventUUID = try persistenceUUID(eventID, invalid: ModerationStoreError.corruptPersistenceState)
            guard let timestamp = try await sql.raw("""
                UPDATE im.rooms SET membership_revision = \(bind: membershipRevision), room_sequence = \(bind: roomSequence)
                WHERE room_id = \(bind: roomID)
                RETURNING \(bind: now)::timestamptz AS created_at
                """).first(decoding: ModerationCommittedTimestampRow.self) else {
                throw ModerationStoreError.corruptPersistenceState
            }
            let createdAtMilliseconds = try gatewayMilliseconds(timestamp.createdAt)
            try await sql.raw("""
                UPDATE im.room_admission SET eligible_member_count = \(bind: admission.eligibleMemberCount - 1), command_window_used = \(bind: reservedRoom.commandWindow.used), shard_lease_id = \(bind: try persistenceUUID(lease.id, invalid: ModerationStoreError.corruptPersistenceState)), shard_lease_generation = \(bind: try persistenceSigned(lease.generation, invalid: ModerationStoreError.corruptPersistenceState)) WHERE room_id = \(bind: roomID)
                """).run()
            try await sql.raw("""
                UPDATE im.shard_admission_pools SET command_window_used = \(bind: lease.commandWindow.used) WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID) AND lease_id = \(bind: try persistenceUUID(lease.id, invalid: ModerationStoreError.corruptPersistenceState)) AND generation = \(bind: try persistenceSigned(lease.generation, invalid: ModerationStoreError.corruptPersistenceState))
                """).run()
            try await sql.raw("UPDATE im.room_memberships SET left_revision = \(bind: membershipRevision) WHERE room_id = \(bind: roomID) AND user_id = \(bind: targetID) AND left_revision IS NULL").run()
            var membershipWire = IMGroupMembershipChangedPayload()
            membershipWire.roomID = roomID.wireBytes
            membershipWire.action = .remove
            membershipWire.targetUserID = targetID.wireBytes
            membershipWire.membershipRevision = try persistenceUnsigned(membershipRevision, invalid: ModerationStoreError.corruptPersistenceState)
            membershipWire.ownerUserID = group.ownerUserID.wireBytes
            membershipWire.title = group.title
            membershipWire.capacityClass = RealtimeWirePrimitivesCodec.encode(capacityClass: room.capacityClass)
            membershipWire.createdAtMs = groupCreatedAtMilliseconds
            membershipWire.roomSequence = try persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState)
            membershipWire.actorUserID = actorID.wireBytes
            membershipWire.serverCreatedAtMs = createdAtMilliseconds
            membershipWire.moderationReasonCode = command.reasonCode.rawValue
            var roomEventPayload = IMRoomEventPayload()
            roomEventPayload.membershipChanged = membershipWire
            let roomPayloadBytes = try roomEventPayload.serializedDeterministicData()
            var personalEventPayload = IMPersonalSyncPayload()
            personalEventPayload.membershipChanged = membershipWire
            let personalPayloadBytes = try personalEventPayload.serializedDeterministicData()
            try await sql.raw("""
                INSERT INTO im.room_events (event_id, room_id, room_sequence, event_type, actor_user_id, payload, committed_membership_revision, created_at)
                VALUES (\(bind: eventUUID), \(bind: roomID), \(bind: roomSequence), 'membership_changed', \(bind: actorID), \(bind: roomPayloadBytes), \(bind: membershipRevision), \(bind: now))
                """).run()
            try await sql.raw("""
                INSERT INTO im.user_state_event_outbox
                    (source_event_id, user_id, projection_kind, payload, created_at, next_attempt_at, source_room_id)
                SELECT event_id, \(bind: targetID), 'membership', \(bind: personalPayloadBytes), created_at, created_at, room_id
                FROM im.room_events WHERE event_id = \(bind: eventUUID)
                """).run()

            try await sql.raw("INSERT INTO im.moderation_audit_entries (actor_user_id, operation_id, room_id, action, target_user_id, message_id, reason_code, occurred_at, retain_until) VALUES (\(bind: actorID), \(bind: operationID), \(bind: roomID), 'remove_member', \(bind: targetID), NULL, \(bind: command.reasonCode.rawValue), \(bind: now), \(bind: retainUntil))").run()
            return .applied(try .init(roomID: command.roomID, operationID: command.operationID, action: .removeMember, targetUserID: commandTargetID, messageID: nil, membershipRevision: persistenceUnsigned(membershipRevision, invalid: ModerationStoreError.corruptPersistenceState), muteUntil: nil, roomSequence: persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState), eventID: eventID, createdAt: timestamp.createdAt))
        }
    }

    private func mute(command: ModerationCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> ModerationOutcome {
        if let muteUntil = command.muteUntil, !postgresTimestampCanEncode(muteUntil) {
            throw ModerationValidationError.invalidMuteExpiry
        }
        return try await withPostgresTransactionRetry(
            database: database, maximumRetryCount: 0,
            classifyCommitFailure: activationScope != nil, useRoomDeadline: activationScope != nil, existingTransaction: existingMemberAdministrationTransaction
        ) { transaction in
            guard let sql = transaction as? any SQLDatabase,
                  let commandTargetID = command.targetUserID,
                  let commandMuteUntil = command.muteUntil
            else { throw ModerationStoreError.corruptPersistenceState }
            let roomID = try persistenceUUID(command.roomID, invalid: ModerationStoreError.corruptPersistenceState)
            let actorID = try persistenceUUID(command.actorUserID, invalid: ModerationStoreError.corruptPersistenceState)
            let operationID = try persistenceUUID(command.operationID, invalid: ModerationStoreError.corruptPersistenceState)
            let targetID = try persistenceUUID(commandTargetID, invalid: ModerationStoreError.corruptPersistenceState)
            let lockKey = actorID.uuidString + ":" + operationID.uuidString
            if activationScope != nil { try await setRoomActivationSQLTimeouts(.default, sql: sql) }
            try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: lockKey), 0))").run()
            if let activationScope { try await activationScope.require([roomID], sql: sql) }

            let retainUntil = try validatedAuditRetention(now: now)
            guard postgresTimestampPrecedes(now, commandMuteUntil) else { throw ModerationValidationError.invalidMuteExpiry }
            guard let room = try await sql.raw("""
                SELECT room_shard_id, room_sequence, membership_revision, capacity_profile_id, capacity_class
                FROM im.rooms WHERE room_id = \(bind: roomID) FOR NO KEY UPDATE
                """).first(decoding: ModerationRoomRow.self) else { throw ModerationStoreError.roomNotFound }
            guard room.capacityProfileID == capacityProfile.id else { throw ModerationStoreError.corruptPersistenceState }
            guard let role = try await sql.raw("""
                SELECT role FROM im.room_memberships
                WHERE room_id = \(bind: roomID) AND user_id = \(bind: actorID)
                  AND joined_revision <= \(bind: room.membershipRevision)
                  AND (left_revision IS NULL OR left_revision > \(bind: room.membershipRevision))
                FOR UPDATE
                """).first(decoding: ModerationRoleRow.self),
                let roleValue = RoomMembershipRole(rawValue: role.role)
            else { throw ModerationStoreError.actorNotAuthorized }
            try ModerationAuthorization.authorize(actorRole: roleValue, configuredPermissions: try await resolvedGroupPermissions(roomID:roomID,role:roleValue,sql:sql), action: command.action, now: now, command: command)
            let targetIsMember = try await sql.raw("""
                SELECT EXISTS (
                    SELECT 1 FROM im.room_memberships
                    WHERE room_id = \(bind: roomID) AND user_id = \(bind: targetID)
                      AND joined_revision <= \(bind: room.membershipRevision)
                      AND (left_revision IS NULL OR left_revision > \(bind: room.membershipRevision))
                ) AS value
                """).first(decoding: ModerationBooleanRow.self)?.value ?? false
            guard targetIsMember else { return .targetNotMember }
            if let activeMute = try await sql.raw("SELECT mute_until >= \(bind: commandMuteUntil) AS value FROM im.room_member_mutes WHERE room_id = \(bind: roomID) AND user_id = \(bind: targetID) FOR UPDATE").first(decoding: ModerationBooleanRow.self), activeMute.value {
                return .actionAlreadyInDesiredState
            }
            guard let admission = try await sql.raw("""
                SELECT eligible_member_count, command_window_limit, command_window_used,
                       shard_lease_id, shard_lease_generation
                FROM im.room_admission WHERE room_id = \(bind: roomID) FOR UPDATE
                """).first(decoding: ModerationAdmissionRow.self),
                let shard = try await sql.raw("""
                SELECT lease_id, generation, valid_until, command_window_limit, command_window_used
                FROM im.shard_admission_pools
                WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID)
                FOR UPDATE
                """).first(decoding: ModerationShardRow.self) else { throw ModerationStoreError.corruptPersistenceState }
            guard admission.shardLeaseID == shard.leaseID, admission.shardLeaseGeneration == shard.generation else { throw ModerationStoreError.corruptPersistenceState }
            let reservation = try CommandAdmissionEvaluator.reserve(profile: capacityProfile.limits, roomState: try admission.state(), shardState: try shard.state(), now: now)
            let nextRoom: RoomAdmissionState; let nextShard: ShardAdmissionState
            switch reservation {
            case .rateLimited(let seconds): return .rateLimited(retryAfterSeconds: seconds)
            case .unavailable(let reason): return .unavailable(reason)
            case .accepted(_, let reservedRoom, let reservedShard): nextRoom = reservedRoom; nextShard = reservedShard
            }
            guard let lease = nextShard.lease, room.roomSequence < Int64.max else { throw ModerationStoreError.corruptPersistenceState }
            let roomSequence = room.roomSequence + 1
            let eventUUID = try persistenceUUID(eventID, invalid: ModerationStoreError.corruptPersistenceState)
            guard let timestamp = try await sql.raw("""
                UPDATE im.rooms SET room_sequence = \(bind: roomSequence) WHERE room_id = \(bind: roomID)
                RETURNING \(bind: now)::timestamptz AS created_at, \(bind: commandMuteUntil)::timestamptz AS mute_until
                """).first(decoding: ModerationMuteTimestampRow.self) else {
                throw ModerationStoreError.corruptPersistenceState
            }
            let createdAtMilliseconds = try gatewayMilliseconds(timestamp.createdAt)
            let muteUntilMilliseconds = try gatewayMilliseconds(timestamp.muteUntil)
            try await sql.raw("""
                INSERT INTO im.room_member_mutes (room_id, user_id, mute_until, actor_user_id, operation_id, created_at)
                VALUES (\(bind: roomID), \(bind: targetID), \(bind: commandMuteUntil), \(bind: actorID), \(bind: operationID), \(bind: now))
                ON CONFLICT (room_id, user_id) DO UPDATE
                SET mute_until = EXCLUDED.mute_until, actor_user_id = EXCLUDED.actor_user_id,
                    operation_id = EXCLUDED.operation_id, created_at = EXCLUDED.created_at
                """).run()
            try await sql.raw("""
                UPDATE im.room_admission SET command_window_used = \(bind: nextRoom.commandWindow.used), shard_lease_id = \(bind: try persistenceUUID(lease.id, invalid: ModerationStoreError.corruptPersistenceState)), shard_lease_generation = \(bind: try persistenceSigned(lease.generation, invalid: ModerationStoreError.corruptPersistenceState)) WHERE room_id = \(bind: roomID)
                """).run()
            try await sql.raw("""
                UPDATE im.shard_admission_pools SET command_window_used = \(bind: lease.commandWindow.used) WHERE room_shard_id = \(bind: room.roomShardID) AND capacity_profile_id = \(bind: room.capacityProfileID) AND lease_id = \(bind: try persistenceUUID(lease.id, invalid: ModerationStoreError.corruptPersistenceState)) AND generation = \(bind: try persistenceSigned(lease.generation, invalid: ModerationStoreError.corruptPersistenceState))
                """).run()
            var mutedWire = IMRoomMemberMutedPayload()
            mutedWire.roomID = roomID.wireBytes
            mutedWire.roomSequence = try persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState)
            mutedWire.actorUserID = actorID.wireBytes
            mutedWire.targetUserID = targetID.wireBytes
            mutedWire.muteUntilMs = muteUntilMilliseconds
            mutedWire.serverCreatedAtMs = createdAtMilliseconds
            var roomEventPayload = IMRoomEventPayload()
            roomEventPayload.memberMuted = mutedWire
            let payloadBytes = try roomEventPayload.serializedDeterministicData()
            try await sql.raw("""
                INSERT INTO im.room_events (event_id, room_id, room_sequence, event_type, actor_user_id, payload, committed_membership_revision, created_at)
                VALUES (\(bind: eventUUID), \(bind: roomID), \(bind: roomSequence), 'member.muted', \(bind: actorID), \(bind: payloadBytes), \(bind: room.membershipRevision), \(bind: now))
                """).run()

            try await sql.raw("""
                INSERT INTO im.moderation_audit_entries (actor_user_id, operation_id, room_id, action, target_user_id, message_id, reason_code, occurred_at, retain_until) VALUES (\(bind: actorID), \(bind: operationID), \(bind: roomID), 'mute_member', \(bind: targetID), NULL, \(bind: command.reasonCode.rawValue), \(bind: now), \(bind: retainUntil))
                """).run()
            return .applied(try .init(roomID: command.roomID, operationID: command.operationID, action: .muteMember, targetUserID: commandTargetID, messageID: nil, muteUntil: timestamp.muteUntil, roomSequence: persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState), eventID: eventID, createdAt: timestamp.createdAt))
        }
    }
}

private struct ModerationCommittedTimestampRow: Decodable {
    let createdAt: Date
    enum CodingKeys: String, CodingKey { case createdAt = "created_at" }
}

private struct ModerationMuteTimestampRow: Decodable {
    let createdAt: Date
    let muteUntil: Date
    enum CodingKeys: String, CodingKey {
        case createdAt = "created_at"
        case muteUntil = "mute_until"
    }
}

private struct ModerationRoomRow: Decodable { let roomShardID: String; let roomSequence: Int64; let membershipRevision: Int64; let capacityProfileID: String; let capacityClass: GroupCapacityClass; enum CodingKeys: String, CodingKey { case roomShardID = "room_shard_id", roomSequence = "room_sequence", membershipRevision = "membership_revision", capacityProfileID = "capacity_profile_id", capacityClass = "capacity_class" } }
private struct ModerationControlRoomRow: Decodable { let roomShardID: String; let roomSequence: Int64; let membershipRevision: Int64; let capacityProfileID: String; let capacityClass: GroupCapacityClass; let frozenAt: Date?; enum CodingKeys: String, CodingKey { case roomShardID = "room_shard_id", roomSequence = "room_sequence", membershipRevision = "membership_revision", capacityProfileID = "capacity_profile_id", capacityClass = "capacity_class", frozenAt = "frozen_at" } }
private struct ModerationRoleRow: Decodable { let role: String }
private struct ModerationBooleanRow: Decodable { let value: Bool }
private struct ModerationMessageRow: Decodable { let roomID: UUID; let contentRevision: Int64; let withdrawnAt: Date?; enum CodingKeys: String, CodingKey { case roomID = "room_id", contentRevision = "content_revision", withdrawnAt = "withdrawn_at" } }
private struct ModerationMemberRow: Decodable { let userID: UUID; let role: String; enum CodingKeys: String, CodingKey { case userID = "user_id", role } }
private struct ModerationOperationRow: Decodable {
    let muteMatches: Bool?
    let roomID: UUID; let action: String; let targetUserID: UUID?; let messageID: UUID?; let resultingMessageRevision: Int64?; let resultingMembershipRevision: Int64?; let muteUntil: Date?; let reasonCode: String; let roomSequence: Int64; let eventID: UUID; let createdAt: Date
    enum CodingKeys: String, CodingKey { case muteMatches = "mute_matches", roomID = "room_id", action, targetUserID = "target_user_id", messageID = "message_id", resultingMessageRevision = "resulting_message_revision", resultingMembershipRevision = "resulting_membership_revision", muteUntil = "mute_until", reasonCode = "reason_code", roomSequence = "room_sequence", eventID = "event_id", createdAt = "created_at" }
    func matchesRedaction(_ command: ModerationCommand, roomID: UUID, messageID: UUID) -> Bool { self.roomID == roomID && action == "redact_message" && command.action == .redactMessage && targetUserID == nil && self.messageID == messageID && muteUntil == nil && reasonCode == command.reasonCode.rawValue }
    func matchesRoomControl(_ command: ModerationCommand, roomID: UUID) -> Bool {
        let expectedAction = command.action == .freezeRoom ? "freeze_room" : "unfreeze_room"
        return self.roomID == roomID && action == expectedAction && targetUserID == nil && messageID == nil && resultingMessageRevision == nil && muteUntil == nil && reasonCode == command.reasonCode.rawValue
    }
    func result(operationID: ModerationOperationID) throws -> ModerationResult {
        guard postgresTimestampCanEncode(createdAt), muteUntil.map(postgresTimestampCanEncode) ?? true else { throw ModerationStoreError.corruptPersistenceState }
        switch action {
        case "redact_message":
            guard targetUserID == nil, let messageID, let resultingMessageRevision, muteUntil == nil else { throw ModerationStoreError.corruptPersistenceState }
            return try .init(roomID: .init(roomID.uuidString), operationID: operationID, action: .redactMessage, targetUserID: nil, messageID: .init(messageID.uuidString), messageRevision: persistenceUnsigned(resultingMessageRevision, invalid: ModerationStoreError.corruptPersistenceState), muteUntil: nil, roomSequence: persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState), eventID: .init(eventID.uuidString), createdAt: createdAt)
        case "freeze_room", "unfreeze_room":
            guard targetUserID == nil, messageID == nil, resultingMessageRevision == nil, muteUntil == nil else { throw ModerationStoreError.corruptPersistenceState }
            return try .init(roomID: .init(roomID.uuidString), operationID: operationID, action: action == "freeze_room" ? .freezeRoom : .unfreezeRoom, targetUserID: nil, messageID: nil, muteUntil: nil, roomSequence: persistenceUnsigned(roomSequence, invalid: ModerationStoreError.corruptPersistenceState), eventID: .init(eventID.uuidString), createdAt: createdAt)
        default:
            throw ModerationStoreError.corruptPersistenceState
        }
    }
}
private struct ModerationAdmissionRow { let eligibleMemberCount: Int; let commandWindowLimit: Int; let commandWindowUsed: Int; let shardLeaseID: UUID; let shardLeaseGeneration: Int64 }
extension ModerationAdmissionRow: Decodable { enum CodingKeys: String, CodingKey { case eligibleMemberCount = "eligible_member_count", commandWindowLimit = "command_window_limit", commandWindowUsed = "command_window_used", shardLeaseID = "shard_lease_id", shardLeaseGeneration = "shard_lease_generation" }; func state() throws -> RoomAdmissionState { try .init(eligibleMemberCount: eligibleMemberCount, commandWindow: .init(limit: commandWindowLimit, used: commandWindowUsed)) } }
private struct ModerationShardRow { let leaseID: UUID; let generation: Int64; let validUntil: Date; let commandWindowLimit: Int; let commandWindowUsed: Int; }
extension ModerationShardRow: Decodable { enum CodingKeys: String, CodingKey { case leaseID = "lease_id", generation, validUntil = "valid_until", commandWindowLimit = "command_window_limit", commandWindowUsed = "command_window_used" }; func state() throws -> ShardAdmissionState { try .init(lease: .init(id: .init(leaseID.uuidString), generation: persistenceUnsigned(generation, invalid: ModerationStoreError.corruptPersistenceState), validUntil: validUntil, commandWindow: .init(limit: commandWindowLimit, used: commandWindowUsed))) } }

private struct ModerationGroupProfileRow: Decodable {
    let ownerUserID: UUID
    let title: String
    let createdAt: Date
    enum CodingKeys: String, CodingKey {
        case ownerUserID = "owner_user_id", title, createdAt = "created_at"
    }
}
