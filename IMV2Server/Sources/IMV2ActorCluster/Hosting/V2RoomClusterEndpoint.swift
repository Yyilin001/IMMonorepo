import Distributed
import IMActorSystem
import Foundation
import NIOCore
import Synchronization
import IMV2ActorContracts
import IMV2ActorRuntime
import IMV2Core

/// Implementations return only after the room's actual revocation transaction
/// commits. The Cluster layer authenticates callers and exact signed replies.
public enum V2PolicyMutationServiceError: Error, Sendable { case identityConflict }

public protocol V2PolicyMutationServing: Sendable {
    func pressure(endpoint: String) async throws -> V2PolicyDirectoryPressure
    func mutatePolicy(_ request: V2PolicyMutationWire, deadline: ContinuousClock.Instant) async throws -> V2PolicyMutationReceiptWire
}

public protocol V2PolicyOwnershipServing: Sendable {
    func policySnapshots(_ request: V2PolicySnapshotRequestWire, deadline: ContinuousClock.Instant) async throws -> V2PolicySnapshotBatchWire
    func updatePolicySnapshot(_ request: V2PolicySnapshotUpdateWire, deadline: ContinuousClock.Instant) async throws
    func releasePolicyInterests(_ request: V2PolicyInterestReleaseWire, deadline: ContinuousClock.Instant) async throws
}
extension V2PolicyOwnershipServing {
    public func policySnapshots(_ request: V2PolicySnapshotRequestWire, deadline: ContinuousClock.Instant) async throws -> V2PolicySnapshotBatchWire {
        throw V2RoomCallFailure.notAccepted(.unavailable)
    }
    public func releasePolicyInterests(_ request: V2PolicyInterestReleaseWire, deadline: ContinuousClock.Instant) async throws {
        throw V2RoomCallFailure.notAccepted(.unavailable)
    }
    public func updatePolicySnapshot(_ request: V2PolicySnapshotUpdateWire, deadline: ContinuousClock.Instant) async throws {
        throw V2RoomCallFailure.notAccepted(.unavailable)
    }

}

/// The host owns reservations and their physical SQL completion. Callers never
/// provide reservation grants or classify the remote transaction's outcome.
public protocol V2RoomForwardPairServing: Sendable {
    func forwardPair(_ pair: V2ActorForwardPairWire, token: V2RoomActivationToken,
        deadline: ContinuousClock.Instant) async throws -> V2ActorForwardMessageResultWire
}

