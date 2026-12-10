import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import IMRealtimeProtocol
import SQLKit

/// 可变的群控制项与消息共享同一条有序事件流。
///
/// 尤其是策略或角色变更，绝不会在没有房间事件与投递计划的情况下提交。
/// 消费方必须使用来源房间序号而不是接收者的个人同步游标来排列这些效果。
public struct PostgresGroupCapabilitiesStore: GroupCapabilitiesStore {
    private let database: any Database
    private let activationScope: RoomActivationWriteScope?
    private var usesCapabilityTransaction = false
    private var capabilityDeadline: Date?
    private var capabilityClock: @Sendable () -> Date = Date.init
    func usingGroupCapabilityTransaction(expiresAt: Date, clock: @escaping @Sendable () -> Date) -> Self {
        var copy=self;copy.usesCapabilityTransaction=true;copy.capabilityDeadline=expiresAt;copy.capabilityClock=clock;return copy
    }
    private func requireCapabilityDeadline() throws {
        if let deadline=capabilityDeadline,capabilityClock()>=deadline { throw GroupCapabilityExecutionError.admissionExpired }
    }
    /// 组合数据库。
    ///
    /// - Parameter database: 存放房间、成员、置顶与策略状态的数据库。
    public init(database: any Database) {
        self.database = database
        activationScope = nil
    }

    public init(database: any Database, activationScope: RoomActivationWriteScope) {
        self.database = database
        self.activationScope = activationScope
    }

