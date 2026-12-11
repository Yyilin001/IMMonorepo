import IMServerApplication
import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
import Synchronization

/// 网关 `GroupEventPage` 信封的精确 protobuf 载荷字节数。
///
/// 早期实现每追加一条事件就整体序列化一次候选页面，使满页场景在 protobuf 计算与临时分配上
/// 都退化为二次复杂度。把估算函数放在线路映射旁边，使大小栅栏保持线性，
/// 同时最终网关编码仍是权威结果。
func groupEventPageEnvelopeBytes(
    roomIDBytesCount: Int = 16,
    eventFieldBytes: Int,
    nextRoomSequence: UInt64,
    hasMore: Bool,
    logTrimmedThroughRoomSequence: UInt64 = 0
) -> Int {
    let pageBytes =
        protobufLengthDelimitedFieldBytes(fieldNumber: 1, payloadBytes: roomIDBytesCount)
        + eventFieldBytes
        + protobufVarintFieldBytes(fieldNumber: 3, value: nextRoomSequence)
        + (hasMore ? protobufVarintFieldBytes(fieldNumber: 4, value: 1) : 0)
        + protobufVarintFieldBytes(fieldNumber: 5, value: logTrimmedThroughRoomSequence)

    return protobufVarintFieldBytes(fieldNumber: 1, value: .max)
        + protobufVarintFieldBytes(fieldNumber: 2, value: UInt64(IMProtocolVersion.current))
        + protobufLengthDelimitedFieldBytes(fieldNumber: 62, payloadBytes: pageBytes)
}

func groupEventRepeatedFieldBytes(roomSequence: UInt64, payloadByteCount: Int) -> Int {
    let eventBytes =
        protobufLengthDelimitedFieldBytes(fieldNumber: 1, payloadBytes: 16)
        + protobufVarintFieldBytes(fieldNumber: 2, value: roomSequence)
        + protobufLengthDelimitedFieldBytes(fieldNumber: 3, payloadBytes: payloadByteCount)
    return protobufLengthDelimitedFieldBytes(fieldNumber: 2, payloadBytes: eventBytes)
}

func protobufLengthDelimitedFieldBytes(fieldNumber: Int, payloadBytes: Int) -> Int {
    protobufTagBytes(fieldNumber: fieldNumber, wireType: 2)
        + protobufVarintByteCount(UInt64(payloadBytes))
        + payloadBytes
}

func protobufVarintFieldBytes(fieldNumber: Int, value: UInt64) -> Int {
    guard value != 0 else { return 0 }
    return protobufTagBytes(fieldNumber: fieldNumber, wireType: 0)
        + protobufVarintByteCount(value)
}

func protobufTagBytes(fieldNumber: Int, wireType: UInt64) -> Int {
    protobufVarintByteCount((UInt64(fieldNumber) << 3) | wireType)
}

func protobufVarintByteCount(_ value: UInt64) -> Int {
    var remaining = value
    var count = 1
    while remaining >= 0x80 {
        remaining >>= 7
        count += 1
    }
    return count
}

/// A command has exactly one database-work admission owner. Commands with no
/// database work have no admission owner, so cleanup remains available during
/// overload. Room Host admission includes its own release and cancellation.
private enum GatewayAdmissionOwner: Equatable {
    case none
    case gateway
    case roomHost
    case operationHandler
}

/// 把已校验的已认证 protobuf 命令路由到 领域服务。
public struct GatewayDomainCommandHandler: GatewayCommandHandler {
    private let receiptCommands: GatewayReceiptCommands
    private let messageCommands: GatewayMessageCommands
    private let liveActivityCommands: GatewayLiveActivityCommands
    private let groupEventCommands: GatewayGroupEventCommands
    private let roomQueryCommands: GatewayRoomQueryCommands
    private let accountChanges: any AccountRoomChangesStarting
    private let roomRecovery: any RoomRecoveryCommandHandling
    private let syncCommands: GatewaySyncCommands
    private let telemetry: any TelemetrySink
    private let databaseWorkAdmission: DatabaseWorkAdmissionController?
    private let databaseFailureIsTransient: @Sendable (any Error) -> Bool
    /// Room commands acquire admission in the Host when room actors are used.
    private let roomCommandsHostAdmitted: Bool
    /// 房间日志分页与其信封头共享普通网关帧的载荷预算。
    ///
    /// 最终线路编码器仍是权威；该预算用于避免一份合法但较长的持久化积压
    /// 在抵达该边界之前就被当作传输错误断开连接。
    private let now: @Sendable () -> Date
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant

