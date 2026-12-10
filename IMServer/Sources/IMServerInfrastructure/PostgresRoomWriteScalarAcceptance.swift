import IMServerApplication
import IMServerContracts
import FluentKit
import Crypto
import Foundation
import IMActorContracts
import IMCore
import IMRealtimeProtocol
import SQLKit

// 仅在 Store 借用的事务中运行。事务仍由 Store 开启；
// Store 负责完成授权回执，并严格在提交后更新缓存。
struct RoomWriteScalarAcceptancePath {
    let ownerGuard: RoomWriteSelectedOwnerGuard
    let policyContext: RoomWriteDirectPolicyContext
    let profileDatabase: (any SQLDatabase)?
    let strangerMessagePolicy: StrangerMessagePolicy
    let contentReviewMode: ContentReviewMode

    func acceptInTransaction(
        command: SendMessageCommand,
        capacityProfile: CapacityProfile,
        identifiers: AcceptanceIdentifiers,
        now: Date,
        roomID: UUID,
        senderID: UUID,
        cachedDirectPolicy: DirectSendPolicyCache.Entry?,
        importedForward: ForwardInboxAuthorization? = nil,
        fenceContext: ConfiguredRoomFenceContext? = nil,
        deferShardAdmission: Bool = false,
        priorShardAdmissionReservations: [ShardAdmissionReservation] = [],
        sql: any SQLDatabase
    ) async throws -> RoomWriteCommit {
            let clientMessageID = try scalarAcceptanceUUID(command.clientMessageID)
            try await ownerGuard.acquireMessageOperationLock(
                roomID: roomID,
                senderID: senderID,
                clientMessageID: clientMessageID,
                sql: sql
            )
            let forwardSourceRoomID: UUID?
            if importedForward == nil, let expectedSource = ownerGuard.forwardOwnerSourceRoomID {
                guard command.forwardedFrom != nil, let ownerRoutes = ownerGuard.ownerRoutes else { throw RoomOwnerFenceError.ownerChanged }
                try await requireForwardOwners(ownerRoutes, sql: sql)
                try await ownerGuard.activationScope?.require([expectedSource, roomID], sql: sql)
                forwardSourceRoomID = expectedSource
            } else if importedForward == nil, let forwarded = command.forwardedFrom {
                forwardSourceRoomID = try await lockForwardRooms(
                    sourceMessageID: scalarAcceptanceUUID(forwarded.messageID), targetRoomID: roomID, sql: sql
                )
            } else {
                forwardSourceRoomID = nil
            }
            if ownerGuard.forwardOwnerSourceRoomID == nil {
                if let fenceContext, let activationScope = ownerGuard.activationScope,
                   command.forwardedFrom == nil, importedForward == nil,
                   ownerGuard.forwardOwnerSourceRoomID == nil {
                    try await fenceContext.requireSelectedOwnersAndActivations(
                        roomIDs: [roomID], expectedRoutes: ownerGuard.ownerRoutes,
                        expectedKinds: ownerGuard.controlScopeRoomKinds, scope: activationScope)
                } else {
                    try await ownerGuard.requireSelectedOwners([roomID], sql: sql)
                }
            }
            let prepared = try await RoomWriteScalarPath.prepare(.init(
                command: command, roomID: roomID, senderID: senderID,
                clientMessageID: clientMessageID, capacityProfileID: capacityProfile.id,
                now: now, cachedDirectPolicy: cachedDirectPolicy,
                importedForward: importedForward,
                controlScopeRoomKinds: ownerGuard.controlScopeRoomKinds,
                leasedPolicy: ownerGuard.controlResolution.policyExecution?.snapshot.policy,
                leasedAccount: ownerGuard.controlResolution.policyExecution?.snapshot.account), sql: sql)
            let fresh: ScalarAcceptancePreparation.Fresh
            switch prepared {
            case .replay(let commit): return commit
            case .fresh(let value): fresh = value
            }
            let loadedContext = fresh.loaded
            let room = fresh.room
            let authorized = try RoomWriteScalarPath.admission(fresh)
            let actorIsActive = try policyContext.senderIsActive(authorized.senderIsActive,
                roomID: roomID, senderID: senderID)
            try await RoomWriteScalarPath.authorizeContent(fresh,
                admission: authorized, roomID: roomID,
                actorIsActive: actorIsActive, sql: sql)
            let directContext: DirectMessageAcceptanceContext?
            if room.kind == "direct" {
                let context = try policyContext.directMessageContext(from: loadedContext.directPolicySnapshot(), roomID: roomID, senderID: senderID)
                directContext = context
                if let restriction = context.restriction {
                    // Only the sender's presentation hint is persisted. The
                    // sendOperation caller converts this error to an ephemeral
                    // rejection and commits its surrounding transaction.
                    try await persistDirectRestrictionHint(
                        roomUUID: roomID, senderID: senderID,
                        clientMessageID: clientMessageID,
                        nextTimelineSequence: try roomWriteNextSequence(room.timelineSequence),
                        createdAt: now, reason: restriction,
                        currentCanSend: context.senderCanSend, sql: sql)
                    throw SendOperationResponseError.directPolicyDenied
                }
            } else {
                directContext = nil
            }
            try await assertMentionsAuthorized(command.mentions, roomID: roomID, membershipRevision: room.membershipRevision, senderID: senderID, sql: sql)
            let mediaPresentations = try await RoomWriteMediaAcceptance.presentations(
                command: command,
                importedForward: importedForward,
                forwardSourceRoomID: forwardSourceRoomID,
                senderID: senderID,
                now: now,
                sql: sql
            )
            try await assertReplyTarget(command.replyTo, roomID: roomID, actorID: senderID, sql: sql)
            let roomState = try RoomCommandState(roomID: command.roomID,
                nextRoomSequence: try roomWriteNextSequence(room.roomSequence),
                admission: .init(eligibleMemberCount: 0, commandWindow: try .init(limit: 0)))
            let shardState = try ShardAdmissionState(lease: nil)
            let shardStateForReduction = shardState
            let result: SendMessageAcceptanceResult
            // 房间日志是权威副本：不预留任何逐用户投递成本，被 @ 的成员只收到通知。
            result = try roomLogReduction(
                command: command,
                roomState: roomState,
                shardState: shardStateForReduction,
                profile: capacityProfile.limits,
                identifiers: identifiers,
                now: now
            )
            guard case .accepted(let writeSet) = result else {
                return .init(
                    outcome: result.outcome(
                        mediaPresentations: mediaPresentations,
                        groupCapacityClass: room.kind == "group" ? room.capacityClass : nil
                    )
                )
            }
            // 只在通用准入归约器接受后执行。容量拒绝会从此事务正常返回；
            // 若提前消耗陌生人额度窗口，即使没有消息被接受也会悄然损失配额。
            if let directContext, directContext.requiresStrangerQuota {
                try await consumeDirectMessageQuota(
                    senderID: senderID,
                    recipientID: directContext.recipientID,
                    policy: strangerMessagePolicy,
                    now: now,
                    sql: sql
                )
            }
            let loadedDirectPolicyCacheEntry = loadedContext.directPolicyCacheEntry()
            var updatedDirectPolicyCacheEntry = loadedDirectPolicyCacheEntry
            // 回复标记单调变化。发送者已有接受的消息后，后续每次发送
            // 不再执行无效果的 UPDATE。实际值取自事务快照，绝不取自进程内缓存。
            var replyMarkerAdvanced = false
            if let directContext, !directContext.senderHasReplied {
                replyMarkerAdvanced = try await markDirectSenderHasReplied(
                    roomID: roomID,
                    senderID: senderID,
                    sql: sql
                )
                if replyMarkerAdvanced {
                    updatedDirectPolicyCacheEntry = updatedDirectPolicyCacheEntry?.markingSenderHasReplied()
                }
            }

            let timelineWriteSet = try roomWriteWithTimelineSequence(writeSet, timelineSequence: roomWriteNextSequence(room.timelineSequence))
            let acceptedMessage = timelineWriteSet.acceptedMessage.materialized(
                mediaPresentations: mediaPresentations,
                groupCapacityClass: room.kind == "group" ? room.capacityClass : nil,

                sourceEventID: timelineWriteSet.eventID,
                acceptedMembershipRevision: try persistenceUnsigned(room.membershipRevision, invalid: RoomWriteStoreError.corruptPersistenceState),
                directRecipientUserID: directContext.map { .init(uuid: $0.recipientID) },
                projectionCreatedAtUnixMilliseconds: try roomWriteProjectionMilliseconds(timelineWriteSet.acceptedMessage.createdAt)
            )
            let acceptedState = try MessageProjectionState(
                accepted: acceptedMessage,
                forwardedFromMessageID: command.forwardedFrom?.messageID,
                forwardedFromUserID: command.forwardedFrom?.senderUserID
            )
            let messageStateEventID = try scalarAcceptanceUUID(timelineWriteSet.eventID)
            let storedMessageState = try StoredMessageProjectionState(
                state: acceptedState,
                originEventID: messageStateEventID,
                stateEventID: messageStateEventID,
                createdAt: acceptedMessage.createdAt
            )
            try await RoomWriteScalarPersistencePath.persist(
                timelineWriteSet,
                command: command,
                mediaPresentations: mediaPresentations,
                messageProjectionState: storedMessageState,
                contentReviewMode: contentReviewMode,
                room: room,
                sql: sql
            )
            if let directContext,
               (!directContext.senderProfileVisibleToRecipient || directContext.senderCanSend != true || directContext.supportAccountID != nil) {
                let recipientID = directContext.recipientID
                let projectionChanges = try await RoomWriteDirectProjectionPath.appendSingle(
                    roomID: roomID,
                    senderID: senderID,
                    recipientID: recipientID,
                    senderProfileVisibleToRecipient: directContext.senderProfileVisibleToRecipient,
                    senderCanSend: directContext.senderCanSend,
                    sourceEventID: messageStateEventID,
                    createdAt: timelineWriteSet.acceptedMessage.createdAt,
                    stateVersion: timelineWriteSet.acceptedMessage.timelineSequence,
                    profileDatabase: profileDatabase,
                    sql: sql
                )
                updatedDirectPolicyCacheEntry = updatedDirectPolicyCacheEntry?
                    .applyingPostAcceptanceProjection(
                        senderCapabilityInserted: projectionChanges.senderCapabilityInserted,
                        recipientProfileInserted: projectionChanges.recipientProfileInserted
                    )
                if let supportAccountID = directContext.supportAccountID {
                    try await openSupportSessionIfNeeded(
                        roomID: roomID,
                        senderID: senderID,
                        supportAccountID: supportAccountID,
                        createdAt: timelineWriteSet.acceptedMessage.createdAt,
                        sql: sql
                    )
                }
            }
            let reciprocalReplyCacheUpdate: DirectReplyCacheUpdate?
            if replyMarkerAdvanced,
               let directContext,
               let loadedDirectPolicyCacheEntry {
                reciprocalReplyCacheUpdate = .init(
                    key: .init(
                        roomID: roomID,
                        senderID: directContext.recipientID
                    ),
                    expectedDirectPairRevision: loadedDirectPolicyCacheEntry.directPairRevision
                )
            } else {
                reciprocalReplyCacheUpdate = nil
            }
            return .init(
                outcome: .accepted(acceptedMessage),
                directPolicyCacheUpdate: updatedDirectPolicyCacheEntry,
                reciprocalDirectReplyCacheUpdate: reciprocalReplyCacheUpdate,
                shardAdmissionReservation: nil

            )
    }
}