    /// Group avatars belong to the room. Only its structural owner may bind one;
    /// upload authorization alone never grants this mutation. All effects are atomic.
    /// The authenticated control boundary validates account/device state; this owner
    /// database does not require a replica of control-domain profiles or devices.
    public func setAvatar(actorUserID: UserID, command: GroupAvatarCommand,
                          capacityProfile: CapacityProfile, eventID: EventID,
                          now: Date) async throws -> GroupCapabilitiesOutcome<GroupAvatarChange> {
        guard let activationScope else { throw RoomActorStateError.activationChanged }
        return try await groupTransaction(database, withinTransaction: usesCapabilityTransaction, classifyCommitFailure: true) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let ids = try groupIDs(actorUserID, command.operationID, command.roomID)
            let requested = command.mutation.mediaID?.uuidValue
            try await setRoomActivationSQLTimeouts(.default, sql: sql)
            try await groupLock(actor: ids.actor, operation: ids.operation, sql: sql)
            try await activationScope.require([ids.room], sql: sql)
            if let prior = try await sql.raw("""
                SELECT room_id,requested_media_id,expected_revision,resulting_revision,room_sequence,created_at
                FROM im.resource_group_avatar_operations WHERE actor_user_id=\(bind:ids.actor) AND operation_id=\(bind:ids.operation)
                """).first(decoding: GroupAvatarOperationRow.self) {
                guard prior.roomID == ids.room, prior.mediaID == requested,
                      try persistenceUnsigned(prior.expectedRevision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState) == command.expectedRevision else { return .idempotencyConflict }
                return .idempotent(try prior.value())
            }
            if let closed = try await sql.raw("""
                SELECT room_id,requested_media_id,expected_revision FROM im.resource_group_avatar_closures
                WHERE actor_user_id=\(bind:ids.actor) AND operation_id=\(bind:ids.operation)
                """).first(decoding: GroupAvatarClosureRow.self) {
                guard closed.matches(command) else { return .idempotencyConflict }
                throw GroupCapabilitiesStoreError.operationClosed
            }
            guard postgresTimestampCanEncode(now) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let context = try await prepare(room: ids.room, actor: ids.actor, required: .owner,
                capacityProfile: capacityProfile, now: now, sql: sql)
            guard try await sql.raw("""
                SELECT 1 FROM im.group_rooms g JOIN im.rooms r USING(room_id)
                WHERE g.room_id=\(bind:ids.room) AND g.owner_user_id=\(bind:ids.actor) AND r.frozen_at IS NULL
                """).first() != nil else { throw GroupCapabilitiesStoreError.actorNotAuthorized }
            let current = try await sql.raw("SELECT media_id,revision FROM im.resource_group_avatars WHERE room_id=\(bind:ids.room) FOR UPDATE")
                .first(decoding: GroupAvatarBindingRow.self)
            let revision = current?.revision ?? 0
            guard try persistenceUnsigned(revision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState) == command.expectedRevision else { return .revisionConflict }
            guard revision < Int64.max else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            // Binding and GC share exact media locks, always in canonical order.
            for id in Set([current?.mediaID, requested].compactMap { $0 }).sorted(by: { $0.uuidString < $1.uuidString }) {
                guard try await sql.raw("SELECT 1 FROM im.media_objects WHERE media_id=\(bind:id) FOR UPDATE").first() != nil
                else { throw GroupCapabilitiesStoreError.resourceUnavailable }
            }
            // Queueing and media-lock waits can outlive an upload's bind window.
            // The same fresh observation protects byte capabilities issued before
            // the room lock from an early GC after replacement/removal.
            let bindingObservedAt = max(now, try await roomActivationDatabaseClock(sql: sql))
            guard let retireAfter = postgresFutureTimestamp(now: bindingObservedAt, interval: 120)
            else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            if let requested {
                guard try await sql.raw("""
                    SELECT 1 FROM im.media_objects m JOIN im.resource_catalog c USING(media_id)
                    JOIN im.resource_blob_placements p ON p.media_id=c.media_id AND p.generation=c.generation AND p.state='active'
                    WHERE m.media_id=\(bind:requested) AND m.state='available' AND m.content_type LIKE 'image/%'
                      AND c.home_kind='room' AND c.home_id=\(bind:ids.room) AND c.usage_kind='group_avatar'
                      AND ((m.owner_user_id=\(bind:ids.actor) AND m.expires_at>\(bind:bindingObservedAt)) OR m.media_id=\(bind:current?.mediaID))
                      AND (SELECT count(*) FROM im.resource_variants v WHERE v.media_id=c.media_id
                        AND v.generation=c.generation AND v.recipe='avatar' AND v.recipe_version=1
                        AND v.size IN (128,256) AND v.state='ready')=2
                    """).first() != nil else { throw GroupCapabilitiesStoreError.resourceUnavailable }
            }
            let next = revision + 1
            try requireCapabilityDeadline()
            let nextUnsigned = try persistenceUnsigned(next, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)
            let committed = try await commit(room: ids.room, context: context, actor: ids.actor, eventID: eventID,
                eventType: "group.avatar_changed", buildPayload: { roomSequence, serverCreatedAtMs in
                    var wire = IMRoomGroupAvatarChangedPayload()
                    wire.roomID = ids.room.wireBytes
                    wire.revision = nextUnsigned
                    wire.roomSequence = roomSequence
                    wire.serverCreatedAtMs = serverCreatedAtMs
                    var envelope = IMRoomEventPayload()
                    envelope.groupAvatarChanged = wire
                    return envelope
                }, now: now, sql: sql)
            try await sql.raw("""
                INSERT INTO im.resource_group_avatars(room_id,media_id,revision,updated_by_user_id,updated_at)
                VALUES(\(bind:ids.room),\(bind:requested),\(bind:next),\(bind:ids.actor),\(bind:now))
                ON CONFLICT(room_id) DO UPDATE SET media_id=EXCLUDED.media_id,revision=EXCLUDED.revision,
                    updated_by_user_id=EXCLUDED.updated_by_user_id,updated_at=EXCLUDED.updated_at
                """).run()
            if let previous = current?.mediaID, previous != requested {
                // Existing byte capabilities live at most 120 seconds. Release the
                // binding now, but keep the old object through that bounded interval.
                try await sql.raw("UPDATE im.media_objects SET expires_at=GREATEST(expires_at,\(bind:retireAfter)) WHERE media_id=\(bind:previous)").run()
            }
            try await sql.raw("""
                INSERT INTO im.resource_group_avatar_operations(actor_user_id,operation_id,room_id,requested_media_id,
                    expected_revision,resulting_revision,room_sequence,event_id,created_at)
                VALUES(\(bind:ids.actor),\(bind:ids.operation),\(bind:ids.room),\(bind:requested),\(bind:revision),\(bind:next),
                    \(bind:committed.sequence),\(bind:committed.eventID),\(bind:now))
                """).run()
            return .applied(try .init(state: .init(roomID: command.roomID, mediaID: command.mutation.mediaID,
                revision: persistenceUnsigned(next, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)), roomSequence: persistenceUnsigned(committed.sequence, invalid: GroupCapabilitiesStoreError.corruptPersistenceState), updatedAt: committed.createdAt))
        }
    }

    /// Recovery is scoped to the authenticated actor's command and needs no
    /// current membership. It neither reads nor mutates another actor's avatar.
    public func recoverAvatar(actorUserID: UserID, request: GroupAvatarRecoveryRequest) async throws -> GroupAvatarRecoveryResult {
        guard let activationScope else { throw RoomActorStateError.activationChanged }
        return try await withRoomScopedTransaction(database: database) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let command = request.command, ids = try groupIDs(actorUserID, request.command.operationID, request.command.roomID)
            try await groupLock(actor: ids.actor, operation: ids.operation, sql: sql)
            try await activationScope.require([ids.room], sql: sql)
            if let prior = try await sql.raw("""
                SELECT room_id,requested_media_id,expected_revision,resulting_revision,room_sequence,created_at
                FROM im.resource_group_avatar_operations WHERE actor_user_id=\(bind:ids.actor) AND operation_id=\(bind:ids.operation)
                """).first(decoding: GroupAvatarOperationRow.self) {
                guard prior.roomID == ids.room, prior.mediaID == command.mutation.mediaID?.uuidValue,
                      try persistenceUnsigned(prior.expectedRevision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState) == command.expectedRevision else { return .idempotencyConflict }
                return .committed(try prior.value())
            }
            if let closed = try await sql.raw("""
                SELECT room_id,requested_media_id,expected_revision FROM im.resource_group_avatar_closures
                WHERE actor_user_id=\(bind:ids.actor) AND operation_id=\(bind:ids.operation)
                """).first(decoding: GroupAvatarClosureRow.self) {
                return closed.matches(command) ? .closed : .idempotencyConflict
            }
            guard request.action == .closeIfAbsent else { return .unresolved }
            try await sql.raw("""
                INSERT INTO im.resource_group_avatar_closures(actor_user_id,operation_id,room_id,requested_media_id,expected_revision,closed_at)
                VALUES(\(bind:ids.actor),\(bind:ids.operation),\(bind:ids.room),\(bind:command.mutation.mediaID?.uuidValue),
                    \(bind:try persistenceSigned(command.expectedRevision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)),clock_timestamp())
                """).run()
            return .closed
        }
    }

    /// 设置置顶消息。
    ///
    /// - Parameters:
    ///   - actorUserID: 发起操作的用户。
    ///   - command: 置顶消息命令。
    ///   - capacityProfile: 本次命令使用的容量档位。
    ///   - eventID: 命令幂等标识。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 置顶结果。
    /// - Throws: 无权限、状态冲突或持久化失败时抛出。
    public func setPinnedMessage(actorUserID: UserID, command: PinnedMessageCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> GroupCapabilitiesOutcome<PinnedMessage> {
        return try await groupTransaction(database, withinTransaction: usesCapabilityTransaction, classifyCommitFailure: activationScope != nil) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let ids = try groupIDs(actorUserID, command.operationID, command.roomID, command.messageID)
            guard let messageID = ids.target else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            if activationScope != nil { try await setRoomActivationSQLTimeouts(.default, sql: sql) }
            try await groupLock(actor: ids.actor, operation: ids.operation, sql: sql)
            if let activationScope { try await activationScope.require([ids.room], sql: sql) }
            guard postgresTimestampCanEncode(now) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let context = try await prepare(room: ids.room, actor: ids.actor, required: .permission(.pinMessages), capacityProfile: capacityProfile, now: now, sql: sql)
            guard let message = try await sql.raw("""
                SELECT message.room_id, message.withdrawn_at
                FROM im.messages AS message
                JOIN im.rooms AS room ON room.room_id = message.room_id
                WHERE message.message_id = \(bind: messageID)
                  AND message.room_id = \(bind: ids.room)
                  AND (\(forwardSourceVisibility(actorID: ids.actor)))
                FOR UPDATE OF message
                """).first(decoding: GroupMessageRow.self), message.roomID == ids.room else { throw GroupCapabilitiesStoreError.messageNotFound }
            guard message.withdrawnAt == nil else { throw GroupCapabilitiesStoreError.messageWithdrawn }
            let exists = try await sql.raw("SELECT EXISTS (SELECT 1 FROM im.room_pinned_messages WHERE room_id = \(bind: ids.room) AND message_id = \(bind: messageID)) AS value").first(decoding: GroupBoolRow.self)?.value ?? false
            guard exists != command.isPinned else { return .alreadyInDesiredState }
            try requireCapabilityDeadline()
            let committed = try await commit(room: ids.room, context: context, actor: ids.actor, eventID: eventID, eventType: "message.pinned_changed", buildPayload: { roomSequence, serverCreatedAtMs in
                var wire = IMRoomPinnedMessageChangedPayload()
                wire.roomID = ids.room.wireBytes
                wire.messageID = messageID.wireBytes
                wire.isPinned = command.isPinned
                wire.actorUserID = ids.actor.wireBytes
                wire.roomSequence = roomSequence
                wire.serverCreatedAtMs = serverCreatedAtMs
                var envelope = IMRoomEventPayload()
                envelope.pinnedMessageChanged = wire
                return envelope
            }, now: now, sql: sql)
            if command.isPinned { try await sql.raw("INSERT INTO im.room_pinned_messages (room_id, message_id, pinned_by_user_id, pinned_at) VALUES (\(bind: ids.room), \(bind: messageID), \(bind: ids.actor), \(bind: now))").run() }
            else { try await sql.raw("DELETE FROM im.room_pinned_messages WHERE room_id = \(bind: ids.room) AND message_id = \(bind: messageID)").run() }
            return .applied(try .init(roomID: command.roomID, messageID: command.messageID, isPinned: command.isPinned, roomSequence: persistenceUnsigned(committed.sequence, invalid: GroupCapabilitiesStoreError.corruptPersistenceState), updatedAt: committed.createdAt))
        }
    }

    /// 设置群公告。
    ///
    /// - Parameters:
    ///   - actorUserID: 发起操作的用户。
    ///   - command: 群公告命令。
    ///   - capacityProfile: 本次命令使用的容量档位。
    ///   - eventID: 命令幂等标识。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 公告结果。
    /// - Throws: 无权限、状态冲突或持久化失败时抛出。
    public func setAnnouncement(actorUserID: UserID, command: GroupAnnouncementCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> GroupCapabilitiesOutcome<GroupAnnouncement> {
        return try await groupTransaction(database, withinTransaction: usesCapabilityTransaction, classifyCommitFailure: activationScope != nil) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let ids = try groupIDs(actorUserID, command.operationID, command.roomID)
            if activationScope != nil { try await setRoomActivationSQLTimeouts(.default, sql: sql) }
            try await groupLock(actor: ids.actor, operation: ids.operation, sql: sql)
            if let activationScope { try await activationScope.require([ids.room], sql: sql) }
            guard postgresTimestampCanEncode(now) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let context = try await prepare(room: ids.room, actor: ids.actor, required: .permission(.manageAnnouncements), capacityProfile: capacityProfile, now: now, sql: sql)
            let current = try await sql.raw("SELECT revision FROM im.group_announcements WHERE room_id = \(bind: ids.room) FOR UPDATE").first(decoding: GroupRevisionRow.self)?.revision ?? 0
            guard try persistenceUnsigned(current, invalid: GroupCapabilitiesStoreError.corruptPersistenceState) == command.expectedRevision else { return .revisionConflict }
            guard current < Int64.max else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let revision = current + 1
            try requireCapabilityDeadline()
            let revisionUnsigned = try persistenceUnsigned(revision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)
            let committed = try await commit(room: ids.room, context: context, actor: ids.actor, eventID: eventID, eventType: "group.announcement_changed", buildPayload: { roomSequence, serverCreatedAtMs in
                var wire = IMRoomAnnouncementChangedPayload()
                wire.roomID = ids.room.wireBytes
                wire.body = command.body
                wire.revision = revisionUnsigned
                wire.actorUserID = ids.actor.wireBytes
                wire.roomSequence = roomSequence
                wire.serverCreatedAtMs = serverCreatedAtMs
                var envelope = IMRoomEventPayload()
                envelope.announcementChanged = wire
                return envelope
            }, now: now, sql: sql)
            try await sql.raw("INSERT INTO im.group_announcements (room_id, body, revision, updated_by_user_id, updated_at) VALUES (\(bind: ids.room), \(bind: command.body), \(bind: revision), \(bind: ids.actor), \(bind: now)) ON CONFLICT (room_id) DO UPDATE SET body = EXCLUDED.body, revision = EXCLUDED.revision, updated_by_user_id = EXCLUDED.updated_by_user_id, updated_at = EXCLUDED.updated_at").run()
            return .applied(try .init(roomID: command.roomID, body: command.body, revision: persistenceUnsigned(revision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState), roomSequence: persistenceUnsigned(committed.sequence, invalid: GroupCapabilitiesStoreError.corruptPersistenceState), updatedAt: committed.createdAt))
        }
    }

    /// 设置角色权限。
    ///
    /// - Parameters:
    ///   - actorUserID: 发起操作的用户。
    ///   - command: 角色权限命令。
    ///   - capacityProfile: 本次命令使用的容量档位。
    ///   - eventID: 命令幂等标识。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 权限变更结果。
    /// - Throws: 无权限、修订冲突或持久化失败时抛出。
    public func setRolePermissions(actorUserID: UserID, command: GroupRolePermissionsCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> GroupCapabilitiesOutcome<GroupRolePermissionsChange> {
        return try await groupTransaction(database, withinTransaction: usesCapabilityTransaction, classifyCommitFailure: activationScope != nil) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let ids = try groupIDs(actorUserID, command.operationID, command.roomID)
            if activationScope != nil { try await setRoomActivationSQLTimeouts(.default, sql: sql) }
            try await groupLock(actor: ids.actor, operation: ids.operation, sql: sql)
            if let activationScope { try await activationScope.require([ids.room], sql: sql) }
            guard postgresTimestampCanEncode(now) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let context = try await prepare(room: ids.room, actor: ids.actor, required: .permission(.changeMemberRoles), capacityProfile: capacityProfile, now: now, sql: sql)
            guard try persistenceUnsigned(context.room.groupPermissionRevision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState) == command.expectedRevision else { return .revisionConflict }
            guard context.room.groupPermissionRevision < Int64.max else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let revision = context.room.groupPermissionRevision + 1
            try requireCapabilityDeadline()
            let revisionUnsigned = try persistenceUnsigned(revision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)
            let sortedPermissions = command.permissions
                .sorted { $0.rawValue < $1.rawValue }
                .map(RealtimeWirePrimitivesCodec.encode(permission:))
            let committed = try await commit(room: ids.room, context: context, actor: ids.actor, eventID: eventID, eventType: "group.role_permissions_changed", buildPayload: { roomSequence, serverCreatedAtMs in
                var wire = IMRoomRolePermissionsChangedPayload()
                wire.roomID = ids.room.wireBytes
                wire.role = RealtimeWirePrimitivesCodec.encode(role: command.role)
                wire.permissions = sortedPermissions
                wire.revision = revisionUnsigned
                wire.actorUserID = ids.actor.wireBytes
                wire.roomSequence = roomSequence
                wire.serverCreatedAtMs = serverCreatedAtMs
                var envelope = IMRoomEventPayload()
                envelope.rolePermissionsChanged = wire
                return envelope
            }, now: now, sql: sql)
            // 当前策略身份的存续期超过操作重放窗口，
            // 即使权限集合没有物化记录也是如此。
            try await sql.raw("INSERT INTO im.group_role_policies (room_id, role) VALUES (\(bind: ids.room), \(bind: command.role.rawValue)) ON CONFLICT (room_id, role) DO NOTHING").run()
            try await sql.raw("DELETE FROM im.group_role_permissions WHERE room_id = \(bind: ids.room) AND role = \(bind: command.role.rawValue)").run()
            for permission in command.permissions { try await sql.raw("INSERT INTO im.group_role_permissions (room_id, role, permission) VALUES (\(bind: ids.room), \(bind: command.role.rawValue), \(bind: permission.rawValue))").run() }
            try await sql.raw("UPDATE im.rooms SET group_permission_revision = \(bind: revision) WHERE room_id = \(bind: ids.room)").run()
            return .applied(try .init(roomID: command.roomID, role: command.role, permissions: command.permissions, revision: persistenceUnsigned(revision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState), roomSequence: persistenceUnsigned(committed.sequence, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)))
        }
    }

    /// 调整成员角色。
    ///
    /// - Parameters:
    ///   - actorUserID: 发起操作的用户。
    ///   - command: 成员角色命令。
    ///   - capacityProfile: 本次命令使用的容量档位。
    ///   - eventID: 命令幂等标识。
    ///   - now: 服务端统一授时时刻。
    /// - Returns: 角色变更结果。
    /// - Throws: 目标非成员、无权限或持久化失败时抛出。
    public func changeMemberRole(actorUserID: UserID, command: GroupMemberRoleCommand, capacityProfile: CapacityProfile, eventID: EventID, now: Date) async throws -> GroupCapabilitiesOutcome<GroupMemberRoleChange> {
        return try await groupTransaction(database, withinTransaction: usesCapabilityTransaction, classifyCommitFailure: activationScope != nil) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let ids = try groupIDs(actorUserID, command.operationID, command.roomID, command.targetUserID)
            guard let targetID = ids.target else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            if activationScope != nil { try await setRoomActivationSQLTimeouts(.default, sql: sql) }
            try await groupLock(actor: ids.actor, operation: ids.operation, sql: sql)
            if let activationScope { try await activationScope.require([ids.room], sql: sql) }
            guard ids.actor != targetID else { return .alreadyInDesiredState }
            guard postgresTimestampCanEncode(now) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let context = try await prepare(room: ids.room, actor: ids.actor, required: .permission(.changeMemberRoles), capacityProfile: capacityProfile, now: now, sql: sql)
            guard try persistenceUnsigned(context.room.membershipRevision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState) == command.expectedMembershipRevision else { return .revisionConflict }
            guard let target = try await sql.raw("SELECT role, joined_revision FROM im.room_memberships WHERE room_id = \(bind: ids.room) AND user_id = \(bind: targetID) AND joined_revision <= \(bind: context.room.membershipRevision) AND (left_revision IS NULL OR left_revision > \(bind: context.room.membershipRevision)) ORDER BY joined_revision DESC LIMIT 1 FOR UPDATE").first(decoding: GroupMemberRow.self) else { throw GroupCapabilitiesStoreError.targetNotMember }
            guard target.role != .owner else { throw GroupCapabilitiesStoreError.actorNotAuthorized }
            guard target.role != command.role else { return .alreadyInDesiredState }
            guard context.room.membershipRevision < Int64.max else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let membershipRevision = context.room.membershipRevision + 1
            try requireCapabilityDeadline()
            let membershipRevisionUnsigned = try persistenceUnsigned(membershipRevision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)
            let committed = try await commit(room: ids.room, context: context, actor: ids.actor, eventID: eventID, eventType: "group.member_role_changed", buildPayload: { roomSequence, serverCreatedAtMs in
                var wire = IMRoomMemberRoleChangedPayload()
                wire.roomID = ids.room.wireBytes
                wire.targetUserID = targetID.wireBytes
                wire.role = RealtimeWirePrimitivesCodec.encode(role: command.role)
                wire.membershipRevision = membershipRevisionUnsigned
                wire.actorUserID = ids.actor.wireBytes
                wire.roomSequence = roomSequence
                wire.serverCreatedAtMs = serverCreatedAtMs
                var envelope = IMRoomEventPayload()
                envelope.memberRoleChanged = wire
                return envelope
            }, now: now, sql: sql)
            // 成员关系历史按修订记录。关闭当前有效记录并加入新的有效区间，
            // 以保持历史房间事件的可见性正确。
            try await sql.raw("UPDATE im.room_memberships SET left_revision = \(bind: membershipRevision) WHERE room_id = \(bind: ids.room) AND user_id = \(bind: targetID) AND joined_revision = \(bind: target.joinedRevision)").run()
            try await sql.raw("INSERT INTO im.room_memberships (room_id, user_id, role, joined_revision, left_revision) VALUES (\(bind: ids.room), \(bind: targetID), \(bind: command.role.rawValue), \(bind: membershipRevision), NULL)").run()
            try await sql.raw("UPDATE im.rooms SET membership_revision = \(bind: membershipRevision) WHERE room_id = \(bind: ids.room)").run()
            return .applied(try .init(roomID: command.roomID, targetUserID: command.targetUserID, role: command.role, membershipRevision: persistenceUnsigned(membershipRevision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState), roomSequence: persistenceUnsigned(committed.sequence, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)))
        }
    }

    /// One owner-fenced transaction changes the structural owner or closes the room,
    /// together with its event and durable personal notifications for every current member.
    func applyLifecycle(intent: GroupCapabilityIntent, capacityProfile: CapacityProfile,
                        eventID: EventID, now: Date) async throws -> GroupCapabilitiesOutcome<GroupCapabilityValue> {
        guard usesCapabilityTransaction, let activationScope,
              let room = intent.roomID.uuidValue, let actor = intent.identity.accountID.uuidValue
        else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
        return try await groupTransaction(database, withinTransaction: true, classifyCommitFailure: true) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            try await activationScope.require([room], sql: sql)
            let context = try await prepare(room: room, actor: actor, required: .owner, capacityProfile: capacityProfile, now: now, sql: sql)
            guard context.room.membershipRevision >= 0,
                  UInt64(context.room.membershipRevision) == intent.action.observedRevision,
                  context.room.membershipRevision < Int64.max,
                  let group = try await sql.raw("SELECT owner_user_id, title, created_at FROM im.group_rooms WHERE room_id=\(bind: room) FOR UPDATE").first(decoding: GroupLifecycleMetadata.self),
                  group.owner_user_id == actor
            else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
            let next = context.room.membershipRevision + 1
            let newOwner: UUID
            let eventType: String
            let action: String
            switch intent.action {
            case .transferOwnership(let target, _):
                guard let targetID = target.uuidValue, targetID != actor,
                      let member = try await sql.raw("SELECT role, joined_revision FROM im.room_memberships WHERE room_id=\(bind: room) AND user_id=\(bind: targetID) AND left_revision IS NULL FOR UPDATE").first(decoding: GroupMemberRow.self),
                      member.role != .owner else { throw GroupCapabilitiesStoreError.targetNotMember }
                newOwner = targetID; eventType = "group.ownership_transferred"; action = "transfer"
            case .dissolve:
                newOwner = actor; eventType = "group.dissolved"; action = "dissolve"
            default: throw GroupCapabilitiesStoreError.corruptPersistenceState
            }
            try requireCapabilityDeadline()
            let groupCreatedAtMs = try gatewayMilliseconds(group.created_at)
            let nextRevisionUnsigned = UInt64(next)
            let capacityClassWire = RealtimeWirePrimitivesCodec.encode(capacityClass: context.room.capacityClass)
            let committed = try await commit(room: room, context: context, actor: actor, eventID: eventID,
                eventType: eventType, buildPayload: { roomSequence, serverCreatedAtMs in
                    var envelope = IMRoomEventPayload()
                    if action == "transfer" {
                        var wire = IMGroupOwnershipTransferredPayload()
                        wire.roomID = room.wireBytes
                        wire.actorUserID = actor.wireBytes
                        wire.previousOwnerUserID = actor.wireBytes
                        wire.ownerUserID = newOwner.wireBytes
                        wire.membershipRevision = nextRevisionUnsigned
                        wire.title = group.title
                        wire.capacityClass = capacityClassWire
                        wire.createdAtMs = groupCreatedAtMs
                        wire.roomSequence = roomSequence
                        wire.serverCreatedAtMs = serverCreatedAtMs
                        envelope.ownershipTransferred = wire
                    } else {
                        var wire = IMGroupDissolvedPayload()
                        wire.roomID = room.wireBytes
                        wire.actorUserID = actor.wireBytes
                        wire.previousOwnerUserID = actor.wireBytes
                        wire.ownerUserID = newOwner.wireBytes
                        wire.membershipRevision = nextRevisionUnsigned
                        wire.title = group.title
                        wire.capacityClass = capacityClassWire
                        wire.createdAtMs = groupCreatedAtMs
                        wire.roomSequence = roomSequence
                        wire.serverCreatedAtMs = serverCreatedAtMs
                        envelope.groupDissolved = wire
                    }
                    return envelope
                }, now: now, sql: sql)
            var personalEnvelope = IMPersonalSyncPayload()
            if action == "transfer" {
                var wire = IMGroupOwnershipTransferredPayload()
                wire.roomID = room.wireBytes
                wire.actorUserID = actor.wireBytes
                wire.previousOwnerUserID = actor.wireBytes
                wire.ownerUserID = newOwner.wireBytes
                wire.membershipRevision = nextRevisionUnsigned
                wire.title = group.title
                wire.capacityClass = capacityClassWire
                wire.createdAtMs = groupCreatedAtMs
                wire.roomSequence = committed.unsignedSequence
                wire.serverCreatedAtMs = committed.createdAtMilliseconds
                personalEnvelope.ownershipTransferred = wire
            } else {
                var wire = IMGroupDissolvedPayload()
                wire.roomID = room.wireBytes
                wire.actorUserID = actor.wireBytes
                wire.previousOwnerUserID = actor.wireBytes
                wire.ownerUserID = newOwner.wireBytes
                wire.membershipRevision = nextRevisionUnsigned
                wire.title = group.title
                wire.capacityClass = capacityClassWire
                wire.createdAtMs = groupCreatedAtMs
                wire.roomSequence = committed.unsignedSequence
                wire.serverCreatedAtMs = committed.createdAtMilliseconds
                personalEnvelope.groupDissolved = wire
            }
            let personalPayloadBytes = try personalEnvelope.serializedDeterministicData()
            // Capture the recipients before closing/replacing their intervals. One set-based
            // insertion keeps offline clients and snapshots recoverable after the permission cut.
            try await sql.raw("""
                INSERT INTO im.user_state_event_outbox
                    (source_event_id,user_id,projection_kind,payload,created_at,next_attempt_at,source_room_id)
                SELECT event.event_id,member.user_id,'membership',\(bind: personalPayloadBytes),event.created_at,event.created_at,event.room_id
                FROM im.room_events event JOIN im.room_memberships member ON member.room_id=event.room_id
                WHERE event.event_id=\(bind: committed.eventID) AND member.left_revision IS NULL
                """).run()
            if action == "transfer" {
                try await sql.raw("UPDATE im.room_memberships SET left_revision=\(bind: next) WHERE room_id=\(bind: room) AND user_id IN (\(bind: actor),\(bind: newOwner)) AND left_revision IS NULL").run()
                try await sql.raw("INSERT INTO im.room_memberships(room_id,user_id,role,joined_revision) VALUES (\(bind: room),\(bind: actor),'member',\(bind: next)),(\(bind: room),\(bind: newOwner),'owner',\(bind: next))").run()
                try await sql.raw("UPDATE im.group_rooms SET owner_user_id=\(bind: newOwner) WHERE room_id=\(bind: room)").run()
                try await sql.raw("UPDATE im.rooms SET membership_revision=\(bind: next) WHERE room_id=\(bind: room)").run()
                return .applied(.ownershipTransferred(previousOwnerUserID: intent.identity.accountID, ownerUserID: .init(uuid: newOwner), membershipRevision: UInt64(next), roomSequence: UInt64(committed.sequence)))
            }
            try await sql.raw("UPDATE im.room_memberships SET left_revision=\(bind: next) WHERE room_id=\(bind: room) AND left_revision IS NULL").run()
            try await sql.raw("UPDATE im.rooms SET membership_revision=\(bind: next), dissolved_at=\(bind: now), frozen_at=\(bind: now), frozen_by_user_id=\(bind: actor) WHERE room_id=\(bind: room)").run()
            try await sql.raw("UPDATE im.room_admission SET eligible_member_count=0 WHERE room_id=\(bind: room)").run()
            try await sql.raw("UPDATE im.group_invite_links SET state='revoked',revoked_by_user_id=\(bind: actor),revoked_at=\(bind: now),revocation_operation_id=\(bind: try (intent.identity.operation.rawOperationID).requireUUID()) WHERE room_id=\(bind: room) AND state='active'").run()
            // Resolve outstanding applications so their control-plane quota recovery can finish.
            try await sql.raw("UPDATE im.group_join_requests SET state='rejected',decision_operation_id=gen_random_uuid(),decided_by_user_id=\(bind: actor),decided_at=\(bind: now),updated_at=\(bind: now) WHERE room_id=\(bind: room) AND state='pending'").run()
            return .applied(.dissolved(membershipRevision: UInt64(next), roomSequence: UInt64(committed.sequence)))
        }
    }

}