    package init(
        readReceiptHandler: any GatewayReadReceiptHandling,
        messageSendOperations: any GatewayMessageSendOperationHandling,
        messageLimits: MessageCommandLimits = try! .init(maxUTF8Bytes: 65_536),
        liveActivityHandler: any GatewayLiveActivityHandling,
        groupEventLogHandler: any GatewayGroupEventLogHandling,
        membershipDirectoryHandler: any GatewayRoomMembershipDirectoryHandling,
        roomRecovery: any RoomRecoveryCommandHandling,
        accountChanges: any AccountRoomChangesStarting,
        conversationCapabilitiesHandler: any GatewayConversationCapabilitiesHandling,
        groupRolePolicyBaseline: any GroupRolePolicyBaselineReading,
        sync: SyncService,
        telemetry: any TelemetrySink,
        databaseWorkAdmission: DatabaseWorkAdmissionController? = nil,
        databaseFailureIsTransient: @escaping @Sendable (any Error) -> Bool = { _ in false },
        roomCommandsHostAdmitted: Bool = false,
        maximumGroupEventPagePayloadBytes: Int = 48 * 1_024,
        now: @escaping @Sendable () -> Date = Date.init,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        precondition(maximumGroupEventPagePayloadBytes > 0)
        receiptCommands = .init(readReceipt: readReceiptHandler)
        messageCommands = .init(messageSendOperations: messageSendOperations, messageLimits: messageLimits, conversationCapabilities: conversationCapabilitiesHandler)
        liveActivityCommands = .init(liveActivity: liveActivityHandler, now: now)
        roomQueryCommands = .init(groupRolePolicyBaseline: groupRolePolicyBaseline, membershipDirectory: membershipDirectoryHandler)
        syncCommands = .init(sync: sync)
        groupEventCommands = .init(groupEventLog: groupEventLogHandler, maximumGroupEventPagePayloadBytes: maximumGroupEventPagePayloadBytes)
        self.roomRecovery = roomRecovery
        self.accountChanges = accountChanges
        self.telemetry = telemetry
        self.databaseWorkAdmission = databaseWorkAdmission
        self.databaseFailureIsTransient = databaseFailureIsTransient
        self.roomCommandsHostAdmitted = roomCommandsHostAdmitted
        self.now = now
        self.monotonicNow = monotonicNow
    }

    public func handle(envelope: IMEnvelope, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        try await handle(
            envelope: envelope,
            identity: identity,
            originatingConnectionID: nil
        )
    }

    public func handle(
        envelope: IMEnvelope,
        identity: AuthenticatedConnection,
        originatingConnectionID: UUID?
    ) async throws -> IMEnvelope {
        let traceID = FastTraceUUIDGenerator.shared.next()
        let command = telemetryCommand(for: envelope)
        let startedAt = monotonicNow()
        do {
            let response: IMEnvelope
            if let databaseWorkAdmission,
               let workClass = databaseWorkClass(for: envelope),
               admissionOwner(for: envelope) == .gateway {
                let syncPurpose: SyncAdmissionPurpose
                switch envelope.body {
                case .syncAck, .snapshotAck: syncPurpose = .acknowledgement
                default: syncPurpose = .pull
                }
                switch await databaseWorkAdmission.acquire(workClass, syncPurpose: syncPurpose) {
                case .admitted:
                    break
                case .rejected:
                    response = errorEnvelope(code: "SERVER_BUSY", retryable: true)
                    return await recordAndReturn(
                        response, traceID: traceID, command: command, startedAt: startedAt
                    )
                case .cancelled:
                    throw CancellationError()
                }
                guard !Task.isCancelled else {
                    await databaseWorkAdmission.release(workClass)
                    throw CancellationError()
                }
                do {
                    response = try await handleWithoutTelemetry(
                        envelope: envelope,
                        identity: identity,
                        originatingConnectionID: originatingConnectionID
                    )
                    await databaseWorkAdmission.release(workClass)
                } catch {
                    await databaseWorkAdmission.release(workClass)
                    throw error
                }
            } else {
                response = try await handleWithoutTelemetry(
                    envelope: envelope,
                    identity: identity,
                    originatingConnectionID: originatingConnectionID
                )
            }
            return await recordAndReturn(
                response, traceID: traceID, command: command, startedAt: startedAt
            )
        } catch {
            await telemetry.record(.gatewayCommand(
                traceID: traceID,
                command: command,
                outcome: .failed,
                rejection: nil,
                elapsedMilliseconds: elapsedMilliseconds(since: startedAt, now: monotonicNow())
            ))
            throw error
        }
    }