extension RoomWriteScalarAcceptancePath {
    func consumeDirectMessageQuota(senderID: UUID, recipientID: UUID, policy: StrangerMessagePolicy, now: Date, sql: any SQLDatabase) async throws {
        let windowStart = try roomWriteStrangerWindowStart(now: now, interval: policy.window)
        let consumed = try await sql.raw("""
            INSERT INTO im.stranger_message_windows (sender_user_id, recipient_user_id, window_started_at, message_count)
            VALUES (\(bind: senderID), \(bind: recipientID), \(bind: now), 1)
            ON CONFLICT (sender_user_id, recipient_user_id) DO UPDATE
            SET window_started_at = CASE WHEN im.stranger_message_windows.window_started_at <= \(bind: windowStart) THEN EXCLUDED.window_started_at ELSE im.stranger_message_windows.window_started_at END,
                message_count = CASE WHEN im.stranger_message_windows.window_started_at <= \(bind: windowStart) THEN 1 ELSE im.stranger_message_windows.message_count + 1 END
            WHERE im.stranger_message_windows.window_started_at <= \(bind: windowStart)
               OR im.stranger_message_windows.message_count < \(bind: policy.maximumMessagesPerWindow)
            RETURNING message_count
            """).first(decoding: DirectMessageWindowRow.self)
        guard consumed != nil else { throw RoomWriteStoreError.strangerMessageLimitReached }
    }