private struct GroupLifecycleMetadata: Decodable { let owner_user_id: UUID; let title: String; let created_at: Date }

private struct GroupIDs { let actor: UUID; let operation: UUID; let room: UUID; let target: UUID? }
private func groupIDs<Tag: IdentifierTag>(_ actor: UserID, _ operation: Identifier<Tag>, _ room: RoomID) throws -> GroupIDs {
    guard let actor = UUID(uuidString: actor.rawValue), let operation = UUID(uuidString: operation.rawValue), let room = UUID(uuidString: room.rawValue) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
    return .init(actor: actor, operation: operation, room: room, target: nil)
}
private func groupIDs<Operation: IdentifierTag, Target: IdentifierTag>(_ actor: UserID, _ operation: Identifier<Operation>, _ room: RoomID, _ target: Identifier<Target>) throws -> GroupIDs {
    var ids = try groupIDs(actor, operation, room)
    guard let target = UUID(uuidString: target.rawValue) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
    ids = .init(actor: ids.actor, operation: ids.operation, room: ids.room, target: target)
    return ids
}

private func groupLock(actor: UUID, operation: UUID, sql: any SQLDatabase) async throws {
    let key = actor.uuidString + ":" + operation.uuidString
    try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: key), 0))").run()
}
private func groupTransaction<Value: Equatable & Sendable>(
    _ database: any Database,
    withinTransaction: Bool = false,
    classifyCommitFailure: Bool,
    _ body: @escaping @Sendable (any Database) async throws -> GroupCapabilitiesOutcome<Value>
) async throws -> GroupCapabilitiesOutcome<Value> {
    do {
        if withinTransaction { return try await body(database) }
        return try await withPostgresTransactionRetry(
            database: database, maximumRetryCount: 0,
            classifyCommitFailure: classifyCommitFailure,
            useRoomDeadline: classifyCommitFailure, body
        )
    }
    catch let signal as GroupAdmissionSignal { switch signal { case .rateLimited(let seconds): return .rateLimited(retryAfterSeconds: seconds); case .unavailable(let reason): return .unavailable(reason) } }
}