/// Independent control and room services share only the authenticated endpoint
/// shape. A control service owns its own admission and lifecycle budget.
public protocol V2ActorHostInboundServing: Sendable {
    func closeSession(_ packet: V2ActorSignedPacket) async throws
    func openSession(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket
    func exchange(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket
}

private enum V2CoreEndpointTrace {
    @TaskLocal static var enteredAt: ContinuousClock.Instant?
}

protocol V2MessageBatchInboundServing: V2ActorHostInboundServing {
    func updateSendWindow(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket
    func exchangeMessage(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket
    func exchangeMessageBatch(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket
}

/// Retained by its local endpoint. The runtime holds only a weak capture.
private final class V2RoomHostUnaryReceiver: Sendable {
    let service: any V2ActorHostInboundServing
    init(_ service: any V2ActorHostInboundServing) { self.service = service }

    nonisolated(nonsending) func receiveWindow(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        guard let room = service as? any V2MessageBatchInboundServing else { throw V2ActorAuthenticationError.forbidden }
        return try await room.updateSendWindow(packet)
    }

    nonisolated(nonsending) func receiveBatch(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        guard let roomService = service as? any V2MessageBatchInboundServing else {
            throw V2ActorAuthenticationError.forbidden
        }
        guard V2SendPathTrace.enabled else { return try await roomService.exchangeMessageBatch(packet) }
        return try await V2CoreEndpointTrace.$enteredAt.withValue(.now) {
            try await roomService.exchangeMessageBatch(packet)
        }
    }
}

/// 已认证的控制／房间 RPC 入口。ActorID 通过可信发现或配置分发。
public distributed actor V2RoomHostEndpoint {
    public typealias ActorSystem = IMActorSystem
    private let service: any V2ActorHostInboundServing

    private let unaryReceiver: V2RoomHostUnaryReceiver

    private init(actorSystem: IMActorSystem, receiver: V2RoomHostUnaryReceiver) {
        self.actorSystem = actorSystem
        self.service = receiver.service
        self.unaryReceiver = receiver
    }

    public static func hosted(actorSystem: IMActorSystem, service: any V2ActorHostInboundServing) throws -> V2RoomHostEndpoint {
        let receiver = V2RoomHostUnaryReceiver(service)
        let endpoint = V2RoomHostEndpoint(actorSystem: actorSystem, receiver: receiver)
        try actorSystem.bindConcurrentUnary(on: endpoint, id: V2ActorRPCManifest.submitMessageBatchID, traffic: .message) {
            [weak receiver] (packet: V2ActorSignedPacket) -> V2ActorSignedPacket in
            guard let receiver else { throw IMActorError.unknownActor }
            return try await receiver.receiveBatch(packet)
        }
        try actorSystem.bindConcurrentUnary(on: endpoint, id: V2ActorRPCManifest.updateSendWindowID, traffic: .control) {
            [weak receiver] (packet: V2ActorSignedPacket) -> V2ActorSignedPacket in
            guard let receiver else { throw IMActorError.unknownActor }
            return try await receiver.receiveWindow(packet)
        }
        return endpoint
    }

    public distributed func closeSession(_ packet: V2ActorSignedPacket) async throws {
        try await service.closeSession(packet)
    }
    public distributed func openSession(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        try await service.openSession(packet)
    }

    public distributed func exchange(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        try await service.exchange(packet)
    }
    public distributed func transfer(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        try await service.exchange(packet)
    }
    public distributed func updateSendWindow(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        try await unaryReceiver.receiveWindow(packet)
    }
    public distributed func submitMessage(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        guard let roomService = service as? any V2MessageBatchInboundServing else { throw V2ActorAuthenticationError.forbidden }
        return try await roomService.exchangeMessage(packet)
    }
    public distributed func submitMessageBatch(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        try await unaryReceiver.receiveBatch(packet)
    }
}

extension V2ActorRPCRequest {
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
public actor V2RoomClusterInboundService: V2MessageBatchInboundServing {
    private let identity: V2ActorHostIdentity
    private let addressing: V2RoomCoreAddressing
    private let host: V2RoomActivationHost<V2RoomRequest, V2RoomResponse>
    private let authenticator: V2ActorSessionAuthenticator
    private let signer: V2ActorSigningIdentity
    private let limits: V2ActorAuthenticationLimits
    private let allowedShards: Set<String>
    private let serviceShardAccess: [V2ActorServiceID: Set<String>]
    private let policyMutations: (any V2PolicyMutationServing)?
    private let policyOwnership: (any V2PolicyOwnershipServing)?
    private let forwardPairs: (any V2RoomForwardPairServing)?
    private let maximumInboundRequests: Int
    private let localGeneration: UUID
    private var accepting = true
    private struct RequestAdmission: Sendable {
        var accepting = true
        var active = 0
        var windowControls = 0
    }
    private nonisolated let requestAdmission = Mutex(RequestAdmission())
    private nonisolated let recoveryAdmission = Mutex(V2RoomRecoveryAdmission())
    private nonisolated let sendCapacity: V2CoreSendCapacity
    private nonisolated let rejectedClaims = Atomic<UInt64>(0)
    nonisolated var sendWindowOccupancy: [String: UInt64] { sendCapacity.snapshot() }
    nonisolated var sendWindowClaimRejections: UInt64 { rejectedClaims.load(ordering: .relaxed) }

    public init(identity: V2ActorHostIdentity,
                host: V2RoomActivationHost<V2RoomRequest, V2RoomResponse>,
                addressing: V2RoomCoreAddressing, authenticator: V2ActorSessionAuthenticator,
                signer: V2ActorSigningIdentity,
                limits: V2ActorAuthenticationLimits,
                allowedShards: Set<String>,
                serviceShardAccess: [V2ActorServiceID: Set<String>],
                maximumInboundRequests: Int,
                maximumSendWindowRequests: Int? = nil, maximumSendWindowBytes: Int? = nil,
                localGeneration: UUID = UUID(),
                policyOwnership: (any V2PolicyOwnershipServing)? = nil,
                policyMutations: (any V2PolicyMutationServing)? = nil,
                forwardPairs: (any V2RoomForwardPairServing)? = nil) throws {
        guard !allowedShards.isEmpty, !serviceShardAccess.isEmpty,
              maximumInboundRequests > 0,
              serviceShardAccess.values.allSatisfy({ !$0.isEmpty && $0.isSubset(of: allowedShards) })
        else { throw V2ActorAuthenticationError.invalidConfiguration }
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
        guard slots > 0, bytes > 0 else { throw V2ActorAuthenticationError.invalidConfiguration }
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

    public func closeSession(_ packet: V2ActorSignedPacket) async throws {
        try beginRequest()
        defer { endRequest() }
        try authenticator.closeSession(packet)
    }

    public func openSession(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        try beginRequest()
        defer { endRequest() }
        let grant = try authenticator.openSession(packet, sendCapacity: sendCapacity)
        guard accepting else { throw V2ActorAuthenticationError.overloaded }
        return try signer.sign(grant, maximumBytes: limits.maximumReplyBytes)
    }

    func openLocalSession(_ packet: V2ActorSignedPacket, generation: UUID) async throws
        -> (V2ActorSignedPacket, V2ActorLocalCapability) {
        try beginRequest()
        defer { endRequest() }
        guard generation == localGeneration else { throw V2ActorAuthenticationError.wrongRecipient }
        let (grant, capability) = try authenticator.openLocalSession(packet, generation: generation, sendCapacity: sendCapacity)
        guard accepting else { throw V2ActorAuthenticationError.overloaded }
        return (try signer.sign(grant, maximumBytes: limits.maximumReplyBytes), capability)
    }

    public nonisolated(nonsending) func exchange(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        try await exchange(packet, onlyMessageBatch: false)
    }

    // Every Gateway addresses the same distributed host endpoint. Keep packet
    // authentication and receipt encoding off that endpoint's serial executor.
    @concurrent nonisolated func exchangeMessage(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        try await exchange(packet, onlyMessageBatch: false, onlyMessage: true)
    }

    @concurrent nonisolated func exchangeMessageBatch(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        try await exchange(packet, onlyMessageBatch: true)
    }

    nonisolated func updateSendWindow(_ packet: V2ActorSignedPacket) async throws -> V2ActorSignedPacket {
        let entered = V2SendPathTrace.enabled ? ContinuousClock.now : nil
        guard packet.body.count <= 4096 else { throw V2ActorAuthenticationError.oversized }
        try beginRequest(control: true)
        defer { endRequest(control: true) }
        let verified = try authenticator.accept(packet)
        let trace: V2SendPathTrace?
        if let entered, V2SendPathTrace.shouldCollect(operations: [verified.call.attemptID.uuidString]) {
            trace = V2SendPathTrace(operations: [verified.call.attemptID.uuidString], segment: "core_window_control")
            if let timing = IMRPCAdmission.inboundTiming {
                trace?.record("control_frame_to_task", from: timing.frameDecoded, to: timing.taskStarted)
                trace?.record("control_task_to_service", from: timing.taskStarted, to: entered)
            }
            trace?.record("control_admission_and_authentication", from: entered)
        } else { trace = nil }
        defer { trace?.finish() }
        let start = trace.map { _ in ContinuousClock.now }
        let result = try windowReply(verified)
        if let start { trace?.record("control_reclaim_and_grant", from: start) }
        return try sealReply(result, mac: verified.sessionMAC, maximumBytes: min(4096, limits.maximumReplyBytes))
    }

    private nonisolated func windowReply(_ verified: V2ActorVerifiedCall) throws -> V2ActorAuthenticatedReply {
        guard case .sendWindow(let demand, let returned) = verified.call.request, let account = verified.sendAccount,
              verified.call.sendClaim == nil else { throw V2ActorAuthenticationError.forbidden }
        do {
            let granted = try sendCapacity.update(account, demand: demand, returned: returned)
            return .init(call: verified.call, response: .sendWindow(granted))
        } catch V2RoomSendWindowError.staleSession { throw V2ActorAuthenticationError.sessionExpired }
        catch { throw V2ActorAuthenticationError.invalidRequest }
    }

    nonisolated(nonsending) func exchange(_ packet: V2ActorSignedPacket,
                         onlyMessageBatch: Bool, onlyMessage: Bool = false) async throws -> V2ActorSignedPacket {
        let receivedAt = ContinuousClock.now
        try beginRequest()
        defer { endRequest() }
        if onlyMessageBatch, packet.body.count > V2RoomMessageBatchItem.maximumRequestBytes {
            throw V2ActorAuthenticationError.oversized
        }
        let verified = try authenticator.accept(packet)
        guard !verified.call.request.isSendWindowControl, verified.call.request.isMessageBatch == onlyMessageBatch, verified.call.request.isMessageSubmit == onlyMessage else {
            throw V2ActorAuthenticationError.invalidRequest
        }
        if isBoundedBatch(verified.call.request), packet.body.count > 65_536 {
            throw V2ActorAuthenticationError.oversized
        }
        let reply = try await exchangeTracedVerified(verified, receivedAt: receivedAt)
        let maximumBytes: Int
        if isBoundedBatch(verified.call.request) { maximumBytes = min(262_144, limits.maximumReplyBytes) }
        else { maximumBytes = limits.maximumReplyBytes }
        return try sealReply(reply, mac: verified.sessionMAC, maximumBytes: maximumBytes)
    }

    private nonisolated func sealReply(_ reply: V2ActorAuthenticatedReply, mac: V2ActorSessionMAC?,
        maximumBytes: Int) throws -> V2ActorSignedPacket {
        if let mac { return try mac.seal(reply, reply: true, maximumBytes: maximumBytes) }
        return try signer.sign(reply, maximumBytes: maximumBytes)
    }

    nonisolated(nonsending) func exchangeLocal(_ payload: V2ActorLocalPayload<V2ActorAuthenticatedCall>,
                       capability: V2ActorLocalCapability, generation: UUID) async throws
        -> V2ActorLocalPayload<V2ActorAuthenticatedReply> {
        let receivedAt = ContinuousClock.now
        let control = payload.body.request.isSendWindowControl
        if control, payload.byteCount > 4096 { throw V2ActorAuthenticationError.oversized }
        try beginRequest(control: control)
        defer { endRequest(control: control) }
        guard generation == localGeneration else { throw V2ActorAuthenticationError.wrongRecipient }
        let verified = try authenticator.acceptLocal(payload, capability: capability,
                                                           generation: generation)
        if control { return try V2ActorLocalPayload(windowReply(verified)) }
        if isBoundedBatch(verified.call.request), payload.byteCount > 65_536 {
            throw V2ActorAuthenticationError.oversized
        }
        let reply = try await IMReplyChannelState.$current.withValue(nil) {
            try await exchangeTracedVerified(verified, receivedAt: receivedAt)
        }
        let encoded = try V2ActorLocalPayload(reply)
        let maximumBytes: Int
        if isBoundedBatch(verified.call.request) { maximumBytes = min(262_144, limits.maximumReplyBytes) }
        else { maximumBytes = limits.maximumReplyBytes }
        guard encoded.byteCount <= maximumBytes else { throw V2ActorAuthenticationError.oversized }
        return encoded
    }

    private nonisolated(nonsending) func exchangeTracedVerified(_ verified: V2ActorVerifiedCall,
        receivedAt: ContinuousClock.Instant) async throws -> V2ActorAuthenticatedReply {
        guard V2SendPathTrace.enabled else {
            return try await exchangeVerified(verified)
        }
        let trace: V2SendPathTrace
        switch verified.call.request {
        case .roomCommand(.messaging(.sendOperation(let command))):
            guard let operation = try? command.identity.operation.rawOperationID else {
                return try await exchangeVerified(verified)
            }
            guard V2SendPathTrace.shouldCollect(operations: [operation]) else {
                return try await exchangeVerified(verified)
            }
            trace = V2SendPathTrace(operations: [operation], segment: "room_rpc")
        case .messageBatch(let items):
            let operations = items.compactMap { try? $0.operation.identity.operation.rawOperationID }
            guard V2SendPathTrace.shouldCollect(operations: operations) else {
                return try await exchangeVerified(verified)
            }
            trace = V2SendPathTrace(operations: operations, segment: "room_rpc_batch")
        case .policySnapshots:
            // Correlate to the caller's bounded trace marker using the existing
            // authenticated trace ID; no account or scope identifier is logged.
            trace = V2SendPathTrace(operations: [verified.call.traceID.uuidString], segment: "policy_rpc")
        default:
            return try await exchangeVerified(verified)
        }
        if let timing = IMRPCAdmission.inboundTiming {
            trace.record("receiver_decoded_frame_to_auth", from: timing.frameDecoded, to: receivedAt)
            trace.record("receiver_frame_to_task", from: timing.frameDecoded, to: timing.taskStarted)
            if let entered = V2CoreEndpointTrace.enteredAt {
                let stages = timing.stages.withLock { $0 }
                if let checked = stages.envelopeChecked, let invoking = stages.invoking,
                   let start = stages.argumentStart, let end = stages.argumentEnd {
                    trace.record("receiver_task_to_envelope", from: timing.taskStarted, to: checked)
                    trace.record("receiver_envelope_to_invocation", from: checked, to: invoking)
                    trace.record("receiver_invocation_to_argument", from: invoking, to: start)
                    trace.record("receiver_argument_decode", from: start, to: end)
                    trace.record("receiver_argument_to_endpoint", from: end, to: entered)
                }
                trace.record("receiver_task_to_endpoint", from: timing.taskStarted, to: entered)
                trace.record("receiver_endpoint_to_auth", from: entered, to: receivedAt)
            }
        }
        trace.record("receiver_authentication", from: receivedAt)
        if let timing = IMRPCAdmission.inboundTiming, timing.onMessageWorkers {
            trace.record("receiver_message_worker_wait", from: timing.frameDecoded, to: timing.taskStarted)
        }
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
        return try await V2SendPathTrace.$current.withValue(roomTrace) {
            trace.mark("receiver_dispatch")
            let reply = try await exchangeVerified(verified, batchTrace: isMessageBatch ? trace : nil)
            trace.mark("receiver_result_ready")
            return reply
        }
    }

    private nonisolated(nonsending) func exchangeVerified(_ verified: V2ActorVerifiedCall,
        batchTrace: V2SendPathTrace? = nil) async throws -> V2ActorAuthenticatedReply {
        guard requestAdmission.withLock({ $0.accepting }) else { throw V2ActorAuthenticationError.overloaded }
        let request = verified.call.request
        let shards: Set<String>
        switch request {
        case .recoveryBatch, .forwardPair: shards = []
        case .messageBatch, .roomCommand: shards = [] // Checked against the Core-resolved owner for each item.
        default: shards = [requestShard(request)]
        }
        let authorizedShards = allowedShards.intersection(authenticator.authorizedSources(for: verified.call.serviceID, configured: serviceShardAccess[verified.call.serviceID]))
        guard !authorizedShards.isEmpty, shards.isSubset(of: authorizedShards) else {
            throw V2ActorAuthenticationError.forbidden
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
                throw V2ActorAuthenticationError.invalidRequest
            }
            do { try account.accept(claim, measured: costs, replyPath: IMReplyChannelState.current) } catch {
                rejectedClaims.wrappingAdd(1, ordering: .relaxed)
                throw V2ActorAuthenticationError.invalidRequest
            }
            settled = { index in account.finish(claim.batch, item: index) }
        } else {
            guard verified.call.sendClaim == nil else { throw V2ActorAuthenticationError.invalidRequest }
            settled = nil
        }
        defer { if !request.isMessageBatch { settled?(0) } }
        let response: V2ActorRPCResponse
        do {
            if case .roomCommand(.messaging(.recoverSendOperation(let recovery))) = request, recovery.action == .query {
                response = .result(.messaging(.sendOperation(try await addressing.queryReceipt(recovery,
                    authorizedShards: authorizedShards, deadline: verified.deadline))))
            } else if case .roomCommand(let invocation) = request {
                let token = try await addressing.token(for: invocation.roomID, authorizedShards: authorizedShards, deadline: verified.deadline)
                if case .roomSubscription(.activate(let value)) = invocation, value.fence.activation != token {
                    throw V2RoomCallFailure.notAccepted(.staleActivation)
                }
                if case .roomSubscription(.reset(let value)) = invocation, value.expectedFence.activation != token {
                    throw V2RoomCallFailure.notAccepted(.staleActivation)
                }
                if case .roomSubscription(.unsubscribe(let value)) = invocation, value.expectedFence.activation != token {
                    throw V2RoomCallFailure.notAccepted(.staleActivation)
                }
                response = try await invokeRoom(token: token, request: invocation, deadline: verified.deadline, joinDispatchedWork: settled != nil)
            } else {
                let sendPart: MessageBatchPartSender?
                if request.isMessageBatch, let send = IMReplyParts.send {
                    let sample: IMReplyParts.Sample? = batchTrace.map { trace in
                        { @Sendable stage, start, end in trace.record(stage, from: start, to: end) }
                    }
                    sendPart = { [self] results in
                        let began = sample.map { _ in ContinuousClock.now }
                        let reply = V2ActorAuthenticatedReply(call: verified.call, response: .messageBatch(results))
                        let packet = try sealReply(reply, mac: verified.sessionMAC,
                            maximumBytes: min(V2RoomMessageBatchItem.maximumReplyBytes, limits.maximumReplyBytes))
                        var bytes = ByteBuffer()
                        bytes.reserveCapacity(packet.wireByteCount)
                        try packet.encodeWire(into: &bytes)
                        if let began { sample?("receiver_part_encode", began, .now) }
                        try await send.write(bytes, sample)
                    }
                } else {
                    sendPart = nil
                }
                if case .messageBatch(let items) = request {
                    response = .messageBatch(await invokeMessageBatch(items, authorizedShards: authorizedShards,
                        deadline: verified.deadline, sendPart: sendPart,
                        replyExecutor: verified.sessionMAC != nil ? IMReplyParts.send?.executor : nil, trace: batchTrace, settled: settled))
                } else {
                    response = try await dispatch(request, authorizedShards: authorizedShards, deadline: verified.deadline, sendPart: sendPart, batchTrace: batchTrace)
                }
                batchTrace?.mark("receiver_batch_caller_resumed")
            }
        }
        catch let failure as V2RoomCallFailure { response = .failure(failure) }
        catch let leaseError as V2RoomActorStateError where leaseError == .roomNotFound {
            response = .failure(.notAccepted(.notFound))
        } catch {
            // 调用可能已进入 SQL。不能依据此处捕获的错误
            // 虚构回滚或确定未被接受的结果。
            response = .failure(.outcomeUnknown)
        }
        return V2ActorAuthenticatedReply(call: verified.call, response: response)
    }

    public nonisolated func inFlightRequestCount() -> Int { requestAdmission.withLock { $0.active + $0.windowControls } }

    private nonisolated func beginRequest(control: Bool = false) throws {
        try requestAdmission.withLock { value in
            if control {
                guard value.accepting, value.windowControls < min(64, maximumInboundRequests) else { throw V2ActorAuthenticationError.overloaded }
                value.windowControls += 1
                return
            }
            guard value.accepting, value.active < maximumInboundRequests else {
                throw V2ActorAuthenticationError.overloaded
            }
            value.active += 1
        }
    }
    private nonisolated func endRequest(control: Bool = false) {
        requestAdmission.withLock { value in
            if control { value.windowControls -= 1; return }
            precondition(value.active > 0)
            value.active -= 1
        }
    }

    private typealias MessageBatchPartSender = @Sendable ([V2RoomMessageBatchReplyItem]) async throws -> Void
    private func dispatch(_ request: V2ActorRPCRequest, authorizedShards: Set<String>, deadline: ContinuousClock.Instant,
        sendPart: MessageBatchPartSender?, batchTrace: V2SendPathTrace?) async throws -> V2ActorRPCResponse {
        switch request {
        case .forwardPair(let pair):
            let token = try await addressing.token(for: pair.targetRoomID, authorizedShards: authorizedShards, deadline: deadline)
            _ = try await addressing.token(for: pair.source.roomID, authorizedShards: authorizedShards, deadline: deadline)
            guard let forwardPairs else { throw V2RoomCallFailure.notAccepted(.unavailable) }
            guard await host.isReady(token: token) else { throw V2RoomCallFailure.notAccepted(.staleActivation) }
            let result = try await forwardPairs.forwardPair(pair, token: token, deadline: deadline)
            guard result.sourceMessageID == pair.source.messageID, result.targetRoomID == pair.targetRoomID else {
                throw V2RoomCallFailure.outcomeUnknown
            }
            return .forwardPair(result)
        case .policyPressure(let endpoint):
            guard let policyMutations else { throw V2RoomCallFailure.notAccepted(.unavailable) }
            return .policyPressure(try await policyMutations.pressure(endpoint: endpoint))
        case .mutatePolicy(let mutation):
            guard let policyMutations else { throw V2RoomCallFailure.notAccepted(.unavailable) }
            let receipt: V2PolicyMutationReceiptWire
            do { receipt = try await policyMutations.mutatePolicy(mutation, deadline: deadline) }
            catch V2PolicyMutationServiceError.identityConflict { return .policyMutationIdentityConflict(mutation) }
            guard receipt.matches(mutation) else { throw V2RoomCallFailure.outcomeUnknown }
            return .policyMutationCommitted(receipt)
        case .policySnapshots(let request):
            guard let policyOwnership else { throw V2RoomCallFailure.notAccepted(.unavailable) }
            let batch = try await policyOwnership.policySnapshots(request, deadline: deadline)
            guard batch.session.source == identity, batch.session.recipient == request.subscriber.host,
                  batch.interestRevision == request.interestRevision,
                  batch.snapshots.count == request.scopes.count,
                  Set(batch.snapshots.map { $0.scope.key }) == Set(request.scopes.map(\.key)) else {
                throw V2RoomCallFailure.outcomeUnknown
            }
            return .policySnapshots(batch)
        case .releasePolicyInterests(let request):
            guard let policyOwnership else { throw V2RoomCallFailure.notAccepted(.unavailable) }
            try await policyOwnership.releasePolicyInterests(request, deadline: deadline)
            return .acknowledged
        case .updatePolicySnapshot(let request):
            guard let policyOwnership else { throw V2RoomCallFailure.notAccepted(.unavailable) }
            try await policyOwnership.updatePolicySnapshot(request, deadline: deadline)
            return .acknowledged
        case .roomCommand: throw V2RoomCallFailure.notAccepted(.invalidRequest) // dispatched before the control actor hop
        case .sendWindow, .messageBatch: throw V2ActorAuthenticationError.invalidRequest
        case .recoveryBatch(let queries):
            return .recoveryBatch(await addressing.recover(queries, authorizedShards: authorizedShards, deadline: deadline))

        }
    }

    private nonisolated func invokeMessageBatch(_ items: [V2RoomMessageBatchItem], authorizedShards: Set<String>,
        deadline: ContinuousClock.Instant, sendPart: MessageBatchPartSender?, replyExecutor: (any TaskExecutor)?,
        trace: V2SendPathTrace?, settled: (@Sendable (Int) -> Void)?) async -> [V2RoomMessageBatchReplyItem] {
        let replies = V2RoomBatchReplies(count: items.count, settled: settled, trace: trace)
        let results = await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { registrations in
                var sampleItem = trace != nil
                for (index, item) in items.enumerated() {
                    var selected: V2SendPathTrace?
                    if sampleItem, let id = try? item.operation.identity.operation.rawOperationID,
                       V2SendPathTrace.shouldCollect(operations: [id]) {
                        selected = V2SendPathTrace(operations: [id], segment: "room_rpc_item")
                        selected?.mark("item_task_queued")
                        sampleItem = false
                    }
                    registrations.addImmediateTask { [addressing, selected] in
                        selected?.mark("item_task_started")
                        do {
                            let handle = try await addressing.handle(for: item.request.roomID,
                                authorizedShards: authorizedShards, deadline: deadline)
                            selected?.mark("item_room_resolved")
                            let completion: @Sendable (Result<V2RoomResponse, V2RoomCallFailure>) -> Void = { result in
                                switch result {
                                case .success(let response): replies.publish(index, .result(response), trace: selected)
                                case .failure(let error): replies.publish(index, .failure(error), trace: selected)
                                }
                            }
                            let withdrawal: (@Sendable () -> Void)?
                            if let selected {
                                withdrawal = try await V2SendPathTrace.$current.withValue(selected) {
                                    try await handle.enqueueJoined(request: item.request, deadline: deadline, completion: completion)
                                }
                            } else {
                                withdrawal = try await handle.enqueueJoined(request: item.request, deadline: deadline, completion: completion)
                            }
                            if let withdrawal { replies.registerWithdrawal(withdrawal, for: index) }
                        } catch {
                            replies.publish(index, .failure(error as? V2RoomCallFailure ?? .outcomeUnknown), trace: selected)
                        }
                    }
                }
                // Room registration and the join stay off the socket loop. Only
                // ready receipt pages (up to 32 small send-operation outcomes)
                // encode with the established session MAC and enqueue there.
                let drain = await withTaskExecutorPreference(replyExecutor) {
                    var sender = sendPart
                    var unsent: [V2RoomMessageBatchReplyItem] = []
                    var collectedSample: (V2SendPathTrace, ContinuousClock.Instant)?
                    while true {
                        let page = await replies.next()
                        let part = page.items.map { item in
                            if let sample = item.trace {
                                sample.mark("item_collected")
                                collectedSample = (sample, .now)
                            }
                            return item.reply
                        }
                        if let emit = sender {
                            let began = trace.map { _ in ContinuousClock.now }
                            do { try await emit(part) }
                            catch {
                                unsent.append(contentsOf: part)
                                sender = nil
                            }
                            if let began { trace?.record("receiver_batch_part_write", from: began) }
                        } else { unsent.append(contentsOf: part) }
                        if page.finished { break }
                    }
                    trace?.mark("receiver_batch_collector_settled")
                    return (unsent, collectedSample)
                }
                // Formatting and emitting sampled logs can involve synchronous I/O.
                // Preserve the observed collection time and finish outside the writer.
                if let (sample, stamp) = drain.1 { sample.finish(at: stamp) }
                return drain.0
            }
        } onCancel: { replies.cancelQueued() }
        trace?.mark("receiver_batch_group_joined")
        return results
    }

    /// A physical room actor keeps its request across authentication and room
    /// execution. It never rejoins the node-wide control actor's mailbox.
    private nonisolated(nonsending) func invokeRoom(token: V2RoomActivationToken, request: V2RoomRequest,
        deadline: ContinuousClock.Instant, joinDispatchedWork: Bool) async throws -> V2ActorRPCResponse {
        V2SendPathTrace.current?.mark("receiver_invoke_enter")
        V2SendPathTrace.current?.mark("receiver_host_dispatch")
        let result = try await host.invoke(token: token, request: request, deadline: deadline, joinDispatchedWork: joinDispatchedWork)
        V2SendPathTrace.current?.mark("receiver_host_return")
        return .result(result)
    }

    private nonisolated func isBoundedBatch(_ request: V2ActorRPCRequest) -> Bool {
        switch request { case .recoveryBatch, .messageBatch: true; default: false }
    }

    private nonisolated func requestShard(_ request: V2ActorRPCRequest) -> String {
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
struct V2RoomRecoveryAdmission {
    private var active = 0
    private var peers: [V2ActorServiceID: Int] = [:]

    mutating func acquire(_ peer: V2ActorServiceID) -> Bool {
        guard active < 4, peers[peer, default: 0] < 2 else { return false }
        active += 1
        peers[peer, default: 0] += 1
        return true
    }

    mutating func release(_ peer: V2ActorServiceID) {
        precondition(peers[peer, default: 0] > 0)
        active -= 1
        peers[peer]! -= 1
        if peers[peer] == 0 { peers.removeValue(forKey: peer) }
    }
}