    /// 陌生人消息策略只需要知道对端是否曾经回复过。
    ///
    /// 把这个单调事实保存在已加锁的单聊配对上，
    /// 可以省去每次发送时的一次 `messages` 存在性扫描，同时不改变回复变得可见的时点：
    /// 该更新与已接受消息原子提交。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间标识。
    ///   - senderID: 发送者标识。
    ///   - sql: 参与当前事务的数据库连接。
    /// - Returns: 是否发生了首次回复状态迁移。
    /// - Throws: 持久化状态损坏或写入失败时抛出。
    @discardableResult
    func markDirectSenderHasReplied(
        roomID: UUID,
        senderID: UUID,
        sql: any SQLDatabase
    ) async throws -> Bool {
        let updated = try await sql.raw("""
            UPDATE im.direct_room_pairs AS pair
            SET lower_has_replied = CASE
                    WHEN pair.lower_user_id = \(bind: senderID) THEN TRUE
                    ELSE pair.lower_has_replied
                END,
                higher_has_replied = CASE
                    WHEN pair.higher_user_id = \(bind: senderID) THEN TRUE
                    ELSE pair.higher_has_replied
                END,
                direct_policy_revision = pair.direct_policy_revision + 1
            WHERE pair.room_id = \(bind: roomID)
              AND pair.direct_policy_revision < \(bind: Int64.max)
              AND (pair.lower_user_id = \(bind: senderID)
                   OR pair.higher_user_id = \(bind: senderID))
              AND ((pair.lower_user_id = \(bind: senderID) AND NOT pair.lower_has_replied)
                   OR (pair.higher_user_id = \(bind: senderID) AND NOT pair.higher_has_replied))
            RETURNING pair.room_id
            """).first(decoding: DirectReplyMarkerMutationRow.self)
        // 加锁预检要求完成首次回复状态转换。若更新缺失，不能让已接受的消息
        // 带着过期的回复标记或策略修订号继续存在。
        guard updated != nil else { throw RoomWriteStoreError.corruptPersistenceState }
        return true
    }