private struct GroupRoomRow: Decodable { let roomShardID: String; let roomSequence: Int64; let membershipRevision: Int64; let groupPermissionRevision: Int64; let capacityProfileID: String; let roomKind: String; let capacityClass: GroupCapacityClass; enum CodingKeys: String, CodingKey { case roomShardID = "room_shard_id", roomSequence = "room_sequence", membershipRevision = "membership_revision", groupPermissionRevision = "group_permission_revision", capacityProfileID = "capacity_profile_id", roomKind = "room_kind", capacityClass = "capacity_class" } }
private struct GroupMemberRow: Decodable { let role: RoomMembershipRole; let joinedRevision: Int64; enum CodingKeys: String, CodingKey { case role, joinedRevision = "joined_revision" } }
private struct GroupMessageRow: Decodable { let roomID: UUID; let withdrawnAt: Date?; enum CodingKeys: String, CodingKey { case roomID = "room_id", withdrawnAt = "withdrawn_at" } }
private struct GroupBoolRow: Decodable { let value: Bool }
private struct GroupRevisionRow: Decodable { let revision: Int64 }
private struct GroupAdmissionRow: Decodable { let eligibleMemberCount: Int; let commandWindowLimit: Int; let commandWindowUsed: Int; let shardLeaseID: UUID; let shardLeaseGeneration: Int64; enum CodingKeys: String, CodingKey { case eligibleMemberCount = "eligible_member_count", commandWindowLimit = "command_window_limit", commandWindowUsed = "command_window_used", shardLeaseID = "shard_lease_id", shardLeaseGeneration = "shard_lease_generation" }; func state() throws -> RoomAdmissionState { try .init(eligibleMemberCount: eligibleMemberCount, commandWindow: .init(limit: commandWindowLimit, used: commandWindowUsed)) } }
private struct GroupShardRow: Decodable { let leaseID: UUID; let generation: Int64; let validUntil: Date; let commandWindowLimit: Int; let commandWindowUsed: Int; enum CodingKeys: String, CodingKey { case leaseID = "lease_id", generation, validUntil = "valid_until", commandWindowLimit = "command_window_limit", commandWindowUsed = "command_window_used" }; func state() throws -> ShardAdmissionState { try .init(lease: .init(id: .init(leaseID.uuidString), generation: try persistenceUnsigned(generation, invalid: GroupCapabilitiesStoreError.corruptPersistenceState), validUntil: validUntil, commandWindow: .init(limit: commandWindowLimit, used: commandWindowUsed))) } }
private struct GroupContext { let room: GroupRoomRow; let admission: GroupAdmissionRow; let nextRoom: RoomAdmissionState; let nextShard: ShardAdmissionState }
private struct GroupCommitted { let sequence: Int64; let unsignedSequence: UInt64; let eventID: UUID; let createdAt: Date; let createdAtMilliseconds: Int64 }
private struct GroupCommittedTimestampRow: Decodable {
    let createdAt: Date
    enum CodingKeys: String, CodingKey { case createdAt = "created_at" }
}