    private func recordAndReturn(
        _ response: IMEnvelope,
        traceID: UUID,
        command: GatewayTelemetryCommand,
        startedAt: ContinuousClock.Instant
    ) async -> IMEnvelope {
            let hasProtocolError: Bool
            let rejection: GatewayTelemetryRejection?
            if case .error(let error) = response.body {
                hasProtocolError = true
                rejection = .init(protocolCode: error.code)
            } else {
                hasProtocolError = false
                rejection = nil
            }
            await telemetry.record(.gatewayCommand(
                traceID: traceID,
                command: command,
                // 新增的协议错误在完成审核前可能有意不设置指标标签。
                // 即使尚未分类，它仍表示拒绝，不能被当作已接受的命令。
                outcome: hasProtocolError ? .rejected : .accepted,
                rejection: rejection,
                elapsedMilliseconds: elapsedMilliseconds(since: startedAt, now: monotonicNow())
            ))
            return response
    }

    private func databaseWorkClass(
        for envelope: IMEnvelope
    ) -> DatabaseWorkClass? {
        guard envelope.body != nil else { return nil }
        if case .messageSendOperationRecover(let request) = envelope.body, request.action == .query { return .interactiveRead }
        switch envelope.body {
        case .syncPull, .syncAck, .syncSnapshot, .snapshotPagePull, .snapshotAck:
            return .sync
        case .getGroupRolePolicyBaseline,
             .listRoomMembers,
             .userRoomDirectoryList,
             .roomSyncStateBatch,
             .roomLatestVisibleBatch,
             .groupEventPullBatch,
             .groupEventTailPull,
             .groupEventPull,
             .groupEventSubscribe,
             .listReadReceiptReaders,
             .getLiveActivityPreferences,
             .subscribePresence,
             .subscribeTyping:
            // 这些命令以持久化状态为权威进行读取，但不会修改它。
            // 将其有界等待与写入分开，避免繁忙的房间日志追赶阻塞消息接受。
            // 授权仍由各领域服务负责。
            return .interactiveRead
        case .accountRoomChangesStart, .groupEventUnsubscribe, .unsubscribePresence, .unsubscribeTyping:
            // 这些命令只释放进程内订阅状态，或返回固定的成功响应。
            // PostgreSQL 过载时仍须可用，以便释放资源。
            return nil
        default:
            return .foregroundWrite
        }
    }

    private func admissionOwner(for envelope: IMEnvelope) -> GatewayAdmissionOwner {
        guard databaseWorkClass(for: envelope) != nil else { return .none }
        if roomCommandsHostAdmitted {
            switch envelope.body {
            case .recordReadReceipt,
                 .messageSendOperation, .messageSendOperationRecover,
                 .getGroupRolePolicyBaseline, .listRoomMembers,
                 .roomSyncStateBatch, .roomLatestVisibleBatch,
                 .groupEventPullBatch, .groupEventTailPull, .groupEventPull, .groupEventSubscribe, .listReadReceiptReaders:
                return .roomHost
            default: break
            }
        }
        switch envelope.body {
        case .recordReadReceipt:
            return receiptCommands.readReceipt.managesForegroundWriteAdmission ? .operationHandler : .gateway
        case .messageSendOperation, .messageSendOperationRecover:
            return messageCommands.messageSendOperations.managesForegroundWriteAdmission ? .operationHandler : .gateway
        default:
            return .gateway
        }
    }

