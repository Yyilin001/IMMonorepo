import Distributed
import IMActorSystem
import Foundation
import NIOCore
import Synchronization
import IMActorContracts
import IMActorRuntime
import IMCore

/// Implementations return only after the room's actual revocation transaction
/// commits. The Cluster layer authenticates callers and exact signed replies.
public enum PolicyMutationServiceError: Error, Sendable { case identityConflict }

public protocol PolicyMutationServing: Sendable {
    func pressure(endpoint: String) async throws -> PolicyDirectoryPressure
    func mutatePolicy(_ request: PolicyMutationWire, deadline: ContinuousClock.Instant) async throws -> PolicyMutationReceiptWire
}

public protocol PolicyOwnershipServing: Sendable {
    func policySnapshots(_ request: PolicySnapshotRequestWire, deadline: ContinuousClock.Instant) async throws -> PolicySnapshotBatchWire
    func updatePolicySnapshot(_ request: PolicySnapshotUpdateWire, deadline: ContinuousClock.Instant) async throws
    func releasePolicyInterests(_ request: PolicyInterestReleaseWire, deadline: ContinuousClock.Instant) async throws
}
extension PolicyOwnershipServing {
    public func policySnapshots(_ request: PolicySnapshotRequestWire, deadline: ContinuousClock.Instant) async throws -> PolicySnapshotBatchWire {
        throw RoomCallFailure.notAccepted(.unavailable)
    }
    public func releasePolicyInterests(_ request: PolicyInterestReleaseWire, deadline: ContinuousClock.Instant) async throws {
        throw RoomCallFailure.notAccepted(.unavailable)
    }
    public func updatePolicySnapshot(_ request: PolicySnapshotUpdateWire, deadline: ContinuousClock.Instant) async throws {
        throw RoomCallFailure.notAccepted(.unavailable)
    }

}