private enum GroupAuthorizationRequirement { case permission(GroupPermission), owner, member }
private func prepare(room: UUID, actor: UUID, required: GroupAuthorizationRequirement, capacityProfile: CapacityProfile, now: Date, sql: any SQLDatabase) async throws -> GroupContext {
    guard let state = try await sql.raw("SELECT room_shard_id, room_sequence, membership_revision, group_permission_revision, capacity_profile_id, room_kind, capacity_class FROM im.rooms WHERE room_id = \(bind: room) FOR NO KEY UPDATE").first(decoding: GroupRoomRow.self) else { throw GroupCapabilitiesStoreError.roomNotFound }
    guard state.roomKind == "group", state.capacityProfileID == capacityProfile.id else { throw state.roomKind == "group" ? GroupCapabilitiesStoreError.corruptPersistenceState : GroupCapabilitiesStoreError.notGroupRoom }
    guard let member = try await sql.raw("SELECT role, joined_revision FROM im.room_memberships WHERE room_id = \(bind: room) AND user_id = \(bind: actor) AND joined_revision <= \(bind: state.membershipRevision) AND (left_revision IS NULL OR left_revision > \(bind: state.membershipRevision)) ORDER BY joined_revision DESC LIMIT 1 FOR UPDATE").first(decoding: GroupMemberRow.self) else { throw GroupCapabilitiesStoreError.actorNotMember }
    switch required {
    case .member: break
    case .owner:
        guard member.role == .owner else { throw GroupCapabilitiesStoreError.actorNotAuthorized }
    case .permission(let permission):
        let configuredPermissions = try await resolvedGroupPermissions(roomID: room, role: member.role, sql: sql)
        guard GroupPermissionDefaults.allows(role: member.role, permission: permission, configured: configuredPermissions) else { throw GroupCapabilitiesStoreError.actorNotAuthorized }
    }
    guard let admission = try await sql.raw("SELECT eligible_member_count, command_window_limit, command_window_used, shard_lease_id, shard_lease_generation FROM im.room_admission WHERE room_id = \(bind: room) FOR UPDATE").first(decoding: GroupAdmissionRow.self), let shard = try await sql.raw("SELECT lease_id, generation, valid_until, command_window_limit, command_window_used FROM im.shard_admission_pools WHERE room_shard_id = \(bind: state.roomShardID) AND capacity_profile_id = \(bind: state.capacityProfileID) FOR UPDATE").first(decoding: GroupShardRow.self), admission.shardLeaseID == shard.leaseID, admission.shardLeaseGeneration == shard.generation else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
    switch try CommandAdmissionEvaluator.reserve(profile: capacityProfile.limits, roomState: try admission.state(), shardState: try shard.state(), now: now) { case .accepted(_, let nextRoom, let nextShard): return .init(room: state, admission: admission, nextRoom: nextRoom, nextShard: nextShard); case .rateLimited(let seconds): throw GroupAdmissionSignal.rateLimited(seconds); case .unavailable(let reason): throw GroupAdmissionSignal.unavailable(reason) }
}