    /// Retain a sender-only restriction presentation without a durable rejected
    /// operation. The room's serialized transaction owns the capability change.
    func persistDirectRestrictionHint(
        roomUUID: UUID, senderID: UUID, clientMessageID: UUID,
        nextTimelineSequence: UInt64, createdAt: Date,
        reason: DirectMessageDenied.Reason, currentCanSend: Bool?,
        sql: any SQLDatabase
    ) async throws {
        let activityType = directMessageTimelineActivityType(for: reason)
        // Stable presentation identity deduplicates retries without freezing a
        // rejected operation's result. Separate attempted messages keep their
        // own hints, including messages submitted while the App is backgrounded.
        var bytes = Array(SHA256.hash(data: Data("direct-restriction:v1:\(roomUUID.uuidString):\(senderID.uuidString):\(clientMessageID.uuidString)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let sourceEventID = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        if try await sql.raw("SELECT source_event_id FROM im.room_timeline_activities WHERE source_event_id = \(bind: sourceEventID) AND room_id = \(bind: roomUUID) AND recipient_user_id = \(bind: senderID) LIMIT 1").first() != nil {
            return
        }
        let timelineSequence = try persistenceSigned(nextTimelineSequence, invalid: RoomWriteStoreError.corruptPersistenceState)
        let milliseconds = try gatewayMilliseconds(roomWritePersistedDate(createdAt))
        try await sql.raw("UPDATE im.rooms SET timeline_sequence = \(bind: timelineSequence) WHERE room_id = \(bind: roomUUID)").run()
        try await sql.raw("INSERT INTO im.room_timeline_activities (source_event_id, room_id, timeline_sequence, activity_type, recipient_user_id, created_at) VALUES (\(bind: sourceEventID), \(bind: roomUUID), \(bind: timelineSequence), \(bind: activityType), \(bind: senderID), \(bind: createdAt))").run()
        var activityWire = IMPersonalTimelineActivityPayload()
        activityWire.kind = switch reason {
        case .generic: .directMessageRestricted
        case .systemAccountReadOnly: .systemAccountReadOnly
        }
        activityWire.roomID = roomUUID.wireBytes
        activityWire.timelineSequence = nextTimelineSequence
        activityWire.serverCreatedAtMs = milliseconds
        var activityEnvelope = IMPersonalSyncPayload()
        activityEnvelope.timelineActivity = activityWire
        let payload = try activityEnvelope.serializedDeterministicData()
        try await enqueuePrivateStateEvent(sourceRoomID: roomUUID, userID: senderID, sourceEventID: sourceEventID, projectionKind: "timeline_activity", payload: payload, createdAt: createdAt, sql: sql)
        try await appendDirectSendingCapabilityIfChanged(roomID: roomUUID,
            recipientID: senderID, sourceEventID: sourceEventID, canSend: false,
            currentCanSend: currentCanSend, createdAt: createdAt,
            createdAtMilliseconds: milliseconds, timelineSequence: timelineSequence, sql: sql)
    }

    /// 公开的拒绝原因刻意隐藏了究竟是拉黑、陌生人偏好还是失活的特殊账号导致了拒绝。
    ///
    /// 私有时间线仍使用 SQLite 消费、PostgreSQL 约束的稳定投影词汇表。
    ///
    /// - Parameter reason: 私有拒绝原因。
    /// - Returns: 稳定的时间线活动类型字符串。
    private func directMessageTimelineActivityType(for reason: DirectMessageDenied.Reason) -> String {
        switch reason {
        case .generic:
            "direct_message_restricted"
        case .systemAccountReadOnly:
            "system_account_read_only"
        }
    }

    private func appendDirectSendingCapabilityIfChanged(
        roomID: UUID,
        recipientID: UUID,
        sourceEventID: UUID,
        canSend: Bool,
        currentCanSend: Bool?,
        createdAt: Date,
        createdAtMilliseconds: Int64,
        timelineSequence: Int64,
        sql: any SQLDatabase
    ) async throws {
        guard currentCanSend != canSend else { return }
        let stateVersion = try persistenceUnsigned(timelineSequence, invalid: RoomWriteStoreError.corruptPersistenceState)
        var capabilityWire = IMPersonalDirectSendingCapabilityPayload()
        capabilityWire.roomID = roomID.wireBytes
        capabilityWire.canSend = canSend
        capabilityWire.stateVersion = stateVersion
        capabilityWire.updatedAtMs = createdAtMilliseconds
        var capabilityEnvelope = IMPersonalSyncPayload()
        capabilityEnvelope.directSendingCapability = capabilityWire
        let payloadBytes = try capabilityEnvelope.serializedDeterministicData()
        guard let mutation = try await sql.raw("""
            WITH event_insert AS (
                INSERT INTO im.user_state_event_outbox
                    (user_id, source_event_id, projection_kind, payload, created_at, next_attempt_at, source_room_id)
                VALUES (\(bind: recipientID), \(bind: sourceEventID), 'direct_sending_capability',
                        \(bind: payloadBytes),
                        \(bind: createdAt), \(bind: createdAt), \(bind: roomID))
                RETURNING user_id
            ), pair_update AS (
                UPDATE im.direct_room_pairs AS pair
                SET lower_can_send = CASE
                        WHEN pair.lower_user_id = \(bind: recipientID) THEN \(bind: canSend)
                        ELSE pair.lower_can_send
                    END,
                    higher_can_send = CASE
                        WHEN pair.higher_user_id = \(bind: recipientID) THEN \(bind: canSend)
                        ELSE pair.higher_can_send
                    END
                WHERE pair.room_id = \(bind: roomID)
                  AND EXISTS (SELECT 1 FROM event_insert)
                RETURNING pair.room_id
            )
            SELECT (SELECT count(*) FROM event_insert) AS inserted_count,
                   (SELECT count(*) FROM pair_update) AS pair_count
            """).first(decoding: DirectCapabilityMutationRow.self),
              mutation.insertedCount == 1,
              mutation.pairCount == 1
        else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
    }

    /// 客户的首条已接受消息会在与消息相同的事务中创建服务会话。
    ///
    /// 重试消息会复用该房间行；
    /// 而已关闭的会话刻意不会被一次过期的重复操作重新打开。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间标识。
    ///   - senderID: 客户用户标识。
    ///   - supportAccountID: 客服账号标识。
    ///   - createdAt: 会话创建时间。
    ///   - sql: 参与当前事务的数据库连接。
    /// - Throws: 写入失败时抛出。
    func openSupportSessionIfNeeded(roomID: UUID, senderID: UUID, supportAccountID: UUID, createdAt: Date, sql: any SQLDatabase) async throws {
        try await sql.raw("INSERT INTO im.support_conversation_sessions (room_id, support_account_user_id, customer_user_id, state, opened_at, last_activity_at, closed_at) VALUES (\(bind: roomID), \(bind: supportAccountID), \(bind: senderID), 'open', \(bind: createdAt), \(bind: createdAt), NULL) ON CONFLICT (room_id) DO UPDATE SET last_activity_at = EXCLUDED.last_activity_at, state = CASE WHEN im.support_conversation_sessions.state = 'resolved' THEN 'open' ELSE im.support_conversation_sessions.state END, closed_at = CASE WHEN im.support_conversation_sessions.state = 'resolved' THEN NULL ELSE im.support_conversation_sessions.closed_at END").run()
    }

    private func enqueuePrivateStateEvent(sourceRoomID: UUID, userID: UUID, sourceEventID: UUID, projectionKind: String, payload: Data, createdAt: Date, sql: any SQLDatabase) async throws {
        guard let kind = UserStateEventKind(rawValue: projectionKind) else {
            throw UserStateEventError.invalidEvent
        }
        let event = try UserStateEvent(sourceEventID: .init(uuid: sourceEventID),
            userID: .init(uuid: userID), kind: kind, payload: payload, createdAt: createdAt)
        guard let transaction = sql as? any Database else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        try await PostgresUserStateEventOutbox(database: transaction).enqueue(event, sourceRoomID: .init(uuid: sourceRoomID), in: sql)
    }

    func assertMentionsAuthorized(_ mentions: [MentionTarget], roomID: UUID, membershipRevision: Int64, senderID: UUID, sql: any SQLDatabase) async throws {
        guard !mentions.isEmpty else { return }
        guard mentions.count <= MessageCommandLimits.maxMentions,
              Set(mentions).count == mentions.count
        else { throw MentionValidationError.invalidTargetSet }
        guard let sender = try await sql.raw("""
            SELECT role
            FROM im.room_memberships
            WHERE room_id = \(bind: roomID) AND user_id = \(bind: senderID)
              AND joined_revision <= \(bind: membershipRevision)
              AND (left_revision IS NULL OR left_revision > \(bind: membershipRevision))
            FOR UPDATE
            """).first(decoding: MentionSenderMembershipRow.self),
              let role = RoomMembershipRole(rawValue: sender.role)
        else { throw RoomWriteStoreError.actorNotEligible }

        var mentionedUserIDs: [UUID] = []
        for target in mentions {
            guard case .user(let userID) = target else { continue }
            mentionedUserIDs.append(try scalarAcceptanceUUID(userID))
        }
        let rows: [MentionMembershipRow]
        if mentionedUserIDs.isEmpty {
            rows = []
        } else {
            let targetJSON = try mentionTargetJSON(mentionedUserIDs)
            rows = try await sql.raw("""
                WITH targets AS (
                    SELECT value::uuid AS user_id
                    FROM jsonb_array_elements_text(\(bind: targetJSON)::jsonb) AS value
                )
                SELECT membership.user_id,
                       NOT EXISTS (
                         SELECT 1 FROM im.user_blocks AS blocks
                         WHERE (blocks.blocker_user_id = \(bind: senderID) AND blocks.blocked_user_id = membership.user_id)
                            OR (blocks.blocker_user_id = membership.user_id AND blocks.blocked_user_id = \(bind: senderID))
                       ) AS mentionable
                FROM targets
                JOIN im.room_memberships AS membership
                  ON membership.user_id = targets.user_id
                WHERE membership.room_id = \(bind: roomID)
                  AND membership.joined_revision <= \(bind: membershipRevision)
                  AND (membership.left_revision IS NULL OR membership.left_revision > \(bind: membershipRevision))
                FOR UPDATE OF membership
                """).all(decoding: MentionMembershipRow.self)
        }
        let visibility = MentionVisibility(
            senderRole: role,
            visibleActiveUsers: Set(try rows.map { try UserID($0.userID.uuidString) }),
            mentionableUsers: Set(try rows.filter(\.mentionable).map { try UserID($0.userID.uuidString) })
        )
        try MentionAuthorization.authorize(mentions, visibility: visibility, limits: .init(maximumTargets: MessageCommandLimits.maxMentions))
    }

    func assertReplyTarget(_ replyTo: MessageReplyReference?, roomID: UUID, actorID: UUID, sql: any SQLDatabase) async throws {
        guard let replyTo else { return }
        guard let targetID = UUID(uuidString: replyTo.messageID.rawValue),
              (try await sql.raw("""
                  SELECT EXISTS (
                      SELECT 1 FROM im.messages AS message
                      JOIN im.rooms AS room ON room.room_id = message.room_id
                      WHERE message.message_id = \(bind: targetID)
                        AND message.room_id = \(bind: roomID)
                        AND message.withdrawn_at IS NULL
                        AND (\(forwardSourceVisibility(actorID: actorID)))
                  ) AS authorized
                  """).first(decoding: AuthorizationRow.self)?.authorized ?? false)
        else { throw RoomWriteStoreError.replyTargetNotFound }
    }
}

struct RoomWriteSelectedOwnerGuard {
    let ownerSelection: RoomWriteOwnerSelection
    let controlResolution: RoomWriteControlResolution

    var ownerRoutes: [UUID: RoomShardRoute]? { ownerSelection.routes }
    var activationScope: RoomActivationWriteScope? { ownerSelection.activation }
    var forwardOwnerSourceRoomID: UUID? { ownerSelection.forwardSource }
    var controlScopeRoomKinds: [UUID: String]? { controlResolution.roomKinds }

    func acquireMessageOperationLock(roomID: UUID, senderID: UUID, clientMessageID: UUID,
                                     sql: any SQLDatabase) async throws {
        if activationScope?.reliesOnRuntimeLifecycle != true {
            try await acquireMessageOperationLock(roomID: roomID, senderID: senderID,
                clientMessageID: clientMessageID, sql: sql)
        }
        try await prepareAuthorization(roomID: roomID, senderID: senderID,
            clientMessageID: clientMessageID, sql: sql)
    }

    func prepareAuthorization(roomID: UUID, senderID: UUID, clientMessageID: UUID, sql: any SQLDatabase) async throws {
        guard let execution = controlResolution.policyExecution else {
            throw ActorContractError.invalidConfiguration("message policy execution required")
        }
        guard let activationScope, try activationScope.token(for: roomID) == execution.activation else {
            throw RoomActorStateError.activationChanged
        }
        try await execution.requireActive(roomID: roomID, senderID: senderID, clientMessageID: clientMessageID, sql: sql)
    }

    /// 校验给定房间的归属路由均已选定。
    ///
    /// 操作锁必须先于本查询取得。`NO KEY UPDATE` 在围栏任期/分片更新的同时，
    /// 保持与既有追加/外键锁兼容。加锁后读取当前归属，拒绝过期路由。
    ///
    /// - Parameters:
    ///   - roomIDs: 待校验归属的房间标识。
    ///   - sql: 参与当前事务的数据库连接。
    /// - Throws: 存在未选定归属的房间时抛出。
    func requireSelectedOwners(_ roomIDs: [UUID], sql: any SQLDatabase) async throws {
        if let scope = activationScope, scope.reliesOnRuntimeLifecycle {
            for room in Set(roomIDs) { _ = try scope.token(for: room) }
            return
        }
        let rooms = Set(roomIDs)
        if let ownerRoutes, !rooms.allSatisfy({ ownerRoutes[$0] != nil }) {
            throw RoomOwnerFenceError.ownerChanged
        }
        let requested = try roomWriteJSON(rooms.map(\.uuidString))
        let rows = try await sql.raw("""
            SELECT room_id, room_shard_id, owner_epoch, room_kind FROM im.rooms
            WHERE room_id IN (SELECT value::uuid FROM jsonb_array_elements_text(\(bind: requested)::jsonb))
            ORDER BY room_id FOR NO KEY UPDATE
            """).all(decoding: SelectedRoomOwnerRow.self)
        if let kinds = controlScopeRoomKinds {
            guard rows.allSatisfy({ kinds[$0.roomID] == nil || kinds[$0.roomID] == $0.kind }) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
        }
        if let ownerRoutes {
            guard rows.count == rooms.count, rows.allSatisfy({ row in
                guard let expected = ownerRoutes[row.roomID] else { return false }
                return expected.shardID == row.shardID && expected.epoch == row.epoch
            }) else { throw RoomOwnerFenceError.ownerChanged }
        }
        try await activationScope?.require(roomIDs, sql: sql)
        if let execution = controlResolution.policyExecution {
            let target = try execution.activation.roomID.requireUUID()
            var permitted = Set([target])
            if let source = forwardOwnerSourceRoomID { permitted.insert(source) }
            guard rooms.isSubset(of: permitted), rooms.contains(target), let activationScope,
                  try activationScope.token(for: try execution.activation.roomID.requireUUID()) == execution.activation,
                  rows.contains(where: { $0.roomID == target && $0.epoch == execution.activation.owner.epoch
                      && $0.shardID == execution.activation.owner.shardID }) else {
                throw RoomOwnerFenceError.ownerChanged
            }
        }
        // 没有选定路由时，缺失房间沿用接受路径的普通领域错误。
    }

}

private func scalarAcceptanceUUID<Tag>(_ value: Identifier<Tag>) throws -> UUID where Tag: IdentifierTag {
    guard let value = value.uuidValue else { throw RoomWriteStoreError.corruptPersistenceState }
    return value
}