/// The host owns reservations and their physical SQL completion. Callers never
/// provide reservation grants or classify the remote transaction's outcome.
public protocol RoomForwardPairServing: Sendable {
    func forwardPair(_ pair: ActorForwardPairWire, token: RoomActivationToken,
        deadline: ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire
}

/// Independent control and room services share only the authenticated endpoint
/// shape. A control service owns its own admission and lifecycle budget.
public protocol ActorHostInboundServing: Sendable {
    func closeSession(_ packet: ActorSignedPacket) async throws
    func openSession(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket
    func exchange(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket
}

private enum CoreEndpointTrace {
    @TaskLocal static var enteredAt: ContinuousClock.Instant?
}

protocol MessageBatchInboundServing: ActorHostInboundServing {
    func updateSendWindow(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket
    func exchangeMessage(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket
    func exchangeMessageBatch(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket
}

/// 已认证的控制／房间 RPC 入口。ActorID 通过可信发现或配置分发。
public distributed actor RoomHostEndpoint {
    public typealias ActorSystem = IMActorSystem
    private let service: any ActorHostInboundServing

    public init(actorSystem: IMActorSystem, service: any ActorHostInboundServing) {
        self.actorSystem = actorSystem
        self.service = service
    }

    public distributed func closeSession(_ packet: ActorSignedPacket) async throws {
        try await service.closeSession(packet)
    }
    public distributed func openSession(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await service.openSession(packet)
    }

    public distributed func exchange(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await service.exchange(packet)
    }
    public distributed func transfer(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await service.exchange(packet)
    }
    public distributed func updateSendWindow(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard let room = service as? any MessageBatchInboundServing else { throw ActorAuthenticationError.forbidden }
        return try await room.updateSendWindow(packet)
    }
    public distributed func submitMessage(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard let roomService = service as? any MessageBatchInboundServing else { throw ActorAuthenticationError.forbidden }
        return try await roomService.exchangeMessage(packet)
    }
    public distributed func submitMessageBatch(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard let roomService = service as? any MessageBatchInboundServing else {
            throw ActorAuthenticationError.forbidden
        }
        guard SendPathTrace.enabled else { return try await roomService.exchangeMessageBatch(packet) }
        return try await CoreEndpointTrace.$enteredAt.withValue(.now) {
            try await roomService.exchangeMessageBatch(packet)
        }
    }
}

extension ActorRPCRequest {
    var isMessageSubmit: Bool {
        if case .roomCommand(.messaging(.sendOperation)) = self { return true }
        return false
    }
    var isMessageBatch: Bool {
        if case .messageBatch = self { return true }
        return false
    }
}

/// 远程报文与节点创建的本地能力共用权限、重放、分片、接收方、
/// 会话、截止时间和精确激活检查。
/// Cluster 成员关系绝不构成授权事实。
public actor RoomClusterInboundService: MessageBatchInboundServing {
    private let identity: ActorHostIdentity
    private let addressing: RoomCoreAddressing
    private let host: RoomActivationHost<RoomRequest, RoomResponse>
    private let authenticator: ActorSessionAuthenticator
    private let signer: ActorSigningIdentity
    private let limits: ActorAuthenticationLimits
    private let allowedShards: Set<String>
    private let serviceShardAccess: [ActorServiceID: Set<String>]
    private let policyMutations: (any PolicyMutationServing)?
    private let policyOwnership: (any PolicyOwnershipServing)?
    private let forwardPairs: (any RoomForwardPairServing)?
    private let maximumInboundRequests: Int
    private let localGeneration: UUID
    private var accepting = true
    private struct RequestAdmission: Sendable {
        var accepting = true
        var active = 0
        var windowControls = 0
    }
    private nonisolated let requestAdmission = Mutex(RequestAdmission())
    private nonisolated let recoveryAdmission = Mutex(RoomRecoveryAdmission())
    private nonisolated let sendCapacity: CoreSendCapacity
    private nonisolated let rejectedClaims = Atomic<UInt64>(0)
    nonisolated var sendWindowOccupancy: [String: UInt64] { sendCapacity.snapshot() }
    nonisolated var sendWindowClaimRejections: UInt64 { rejectedClaims.load(ordering: .relaxed) }

    public init(identity: ActorHostIdentity,
                host: RoomActivationHost<RoomRequest, RoomResponse>,
                addressing: RoomCoreAddressing, authenticator: ActorSessionAuthenticator,
                signer: ActorSigningIdentity,
                limits: ActorAuthenticationLimits,
                allowedShards: Set<String>,
                serviceShardAccess: [ActorServiceID: Set<String>],
                maximumInboundRequests: Int,
                maximumSendWindowRequests: Int? = nil, maximumSendWindowBytes: Int? = nil,
                localGeneration: UUID = UUID(),
                policyOwnership: (any PolicyOwnershipServing)? = nil,
                policyMutations: (any PolicyMutationServing)? = nil,
                forwardPairs: (any RoomForwardPairServing)? = nil) throws {
        guard !allowedShards.isEmpty, !serviceShardAccess.isEmpty,
              maximumInboundRequests > 0,
              serviceShardAccess.values.allSatisfy({ !$0.isEmpty && $0.isSubset(of: allowedShards) })
        else { throw ActorAuthenticationError.invalidConfiguration }
        self.identity = identity
        self.addressing = addressing
        self.host = host
        self.authenticator = authenticator
        self.signer = signer
        self.limits = limits
        self.allowedShards = allowedShards
        self.serviceShardAccess = serviceShardAccess
        self.policyOwnership = policyOwnership
        self.policyMutations = policyMutations
        self.forwardPairs = forwardPairs
        self.maximumInboundRequests = maximumInboundRequests
        let slots = maximumSendWindowRequests ?? maximumInboundRequests
        let bytes = maximumSendWindowBytes ?? max(limits.maximumRequestBytes * 2, min(slots, 65536) * 4096)
        guard slots > 0, bytes > 0 else { throw ActorAuthenticationError.invalidConfiguration }
        self.sendCapacity = .init(maximum: .init(requests: UInt64(slots), bytes: UInt64(bytes)))
        self.localGeneration = localGeneration
    }

    public func stop() async {
        accepting = false
        requestAdmission.withLock { $0.accepting = false }
        await addressing.stop()
    }

    public func quiesce(deadline: ContinuousClock.Instant) async -> Bool {
        accepting = false
        requestAdmission.withLock { $0.accepting = false }
        while inFlightRequestCount() > 0 && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { break }
        }
        guard inFlightRequestCount() == 0 else { return false }
        return await addressing.quiesce(deadline: deadline)
    }

    public func closeSession(_ packet: ActorSignedPacket) async throws {
        try beginRequest()
        defer { endRequest() }
        try authenticator.closeSession(packet)
    }

    public func openSession(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try beginRequest()
        defer { endRequest() }
        let grant = try authenticator.openSession(packet, sendCapacity: sendCapacity)
        guard accepting else { throw ActorAuthenticationError.overloaded }
        return try signer.sign(grant, maximumBytes: limits.maximumReplyBytes)
    }

    func openLocalSession(_ packet: ActorSignedPacket, generation: UUID) async throws
        -> (ActorSignedPacket, ActorLocalCapability) {
        try beginRequest()
        defer { endRequest() }
        guard generation == localGeneration else { throw ActorAuthenticationError.wrongRecipient }
        let (grant, capability) = try authenticator.openLocalSession(packet, generation: generation, sendCapacity: sendCapacity)
        guard accepting else { throw ActorAuthenticationError.overloaded }
        return (try signer.sign(grant, maximumBytes: limits.maximumReplyBytes), capability)
    }

    public nonisolated(nonsending) func exchange(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await exchange(packet, onlyMessageBatch: false)
    }

    // Every Gateway addresses the same distributed host endpoint. Keep packet
    // authentication and receipt encoding off that endpoint's serial executor.
    @concurrent nonisolated func exchangeMessage(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await exchange(packet, onlyMessageBatch: false, onlyMessage: true)
    }

    @concurrent nonisolated func exchangeMessageBatch(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await exchange(packet, onlyMessageBatch: true)
    }

    nonisolated func updateSendWindow(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard packet.body.count <= 4096 else { throw ActorAuthenticationError.oversized }
        try beginRequest(control: true)
        defer { endRequest(control: true) }
        let verified = try authenticator.accept(packet)
        return try sealReply(windowReply(verified), mac: verified.sessionMAC, maximumBytes: min(4096, limits.maximumReplyBytes))
    }

    private nonisolated func windowReply(_ verified: ActorVerifiedCall) throws -> ActorAuthenticatedReply {
        guard case .sendWindow(let demand, let returned) = verified.call.request, let account = verified.sendAccount,
              verified.call.sendClaim == nil else { throw ActorAuthenticationError.forbidden }
        do {
            let granted = try sendCapacity.update(account, demand: demand, returned: returned)
            return .init(call: verified.call, response: .sendWindow(granted))
        } catch RoomSendWindowError.staleSession { throw ActorAuthenticationError.sessionExpired }
        catch { throw ActorAuthenticationError.invalidRequest }
    }

    nonisolated(nonsending) func exchange(_ packet: ActorSignedPacket,
                         onlyMessageBatch: Bool, onlyMessage: Bool = false) async throws -> ActorSignedPacket {
        let receivedAt = ContinuousClock.now
        try beginRequest()
        defer { endRequest() }
        if onlyMessageBatch, packet.body.count > RoomMessageBatchItem.maximumRequestBytes {
            throw ActorAuthenticationError.oversized
        }
        let verified = try authenticator.accept(packet)
        guard !verified.call.request.isSendWindowControl, verified.call.request.isMessageBatch == onlyMessageBatch, verified.call.request.isMessageSubmit == onlyMessage else {
            throw ActorAuthenticationError.invalidRequest
        }
        if isBoundedBatch(verified.call.request), packet.body.count > 65_536 {
            throw ActorAuthenticationError.oversized
        }
        let reply = try await exchangeTracedVerified(verified, receivedAt: receivedAt)
        let maximumBytes: Int
        if isBoundedBatch(verified.call.request) { maximumBytes = min(262_144, limits.maximumReplyBytes) }
        else { maximumBytes = limits.maximumReplyBytes }
        return try sealReply(reply, mac: verified.sessionMAC, maximumBytes: maximumBytes)
    }

    private nonisolated func sealReply(_ reply: ActorAuthenticatedReply, mac: ActorSessionMAC?,
        maximumBytes: Int) throws -> ActorSignedPacket {
        if let mac { return try mac.seal(reply, reply: true, maximumBytes: maximumBytes) }
        return try signer.sign(reply, maximumBytes: maximumBytes)
    }

    nonisolated(nonsending) func exchangeLocal(_ payload: ActorLocalPayload<ActorAuthenticatedCall>,
                       capability: ActorLocalCapability, generation: UUID) async throws
        -> ActorLocalPayload<ActorAuthenticatedReply> {
        let receivedAt = ContinuousClock.now
        let control = payload.body.request.isSendWindowControl
        if control, payload.byteCount > 4096 { throw ActorAuthenticationError.oversized }
        try beginRequest(control: control)
        defer { endRequest(control: control) }
        guard generation == localGeneration else { throw ActorAuthenticationError.wrongRecipient }
        let verified = try authenticator.acceptLocal(payload, capability: capability,
                                                           generation: generation)
        if control { return try ActorLocalPayload(windowReply(verified)) }
        if isBoundedBatch(verified.call.request), payload.byteCount > 65_536 {
            throw ActorAuthenticationError.oversized
        }
        let reply = try await IMReplyChannelState.$current.withValue(nil) {
            try await exchangeTracedVerified(verified, receivedAt: receivedAt)
        }
        let encoded = try ActorLocalPayload(reply)
        let maximumBytes: Int
        if isBoundedBatch(verified.call.request) { maximumBytes = min(262_144, limits.maximumReplyBytes) }
        else { maximumBytes = limits.maximumReplyBytes }
        guard encoded.byteCount <= maximumBytes else { throw ActorAuthenticationError.oversized }
        return encoded
    }

    private nonisolated(nonsending) func exchangeTracedVerified(_ verified: ActorVerifiedCall,
        receivedAt: ContinuousClock.Instant) async throws -> ActorAuthenticatedReply {
        guard SendPathTrace.enabled else {
            return try await exchangeVerified(verified)
        }
        let trace: SendPathTrace
        switch verified.call.request {
        case .roomCommand(.messaging(.sendOperation(let command))):
            guard let operation = try? command.identity.operation.rawOperationID else {
                return try await exchangeVerified(verified)
            }
            guard SendPathTrace.shouldCollect(operations: [operation]) else {
                return try await exchangeVerified(verified)
            }
            trace = SendPathTrace(operations: [operation], segment: "room_rpc")
        case .messageBatch(let items):
            let operations = items.compactMap { try? $0.operation.identity.operation.rawOperationID }
            guard SendPathTrace.shouldCollect(operations: operations) else {
                return try await exchangeVerified(verified)
            }
            trace = SendPathTrace(operations: operations, segment: "room_rpc_batch")
        case .policySnapshots:
            // Correlate to the caller's bounded trace marker using the existing
            // authenticated trace ID; no account or scope identifier is logged.
            trace = SendPathTrace(operations: [verified.call.traceID.uuidString], segment: "policy_rpc")
        default:
            return try await exchangeVerified(verified)
        }
        if let timing = IMRPCAdmission.inboundTiming {
            trace.record("receiver_decoded_frame_to_auth", from: timing.frameDecoded, to: receivedAt)
            trace.record("receiver_frame_to_task", from: timing.frameDecoded, to: timing.taskStarted)
            if let entered = CoreEndpointTrace.enteredAt {
                trace.record("receiver_task_to_endpoint", from: timing.taskStarted, to: entered)
                trace.record("receiver_endpoint_to_auth", from: entered, to: receivedAt)
            }
        }
        trace.record("receiver_authentication", from: receivedAt)
        if let enteredAt = verified.authenticationEnteredAt,
           let returnedAt = verified.authenticationReturnedAt {
            trace.record("receiver_auth_entry_wait", from: receivedAt, to: enteredAt)
            trace.record("receiver_auth_body", from: enteredAt, to: returnedAt)
            trace.record("receiver_auth_return_gap", from: returnedAt)
        }
        defer { trace.finish() }
        // Concurrent room invocations must not append their per-operation
        // boundaries to the shared batch trace.
        let isMessageBatch = verified.call.request.isMessageBatch
        let roomTrace = isMessageBatch ? nil : trace
        return try await SendPathTrace.$current.withValue(roomTrace) {
            trace.mark("receiver_dispatch")
            let reply = try await exchangeVerified(verified, batchTrace: isMessageBatch ? trace : nil)
            trace.mark("receiver_result_ready")
            return reply
        }
    }

    private nonisolated(nonsending) func exchangeVerified(_ verified: ActorVerifiedCall,
        batchTrace: SendPathTrace? = nil) async throws -> ActorAuthenticatedReply {
        guard requestAdmission.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let request = verified.call.request
        let shards: Set<String>
        switch request {
        case .recoveryBatch, .forwardPair: shards = []
        case .messageBatch, .roomCommand: shards = [] // Checked against the Core-resolved owner for each item.
        default: shards = [requestShard(request)]
        }
        let authorizedShards = allowedShards.intersection(authenticator.authorizedSources(for: verified.call.serviceID, configured: serviceShardAccess[verified.call.serviceID]))
        guard !authorizedShards.isEmpty, shards.isSubset(of: authorizedShards) else {
            throw ActorAuthenticationError.forbidden
        }
        let recovered: Bool
        if case .recoveryBatch = request {
            guard recoveryAdmission.withLock({ $0.acquire(verified.call.serviceID) }) else {
                return .init(call: verified.call, response: .failure(.notAccepted(.overloaded)))
            }
            recovered = true
        } else { recovered = false }
        defer { if recovered { recoveryAdmission.withLock { $0.release(verified.call.serviceID) } } }
        let settled: (@Sendable (Int) -> Void)?
        if let costs = request.measuredSendBytes {
            guard let account = verified.sendAccount, let claim = verified.call.sendClaim else {
                throw ActorAuthenticationError.invalidRequest
            }
            do { try account.accept(claim, measured: costs, replyPath: IMReplyChannelState.current) } catch {
                rejectedClaims.wrappingAdd(1, ordering: .relaxed)
                throw ActorAuthenticationError.invalidRequest
            }
            settled = { index in account.finish(claim.batch, item: index) }
        } else {
            guard verified.call.sendClaim == nil else { throw ActorAuthenticationError.invalidRequest }
            settled = nil
        }
        defer { if !request.isMessageBatch { settled?(0) } }
        let response: ActorRPCResponse
        do {
            if case .roomCommand(.messaging(.recoverSendOperation(let recovery))) = request, recovery.action == .query {
                response = .result(.messaging(.sendOperation(try await addressing.queryReceipt(recovery,
                    authorizedShards: authorizedShards, deadline: verified.deadline))))
            } else if case .roomCommand(let invocation) = request {
                let token = try await addressing.token(for: invocation.roomID, authorizedShards: authorizedShards, deadline: verified.deadline)
                if case .roomSubscription(.activate(let value)) = invocation, value.fence.activation != token {
                    throw RoomCallFailure.notAccepted(.staleActivation)
                }
                if case .roomSubscription(.reset(let value)) = invocation, value.expectedFence.activation != token {
                    throw RoomCallFailure.notAccepted(.staleActivation)
                }
                if case .roomSubscription(.unsubscribe(let value)) = invocation, value.expectedFence.activation != token {
                    throw RoomCallFailure.notAccepted(.staleActivation)
                }
                response = try await invokeRoom(token: token, request: invocation, deadline: verified.deadline, joinDispatchedWork: settled != nil)
            } else {
                let sendPart: MessageBatchPartSender?
                if request.isMessageBatch, let send = IMReplyParts.send {
                    sendPart = { [self] results in
                        let reply = ActorAuthenticatedReply(call: verified.call, response: .messageBatch(results))
                        let packet = try sealReply(reply, mac: verified.sessionMAC,
                            maximumBytes: min(RoomMessageBatchItem.maximumReplyBytes, limits.maximumReplyBytes))
                        var bytes = ByteBuffer()
                        bytes.reserveCapacity(packet.wireByteCount)
                        try packet.encodeWire(into: &bytes)
                        try await send(bytes)
                    }
                } else {
                    sendPart = nil
                }
                if case .messageBatch(let items) = request {
                    response = .messageBatch(await invokeMessageBatch(items, authorizedShards: authorizedShards,
                        deadline: verified.deadline, sendPart: sendPart, trace: batchTrace, settled: settled))
                } else {
                    response = try await dispatch(request, authorizedShards: authorizedShards, deadline: verified.deadline, sendPart: sendPart, batchTrace: batchTrace)
                }
                batchTrace?.mark("receiver_batch_caller_resumed")
            }
        }
        catch let failure as RoomCallFailure { response = .failure(failure) }
        catch let leaseError as RoomActorStateError where leaseError == .roomNotFound {
            response = .failure(.notAccepted(.notFound))
        } catch {
            // 调用可能已进入 SQL。不能依据此处捕获的错误
            // 虚构回滚或确定未被接受的结果。
            response = .failure(.outcomeUnknown)
        }
        return ActorAuthenticatedReply(call: verified.call, response: response)
    }

    public nonisolated func inFlightRequestCount() -> Int { requestAdmission.withLock { $0.active + $0.windowControls } }

    private nonisolated func beginRequest(control: Bool = false) throws {
        try requestAdmission.withLock { value in
            if control {
                guard value.accepting, value.windowControls < min(64, maximumInboundRequests) else { throw ActorAuthenticationError.overloaded }
                value.windowControls += 1
                return
            }
            guard value.accepting, value.active < maximumInboundRequests else {
                throw ActorAuthenticationError.overloaded
            }
            value.active += 1
        }
    }
    private nonisolated func endRequest(control: Bool = false) {
        requestAdmission.withLock { value in
            if control { value.windowControls = max(0, value.windowControls - 1); return }
            guard value.active > 0 else {
                assertionFailure("RoomClusterEndpoint.endRequest underflow")
                return
            }
            value.active -= 1
        }
    }

    private typealias MessageBatchPartSender = @Sendable ([RoomMessageBatchReplyItem]) async throws -> Void
    private enum MessageBatchCompletion: Sendable {
        case item(Int, RoomMessageBatchOutcome)
        case flushDue
        case partSettled(unsent: [RoomMessageBatchReplyItem])
    }

    private func dispatch(_ request: ActorRPCRequest, authorizedShards: Set<String>, deadline: ContinuousClock.Instant,
        sendPart: MessageBatchPartSender?, batchTrace: SendPathTrace?) async throws -> ActorRPCResponse {
        switch request {
        case .forwardPair(let pair):
            let token = try await addressing.token(for: pair.targetRoomID, authorizedShards: authorizedShards, deadline: deadline)
            _ = try await addressing.token(for: pair.source.roomID, authorizedShards: authorizedShards, deadline: deadline)
            guard let forwardPairs else { throw RoomCallFailure.notAccepted(.unavailable) }
            guard await host.isReady(token: token) else { throw RoomCallFailure.notAccepted(.staleActivation) }
            let result = try await forwardPairs.forwardPair(pair, token: token, deadline: deadline)
            guard result.sourceMessageID == pair.source.messageID, result.targetRoomID == pair.targetRoomID else {
                throw RoomCallFailure.outcomeUnknown
            }
            return .forwardPair(result)
        case .policyPressure(let endpoint):
            guard let policyMutations else { throw RoomCallFailure.notAccepted(.unavailable) }
            return .policyPressure(try await policyMutations.pressure(endpoint: endpoint))
        case .mutatePolicy(let mutation):
            guard let policyMutations else { throw RoomCallFailure.notAccepted(.unavailable) }
            let receipt: PolicyMutationReceiptWire
            do { receipt = try await policyMutations.mutatePolicy(mutation, deadline: deadline) }
            catch PolicyMutationServiceError.identityConflict { return .policyMutationIdentityConflict(mutation) }
            guard receipt.matches(mutation) else { throw RoomCallFailure.outcomeUnknown }
            return .policyMutationCommitted(receipt)
        case .policySnapshots(let request):
            guard let policyOwnership else { throw RoomCallFailure.notAccepted(.unavailable) }
            let batch = try await policyOwnership.policySnapshots(request, deadline: deadline)
            guard batch.session.source == identity, batch.session.recipient == request.subscriber.host,
                  batch.interestRevision == request.interestRevision,
                  batch.snapshots.count == request.scopes.count,
                  Set(batch.snapshots.map { $0.scope.key }) == Set(request.scopes.map(\.key)) else {
                throw RoomCallFailure.outcomeUnknown
            }
            return .policySnapshots(batch)
        case .releasePolicyInterests(let request):
            guard let policyOwnership else { throw RoomCallFailure.notAccepted(.unavailable) }
            try await policyOwnership.releasePolicyInterests(request, deadline: deadline)
            return .acknowledged
        case .updatePolicySnapshot(let request):
            guard let policyOwnership else { throw RoomCallFailure.notAccepted(.unavailable) }
            try await policyOwnership.updatePolicySnapshot(request, deadline: deadline)
            return .acknowledged
        case .roomCommand: throw RoomCallFailure.notAccepted(.invalidRequest) // dispatched before the control actor hop
        case .sendWindow, .messageBatch: throw ActorAuthenticationError.invalidRequest
        case .recoveryBatch(let queries):
            return .recoveryBatch(await addressing.recover(queries, authorizedShards: authorizedShards, deadline: deadline))

        }
    }

    private nonisolated func invokeMessageBatch(_ items: [RoomMessageBatchItem], authorizedShards: Set<String>,
        deadline: ContinuousClock.Instant, sendPart: MessageBatchPartSender?,
        trace: SendPathTrace?, settled: (@Sendable (Int) -> Void)?) async -> [RoomMessageBatchReplyItem] {
        let results = await withTaskGroup(of: MessageBatchCompletion.self) { group in
            for (index, item) in items.enumerated() {
                group.addTask { [addressing, host] in
                    guard deadline > .now, !Task.isCancelled else {
                        return .item(index, .failure(.notAccepted(Task.isCancelled ? .cancelled : .deadlineExceeded)))
                    }
                    do {
                        let token = try await addressing.token(for: item.request.roomID, authorizedShards: authorizedShards, deadline: deadline)
                        let response = try await host.invoke(token: token, request: item.request, deadline: deadline, joinDispatchedWork: true)
                        return .item(index, .result(response))
                    } catch let failure as RoomCallFailure {
                        return .item(index, .failure(failure))
                    } catch {
                        return .item(index, .failure(.outcomeUnknown))
                    }
                }
            }
            var pending: [RoomMessageBatchReplyItem] = []
            pending.reserveCapacity(items.count)
            var sender = sendPart
            var completed = 0
            // When only a few rooms are ready the one-millisecond timer releases them.
            // A completed batch always publishes its tail immediately, including small batches.
            let partSize = 16
            var flushScheduled = false
            var flushRequested = false
            var writingPart = false
            while let event = await group.next() {
                switch event {
                case .item(let index, let outcome):
                    pending.append(.init(index: index, outcome: outcome))
                    settled?(index)
                    completed += 1
                    if completed == 1 { trace?.mark("receiver_batch_first_room_result") }
                    if completed == items.count { trace?.mark("receiver_batch_last_room_result") }
                case .flushDue:
                    flushScheduled = false
                    flushRequested = !pending.isEmpty
                case .partSettled(let unsent):
                    if !unsent.isEmpty {
                        // A failed part still owns these results. Include them
                        // once in the terminal reply and stop emitting parts.
                        pending.insert(contentsOf: unsent, at: 0)
                        sender = nil
                    }
                    writingPart = false
                }
                let allRoomsSettled = completed == items.count
                if allRoomsSettled && !writingPart && (sender == nil || pending.isEmpty) {
                    group.cancelAll() // Only an optional flush timer can still be running.
                    break
                }
                guard let emit = sender, !writingPart, !pending.isEmpty else { continue }
                // Flush the batch tail immediately. The terminal carries only results
                // that could not be handed off to the ordered part writer.
                if allRoomsSettled {
                    // There is no room result left to collect while this write suspends.
                    // Preserve early settlement before the terminal and remove one child-task handoff.
                    let began = trace.map { _ in ContinuousClock.now }
                    do {
                        try await emit(pending)
                        pending.removeAll(keepingCapacity: false)
                    } catch { /* The terminal retains every unsent item. */ }
                    if let began { trace?.record("receiver_batch_part_write", from: began) }
                    group.cancelAll()
                    break
                }
                guard flushRequested || pending.count >= partSize else {
                    if !flushScheduled {
                        flushScheduled = true
                        // One timer per call caps receipt collection without polling idle batches.
                        let flushAt = min(deadline, ContinuousClock.now + .milliseconds(1))
                        group.addTask {
                            try? await Task.sleep(until: flushAt)
                            return .flushDue
                        }
                    }
                    continue
                }
                // Keep collecting completed rooms while one ordered part writes.
                // The terminal frame waits for that write to settle.
                let part = pending
                writingPart = true
                flushRequested = false
                pending = []
                let queuedAt = trace.map { _ in ContinuousClock.now }
                group.addTask {
                    let startedAt = queuedAt.map { _ in ContinuousClock.now }
                    if let queuedAt, let startedAt {
                        trace?.record("receiver_batch_part_start_wait", from: queuedAt, to: startedAt)
                    }
                    defer {
                        if let startedAt { trace?.record("receiver_batch_part_write", from: startedAt) }
                    }
                    do {
                        try await emit(part)
                        return .partSettled(unsent: [])
                    } catch {
                        return .partSettled(unsent: part)
                    }
                }
            }
            trace?.mark("receiver_batch_collector_settled")
            return pending
        }
        trace?.mark("receiver_batch_group_joined")
        return results
    }

    /// A physical room actor keeps its request across authentication and room
    /// execution. It never rejoins the node-wide control actor's mailbox.
    private nonisolated(nonsending) func invokeRoom(token: RoomActivationToken, request: RoomRequest,
        deadline: ContinuousClock.Instant, joinDispatchedWork: Bool) async throws -> ActorRPCResponse {
        SendPathTrace.current?.mark("receiver_invoke_enter")
        SendPathTrace.current?.mark("receiver_host_dispatch")
        let result = try await host.invoke(token: token, request: request, deadline: deadline, joinDispatchedWork: joinDispatchedWork)
        SendPathTrace.current?.mark("receiver_host_return")
        return .result(result)
    }

    private nonisolated func isBoundedBatch(_ request: ActorRPCRequest) -> Bool {
        switch request { case .recoveryBatch, .messageBatch: true; default: false }
    }

    private nonisolated func requestShard(_ request: ActorRPCRequest) -> String {
        switch request {
        case .policySnapshots(let request): request.endpoint
        case .updatePolicySnapshot(let request): request.endpoint
        case .releasePolicyInterests(let request): request.endpoint
        case .forwardPair: ""
        case .policyPressure(let endpoint): endpoint
        case .mutatePolicy(let mutation): mutation.endpoint
        case .roomCommand, .recoveryBatch, .messageBatch, .sendWindow: ""

        }
    }


}

/// Actor-owned admission. SQL recovery cannot consume lease-maintenance slots.
/// Recovery capacity is bounded by authenticated peers and the outer
/// request limit; each peer can hold at most two batches of at most 64 rooms.
struct RoomRecoveryAdmission {
    private var active = 0
    private var peers: [ActorServiceID: Int] = [:]

    mutating func acquire(_ peer: ActorServiceID) -> Bool {
        guard active < 4, peers[peer, default: 0] < 2 else { return false }
        active += 1
        peers[peer, default: 0] += 1
        return true
    }

    mutating func release(_ peer: ActorServiceID) {
        guard let count = peers[peer], count > 0 else {
            assertionFailure("RoomClusterEndpoint peer release underflow")
            return
        }
        active = max(0, active - 1)
        if count == 1 { peers.removeValue(forKey: peer) } else { peers[peer] = count - 1 }
    }
}