/// Runs in the nickname writer's owner-fenced transaction, sharing room command
/// admission and sequence allocation. The event deliberately contains no nickname text.
func appendGroupNicknameInvalidation(room: UUID, actor: UUID, revision: Int64,
    capacityProfile: CapacityProfile, eventID: EventID, now: Date, sql: any SQLDatabase) async throws {
    do {
        let context = try await prepare(room: room, actor: actor, required: .member,
            capacityProfile: capacityProfile, now: now, sql: sql)
        let revisionUnsigned = try persistenceUnsigned(revision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)
        _ = try await commit(room: room, context: context, actor: actor, eventID: eventID,
            eventType: "group.nickname_changed", buildPayload: { roomSequence, serverCreatedAtMs in
                var wire = IMRoomGroupNicknameChangedPayload()
                wire.roomID = room.wireBytes
                wire.targetUserID = actor.wireBytes
                wire.revision = revisionUnsigned
                wire.roomSequence = roomSequence
                wire.serverCreatedAtMs = serverCreatedAtMs
                var envelope = IMRoomEventPayload()
                envelope.groupNicknameChanged = wire
                return envelope
            }, now: now, sql: sql)
    } catch let failure as GroupAdmissionSignal {
        switch failure {
        case .rateLimited: throw RoomCallFailure.rolledBack(.overloaded)
        case .unavailable: throw RoomCallFailure.rolledBack(.unavailable)
        }
    }
}
private enum GroupAdmissionSignal: Error { case rateLimited(Int); case unavailable(CommandAdmissionUnavailableReason) }
private func commit(
    room: UUID,
    context: GroupContext,
    actor: UUID,
    eventID: EventID,
    eventType: String,
    buildPayload: (UInt64, Int64) throws -> IMRoomEventPayload,
    now: Date,
    sql: any SQLDatabase
) async throws -> GroupCommitted {
    guard let lease = context.nextShard.lease, context.room.roomSequence < Int64.max, let event = UUID(uuidString: eventID.rawValue) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
    let sequence = context.room.roomSequence + 1
    let unsignedSequence = try persistenceUnsigned(sequence, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)
    guard let leaseID = UUID(uuidString: lease.id.rawValue) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
    // 在既有序号更新期间通过 PostgreSQL 解码原始时钟值。
    // 响应和载荷使用该规范值；存储仍保留原始 Date，
    // 避免再次编码损失额外一微秒。
    guard let timestamp = try await sql.raw("UPDATE im.rooms SET room_sequence = \(bind: sequence) WHERE room_id = \(bind: room) RETURNING \(bind: now)::timestamptz AS created_at").first(decoding: GroupCommittedTimestampRow.self) else { throw GroupCapabilitiesStoreError.corruptPersistenceState }
    let createdAtMilliseconds = try gatewayMilliseconds(timestamp.createdAt)
    let payloadBytes = try buildPayload(unsignedSequence, createdAtMilliseconds).serializedDeterministicData()
    try await sql.raw("UPDATE im.room_admission SET command_window_used = \(bind: context.nextRoom.commandWindow.used), shard_lease_id = \(bind: leaseID), shard_lease_generation = \(bind: try persistenceSigned(lease.generation, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)) WHERE room_id = \(bind: room)").run()
    try await sql.raw("UPDATE im.shard_admission_pools SET command_window_used = \(bind: lease.commandWindow.used) WHERE room_shard_id = \(bind: context.room.roomShardID) AND capacity_profile_id = \(bind: context.room.capacityProfileID) AND lease_id = \(bind: leaseID) AND generation = \(bind: try persistenceSigned(lease.generation, invalid: GroupCapabilitiesStoreError.corruptPersistenceState))").run()
    // 在追加操作使用的同一房间锁下分配源版本。
    // 个人状态投影保留此载荷，但自行分配游标。
    try await sql.raw("INSERT INTO im.room_events (event_id, room_id, room_sequence, event_type, actor_user_id, payload, committed_membership_revision, created_at) VALUES (\(bind: event), \(bind: room), \(bind: sequence), \(bind: eventType), \(bind: actor), \(bind: payloadBytes), \(bind: context.room.membershipRevision), \(bind: now))").run()
    return .init(sequence: sequence, unsignedSequence: unsignedSequence, eventID: event, createdAt: timestamp.createdAt, createdAtMilliseconds: createdAtMilliseconds)
}