    private func handleGroupEventBatch(_ request: IMGroupEventPullBatch,
        identity: AuthenticatedConnection) async throws -> IMEnvelope {
        try await GroupEventBatchReader.read(request,
            maximumPayloadBytes: groupEventCommands.maximumGroupEventPagePayloadBytes) { single in
                var envelope = IMEnvelope(); envelope.groupEventPull = single
                return try await self.handleWithoutTelemetry(envelope: envelope,
                    identity: identity, originatingConnectionID: nil)
            }
    }

    private func handleWithoutTelemetry(
        envelope: IMEnvelope,
        identity: AuthenticatedConnection,
        originatingConnectionID: UUID?
    ) async throws -> IMEnvelope {
        do {
            switch envelope.body {
            case .messageSendOperation(let wire): return try await messageCommands.send(wire, identity: identity)
            case .messageSendOperationRecover(let wire): return try await messageCommands.recover(wire, identity: identity)
            case .recordReadReceipt(let request): return try await receiptCommands.handleReadReceipt(request, identity: identity)
            case .getGroupRolePolicyBaseline(let request): return try await roomQueryCommands.handleGroupRolePolicyBaseline(request, identity: identity)
            case .listRoomMembers(let request): return try await roomQueryCommands.handleListRoomMembers(request, identity: identity)
            case .accountRoomChangesStart:
                guard let originatingConnectionID else { throw AccountRoomChangeService.Failure.staleConnection }
                let epoch = try await accountChanges.startAccountRoomChanges(connectionID: originatingConnectionID, userID: identity.userID)
                guard let epochUUID = UUID(uuidString: epoch) else { throw AccountRoomChangeService.Failure.staleConnection }
                var response = IMEnvelope()
                response.accountRoomChangesReady.connectionEpoch = epochUUID.wireBytes
                return response
            case .userRoomDirectoryList(let request): return try await roomRecovery.list(request, actorUserID: identity.userID)
            case .roomLatestVisibleBatch(let request): return try await roomRecovery.batch(request, actorUserID: identity.userID)
            case .roomSyncStateBatch(let request): return try await roomRecovery.batch(request, actorUserID: identity.userID)
            case .groupEventPullBatch(let request):
                return try await handleGroupEventBatch(request, identity: identity)
            case .groupEventTailPull(let request):
                return try await groupEventCommands.handleGroupEventTailPull(request, identity: identity)
            case .groupEventPull(let request): return try await groupEventCommands.handleGroupEventPull(request, identity: identity)
            case .groupEventSubscribe:
                // Subscription authority belongs to the connection registry and signed Room Owner.
                return gatewayErrorEnvelope(code: "UNAVAILABLE", retryable: true)
            case .groupEventUnsubscribe:
                return gatewayErrorEnvelope(code: "UNAVAILABLE", retryable: true)
            case .listReadReceiptReaders(let request): return try await receiptCommands.handleReadReceiptReaders(request, identity: identity)
            case .getLiveActivityPreferences: return try await liveActivityCommands.handleGetLiveActivityPreferences(identity: identity)
            case .subscribePresence(let request): return try await liveActivityCommands.handleSubscribePresence(request, identity: identity)
            case .unsubscribePresence(let request):
                _ = try RoomID(wireBytes: request.roomID)
                return successEnvelope()
            case .subscribeTyping(let request): return try await liveActivityCommands.handleSubscribeTyping(request, identity: identity)
            case .unsubscribeTyping(let request):
                _ = try RoomID(wireBytes: request.roomID)
                return successEnvelope()
            case .setTypingState(let request): return try await liveActivityCommands.handleTypingState(request, identity: identity)
            case .setConversationState(let request): return try await messageCommands.handleConversationState(request, identity: identity)
            case .syncPull(let request): return try await syncCommands.handlePull(request, identity: identity)
            case .syncAck(let request):
                try await syncCommands.sync.acknowledge(userID: identity.userID, deviceID: identity.deviceID, generation: request.generation, highestContiguousSequence: request.highestContiguousSequence, receipt: try .init(request.syncReceipt))
                return successEnvelope()
            case .syncSnapshot(let request): return try await syncCommands.handleSnapshotManifest(request, identity: identity)
            case .snapshotPagePull(let request): return try await syncCommands.handleSnapshotPage(request, identity: identity)
            case .snapshotAck(let request):
                try await syncCommands.sync.acknowledgeSnapshot(userID: identity.userID, deviceID: identity.deviceID, snapshotID: try .init(wireBytes: request.snapshotID), generation: request.generation, baseSequence: request.baseUserSyncSequence, receipt: try .init(request.snapshotReceipt))
                return successEnvelope()
            default: return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
            }
        } catch GatewayTimestampError.unrepresentable, GroupMessagingValidationError.invalidMemberCount,
                AcceptanceIdentifierError.invalidTimestamp {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch AccountRoomChangeService.Failure.closed, AccountRoomChangeService.Failure.staleConnection {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch is RealtimePublicationBackpressure {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch RoomRecoveryReadError.invalidRequest, RoomRecoveryReadError.invalidCursor {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch RoomRecoveryReadError.topologyChanged {
            return errorEnvelope(code: "ROOM_DIRECTORY_RESET_REQUIRED", retryable: true)
        } catch RoomRecoveryReadError.corruptPersistence {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch SyncServiceError.invalidRequest {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch ForwardPendingError.pending {
            return errorEnvelope(code: "FORWARD_PENDING", retryable: true, retryAfter: 1)
        } catch ForwardPendingError.paused {
            return errorEnvelope(code: "FORWARD_PAUSED", retryable: true, retryAfter: 30)
        } catch is MessageSendOperationWireCodecError,
                is MessageOperationValidationError {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch let deferred as GatewayMessageDeferredFailure {
            let command: MessageSendFailureCommand
            switch envelope.body {
            case .messageSendOperation: command = .submit
            case .messageSendOperationRecover: command = .recover
            default: throw deferred
            }
            await telemetry.record(.messageSendInternalFailure(command: command,
                disposition: deferred.disposition, reason: messageFailureReason(deferred.reason)))
            let isCapacityRejection = deferred.reason == .overloaded || deferred.reason == .roomCapacityExhausted
            let retryAfterMilliseconds: UInt64? = command == .submit && isCapacityRejection
                ? UInt64.random(in: 300...800)
                : nil
            let hint = try MessageOperationRetryHint(identity: deferred.identity,
                fingerprint: deferred.fingerprint, reason: .admissionUnavailable,
                retryAfterMilliseconds: retryAfterMilliseconds)
            var response = IMEnvelope()
            response.messageSendOperationResult = try MessageSendOperationWireCodec.encode(result: .deferred(hint))
            return response
        } catch let failure as RoomCallFailure {
            if case .groupEventPull = envelope.body,
               let response = groupEventPullBackpressure(failure) { return response }
            let diagnosticCommand: MessageSendFailureCommand?
            switch envelope.body {
            case .messageSendOperation: diagnosticCommand = .submit
            case .messageSendOperationRecover: diagnosticCommand = .recover
            default: diagnosticCommand = nil
            }
            if let diagnosticCommand {
                let disposition: MessageSendFailureDisposition
                let reason: MessageSendFailureReason
                switch failure {
                case .outcomeUnknown: disposition = .outcomeUnknown; reason = .none
                case .notAccepted(let actorReason): disposition = .notAccepted; reason = messageFailureReason(actorReason)
                case .rolledBack(let actorReason): disposition = .rolledBack; reason = messageFailureReason(actorReason)
                }
                await telemetry.record(.messageSendInternalFailure(command: diagnosticCommand,
                    disposition: disposition, reason: reason))
            }
            switch failure {
            case .outcomeUnknown:
                // 客户端重试时沿用操作 ID；超时的写入可能已在前一实例中持久化。
                return errorEnvelope(code: "UNAVAILABLE", retryable: true)
            case .notAccepted(let reason), .rolledBack(let reason):
                switch reason {
                case .cancelled: throw CancellationError()
                case .forbidden: return errorEnvelope(code: "FORBIDDEN", retryable: false)
                case .notFound: return errorEnvelope(code: "NOT_FOUND", retryable: false)
                case .invalidRequest: return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
                case .idempotencyConflict: return errorEnvelope(code: "IDEMPOTENCY_CONFLICT", retryable: false)
                case .unsupportedVersion: return errorEnvelope(code: "UNSUPPORTED_VERSION", retryable: false)
                case .staleActivation, .notReady, .retired, .authorityLost, .unavailable,
                     .overloaded, .roomCapacityExhausted, .deadlineExceeded:
                    return errorEnvelope(code: "UNAVAILABLE", retryable: true)
                }
            }
        } catch RoomMembershipDirectoryError.revisionConflict(let currentRevision) {
            return errorEnvelope(code: "REVISION_CONFLICT", retryable: false, currentRevision: currentRevision)
        } catch RevisionValidationError.outOfRange, CoreError.invalidIdentifier, CoreError.invalidPositiveValue, SendMessageValidationError.invalidTextLength, MediaStoreError.invalidReferenceSet, MentionValidationError.invalidLimits, MentionValidationError.invalidTargetSet, ModerationValidationError.invalidReasonCode, ModerationValidationError.invalidActionShape, ModerationValidationError.invalidMuteExpiry, RoomMembershipValidationError.selfTargetingNotAllowed, DirectMessagingValidationError.selfTargetingNotAllowed, SocialRelationshipValidationError.selfTargetingNotAllowed, MessageEditValidationError.invalidText, ReadReceiptValidationError.invalidRoomSequence, GroupMessagingValidationError.invalidTitle, GroupMessagingValidationError.invalidInitialMembers, RoomMembershipDirectoryError.invalidRequest, RoomMembershipDirectoryError.invalidCursor, GroupEventLogError.invalidRequest {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch RoomMembershipStoreError.ownerChanged, RoomOwnerFenceError.ownerChanged, ReadReceiptStoreError.ownerChanged {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch RoomMembershipStoreError.actorNotOwner {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch RoomMembershipStoreError.targetUnavailable {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch ConversationCapabilitiesStoreError.operationPayloadMismatch {
            return errorEnvelope(code:"IDEMPOTENCY_CONFLICT",retryable:false)
        } catch ConversationCapabilitiesStoreError.invalidTimestamp {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch ConversationCapabilitiesStoreError.actorNotMember {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch ConversationCapabilitiesStoreError.roomNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch ConversationCapabilitiesStoreError.corruptPersistenceState {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch GroupPermissionValidationError.emptyAnnouncement, GroupPermissionValidationError.announcementTooLarge, GroupPermissionValidationError.ownerPolicyIsImmutable, GroupPermissionValidationError.memberRoleCannotBeOwner {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch GroupCapabilitiesStoreError.actorNotMember, GroupCapabilitiesStoreError.actorNotAuthorized {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch GroupCapabilitiesStoreError.roomNotFound, GroupCapabilitiesStoreError.messageNotFound, GroupCapabilitiesStoreError.targetNotMember {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch GroupCapabilitiesStoreError.notGroupRoom, GroupCapabilitiesStoreError.messageWithdrawn {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch GroupCapabilitiesStoreError.corruptPersistenceState {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch RoomMembershipDirectoryError.ownerChanged {
            return errorEnvelope(code: "REVISION_CONFLICT", retryable: true)
        } catch RoomMembershipDirectoryError.actorNotMember {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch LiveActivityStoreError.actorNotMember, LiveActivityStoreError.typingNotAllowed, LiveActivityStoreError.interactionBlocked {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch LiveActivityStoreError.notDirectRoom {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch LiveActivityStoreError.roomNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch LiveActivityStoreError.corruptPersistenceState {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch GroupEventLogError.actorNotMember {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch SocialRelationshipStoreError.actorInactive {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch SocialRelationshipStoreError.corruptPersistenceState {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)

        } catch RoomWriteStoreError.actorNotEligible, RoomWriteStoreError.actorMuted, RoomWriteStoreError.roomFrozen, RoomWriteStoreError.directMessageBlocked, RoomWriteStoreError.strangerMessagePermissionDenied {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch RoomWriteStoreError.roomNotFound, RoomWriteStoreError.replyTargetNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch RoomWriteStoreError.capacityProfileMismatch, RoomWriteStoreError.corruptPersistenceState {
            // 容量配置是不可变的房间契约。部署使用了另一配置，或持久化准入不变量
            // 遭到破坏，都属于运行可用性故障，而非线路协议或认证故障。
            // 保持已认证连接，并只暴露稳定的协议错误类别。
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch MentionValidationError.notAuthorized {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch ModerationAuthorizationError.notAuthorized {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch MediaStoreError.mediaUnavailable, MediaStoreError.mediaExpired, MediaStoreError.invalidStateTransition {
            return errorEnvelope(code: "MEDIA_UNAVAILABLE", retryable: false)
        } catch RoomWriteStoreError.strangerMessageLimitReached {
            return errorEnvelope(code: "RATE_LIMITED", retryable: true)
        } catch RoomMembershipStoreError.roomNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch RoomMembershipDirectoryError.roomNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch GroupEventLogError.roomNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch MessageWithdrawalStoreError.roomNotFound, MessageWithdrawalStoreError.messageNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch MessageWithdrawalStoreError.actorNotAuthor {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch ModerationStoreError.roomNotFound, ModerationStoreError.messageNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch ModerationStoreError.actorNotAuthorized {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch ModerationStoreError.unsupportedAction {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch MessageEditStoreError.roomNotFound, MessageEditStoreError.messageNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch MessageEditStoreError.actorNotAuthor {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch ReadReceiptStoreError.roomNotFound, ReadReceiptStoreError.roomSequenceNotFound {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch ReadReceiptStoreError.messageNotFound {
            return errorEnvelope(code: "NOT_FOUND", retryable: false)
        } catch ReadReceiptStoreError.actorNotMember {
            return errorEnvelope(code: "FORBIDDEN", retryable: false)
        } catch ReadReceiptStoreError.invalidRequest {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch SyncStoreError.invalidOrExpiredSyncToken {
            // 令牌只是不可解读的续传能力。令牌过期不属于传输故障：
            // 客户端可从持久化游标重新拉取，无须重连。
            return errorEnvelope(code: "SYNC_TOKEN_INVALID", retryable: false)
        } catch SyncStoreError.invalidOrExpiredSyncReceipt {
            // ACK 回执限定单次拉取范围。过期回执不能推进游标；
            // 应向客户端明确指示重试，而非暴露存储错误。
            return errorEnvelope(code: "SYNC_RECEIPT_INVALID", retryable: false)
        } catch SyncStoreError.deviceRevoked {
            // 持久化分片墓碑可能先于所有副本关闭已认证套接字而生效。
            // 此时让执行中的请求失败，不暴露任何投影数据。
            return errorEnvelope(code: "UNAUTHENTICATED", retryable: false)
        } catch SyncStoreError.resetRequired, SyncStoreError.generationMismatch {
            return errorEnvelope(code: "RESET_REQUIRED", retryable: false)
        } catch SyncStoreError.snapshotExpiredOrInvalid, SyncStoreError.snapshotFenceMismatch, SyncStoreError.noResetPending {
            return errorEnvelope(code: "RESET_REQUIRED", retryable: false)
        } catch SyncStoreError.acknowledgementBeyondWatermark {
            return errorEnvelope(code: "INVALID_ARGUMENT", retryable: false)
        } catch SyncStoreError.syncLogSequenceGap, SyncStoreError.snapshotCheckpointUnavailable {
            // 服务端目前无法生成完整的同步响应。保持请求可重试，
            // 不发放不完整的能力，也不把尚未分配的快照呈现为已就绪。
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch SyncStoreError.syncRecordTooLarge {
            // 持久化状态不能迫使传输层断开连接。
            // 不可重试的错误码也能防止超大的首条记录让客户端无限重试。
            return errorEnvelope(code: "SYNC_RECORD_TOO_LARGE", retryable: false)
        } catch RoomMembershipStoreError.corruptPersistenceState,
                RoomMembershipDirectoryError.corruptPersistenceState,
                GroupEventLogError.corruptPersistenceState,
                MessageWithdrawalStoreError.corruptPersistenceState,
                MessageEditStoreError.corruptPersistenceState,
                ModerationStoreError.corruptPersistenceState,
                ReadReceiptStoreError.corruptPersistenceState,
                DirectMessagingStoreError.corruptPersistenceState,
                GroupRoomCreationIntentStoreError.corruptPersistenceState,
                GroupMessagingStoreError.corruptPersistenceState {
            // 领域存储使用此封闭错误表示持久化不变量失败。
            // 这些失败不会使已认证传输会话失效；泄漏底层数据库结构还会暴露内部状态。
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch is ForwardMessageResultValidationError {
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error where databaseFailureIsTransient(error) {
            // 仅影响当前请求的数据库资源不足或事务重试耗尽都不属于传输故障。
            // 返回经处理的可重试响应，并保持已认证连接。
            return errorEnvelope(code: "UNAVAILABLE", retryable: true)
        }
    }

    private func successEnvelope() -> IMEnvelope { gatewaySuccessEnvelope() }
    /// Only a known rejected/rolled-back read is backpressure. Unknown results
    /// and unavailable transports retain their existing error handling.
    private func groupEventPullBackpressure(_ failure: RoomCallFailure) -> IMEnvelope? {
        switch failure {
        case .notAccepted(.overloaded), .rolledBack(.overloaded):
            return errorEnvelope(code: "SERVER_BUSY", retryable: true, retryAfter: 1)
        default: return nil
        }
    }

    private func errorEnvelope(code: String, retryable: Bool, retryAfter: Int = 0, currentRevision: UInt64 = 0) -> IMEnvelope {
        gatewayErrorEnvelope(code: code, retryable: retryable, retryAfter: retryAfter, currentRevision: currentRevision)
    }
}

private func messageFailureReason(_ reason: RoomFailureReason) -> MessageSendFailureReason {
    switch reason {
    case .staleActivation: .staleActivation
    case .notReady: .notReady
    case .retired: .retired
    case .authorityLost: .authorityLost
    case .unavailable: .unavailable
    case .overloaded: .overloaded
    case .roomCapacityExhausted: .roomCapacityExhausted
    case .deadlineExceeded: .deadlineExceeded
    case .cancelled: .cancelled
    case .notFound: .notFound
    case .forbidden: .forbidden
    case .invalidRequest: .invalidRequest
    case .unsupportedVersion: .unsupportedVersion
    case .idempotencyConflict: .idempotencyConflict
    }
}

/// 无系统调用的高频跟踪 UUID 生成器：启动时从 CSPRNG 取 64 位进程随机前缀，
/// 每条命令仅做一次 relaxed 原子自增，避免每条消息调用 `getrandom()`。
private final class FastTraceUUIDGenerator: Sendable {
    static let shared = FastTraceUUIDGenerator()

    private let prefix: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
    private let counter = Atomic<UInt64>(0)

    private init() {
        let seed = SecureProcessUUIDGenerator.shared.makeOne().uuid
        self.prefix = (seed.0, seed.1, seed.2, seed.3, seed.4, seed.5, (seed.6 & 0x0F) | 0x40, seed.7)
    }

    @inline(__always)
    func next() -> UUID {
        let seq = counter.wrappingAdd(1, ordering: .relaxed).newValue
        let b8 = UInt8((seq >> 56) & 0x3F) | 0x80
        let b9 = UInt8((seq >> 48) & 0xFF)
        let b10 = UInt8((seq >> 40) & 0xFF)
        let b11 = UInt8((seq >> 32) & 0xFF)
        let b12 = UInt8((seq >> 24) & 0xFF)
        let b13 = UInt8((seq >> 16) & 0xFF)
        let b14 = UInt8((seq >> 8) & 0xFF)
        let b15 = UInt8(seq & 0xFF)
        return UUID(uuid: (
            prefix.0, prefix.1, prefix.2, prefix.3,
            prefix.4, prefix.5, prefix.6, prefix.7,
            b8, b9, b10, b11, b12, b13, b14, b15
        ))
    }
}