private struct GroupAvatarBindingRow: Decodable {
    let mediaID: UUID?; let revision: Int64
    enum CodingKeys: String, CodingKey { case mediaID = "media_id", revision }
}
private struct GroupAvatarOperationRow: Decodable {
    let roomID: UUID; let mediaID: UUID?; let expectedRevision: Int64
    let resultingRevision: Int64; let roomSequence: Int64; let createdAt: Date
    enum CodingKeys: String, CodingKey {
        case roomID = "room_id", mediaID = "requested_media_id", expectedRevision = "expected_revision"
        case resultingRevision = "resulting_revision", roomSequence = "room_sequence", createdAt = "created_at"
    }
    func value() throws -> GroupAvatarChange {
        try .init(state: .init(roomID: .init(uuid: roomID), mediaID: mediaID.map { .init(uuid: $0) }, revision: persistenceUnsigned(resultingRevision, invalid: GroupCapabilitiesStoreError.corruptPersistenceState)),
                  roomSequence: persistenceUnsigned(roomSequence, invalid: GroupCapabilitiesStoreError.corruptPersistenceState), updatedAt: createdAt)
    }
}
private struct GroupAvatarClosureRow: Decodable {
    let roomID: UUID; let mediaID: UUID?; let expectedRevision: Int64
    enum CodingKeys: String, CodingKey {
        case roomID = "room_id", mediaID = "requested_media_id", expectedRevision = "expected_revision"
    }
    func matches(_ command: GroupAvatarCommand) -> Bool {
        roomID == command.roomID.uuidValue && mediaID == command.mutation.mediaID?.uuidValue
            && expectedRevision >= 0 && UInt64(expectedRevision) == command.expectedRevision
    }
}
