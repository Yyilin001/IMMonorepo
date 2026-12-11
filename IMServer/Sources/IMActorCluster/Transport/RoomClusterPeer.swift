import Distributed
import IMActorSystem
import Crypto
import Foundation
import NIOCore
import IMActorContracts
import IMActorRuntime
import IMCore
import Synchronization

actor RoomClusterPeer {
    // Bound inline codec work by the already prepared model cost and received
    // reply bytes. This only selects execution; wire admission limits are unchanged.
    private static let maximumInlineMessageCodecBytes = 16_384
    package func forwardPair(_ pair: ActorForwardPairWire, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire {
        let response = try await exchange(.forwardPair(pair), on: host,
            principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .forwardPair(let result) = response,
              result.sourceMessageID == pair.source.messageID, result.targetRoomID == pair.targetRoomID else {
            throw RoomCallFailure.outcomeUnknown
        }
        return result
    }
    package func policyPressure(endpoint: String, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> PolicyDirectoryPressure {
        let response = try await exchange(.policyPressure(endpoint: endpoint), on: host,
            principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .policyPressure(let value) = response, value.owners >= 0, value.inFlight >= 0 else {
            throw ActorAuthenticationError.invalidRequest
        }
        return value
    }

    package func mutatePolicy(_ mutation: PolicyMutationWire, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> PolicyMutationReceiptWire {
        let response = try await exchange(.mutatePolicy(mutation), on: host,
            principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        if case .policyMutationIdentityConflict(let original) = response {
            guard original == mutation else { throw RoomCallFailure.outcomeUnknown }
            throw PolicyMutationServiceError.identityConflict
        }
        guard case .policyMutationCommitted(let receipt) = response, receipt.matches(mutation) else {
            throw RoomCallFailure.outcomeUnknown
        }
        return receipt
    }
    package func policySnapshots(_ request: PolicySnapshotRequestWire, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> PolicySnapshotBatchWire {
        SendPathTrace.current?.mark("policy_rpc_client_enter")
        defer { SendPathTrace.current?.mark("policy_rpc_client_return") }
        let response = try await exchange(.policySnapshots(request), on: host, principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .policySnapshots(let batch) = response, batch.session.source == host,
              batch.session.recipient == request.subscriber.host, batch.interestRevision == request.interestRevision,
              batch.snapshots.count == request.scopes.count,
              Set(batch.snapshots.map { $0.scope.key }) == Set(request.scopes.map(\.key)) else { throw RoomCallFailure.outcomeUnknown }
        return batch
    }
    package func releasePolicyInterests(_ request: PolicyInterestReleaseWire, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws {
        guard request.source == host else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        let response = try await exchange(.releasePolicyInterests(request), on: host, principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .acknowledged = response else { throw RoomCallFailure.outcomeUnknown }
    }
    package func updatePolicySnapshot(_ request: PolicySnapshotUpdateWire, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws {
        let response = try await exchange(.updatePolicySnapshot(request), on: host, principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .acknowledged = response else { throw RoomCallFailure.outcomeUnknown }
    }
    private let system: IMActorSystem
    private let signer: ActorSigningIdentity
    private let trust: ActorTrustStore
    private let limits: ActorAuthenticationLimits
    private let configuration: RoomRuntimeConfiguration
    public nonisolated let callerIncarnation: UUID
    private let localPort: RoomLocalPort?
    private var descriptors: [ActorHostIdentity: RoomClusterHostDescriptor] = [:]
    private var retiredDescriptors: [ActorHostIdentity: RoomClusterHostDescriptor] = [:]
    private var suspendedHosts: Set<ActorHostIdentity> = []
    private struct QueuedMessage: Sendable {
        let id: UUID
        let item: RoomMessageBatchItem
        let deadline: ContinuousClock.Instant
        let completion: RoomRPCCompletion<RoomResponse>
        let trace: SendPathTrace?
    }

    private final class MessageBatchReceipts: Sendable {
        private let messages: [QueuedMessage]
        private let settled = Mutex<UInt64>(0)

        init(_ messages: [QueuedMessage]) { self.messages = messages }

        func apply(_ outcomes: [RoomMessageBatchReplyItem], terminal: Bool) throws {
            try settled.withLock { indices in
                var next = indices
                for item in outcomes {
                    guard messages.indices.contains(item.index), item.index < UInt64.bitWidth else {
                        throw RoomCallFailure.outcomeUnknown
                    }
                    let bit = UInt64(1) << item.index
                    guard next & bit == 0 else { throw RoomCallFailure.outcomeUnknown }
                    next |= bit
                }
                guard !terminal || next.nonzeroBitCount == messages.count else { throw RoomCallFailure.outcomeUnknown }
                indices = next
            }
            for item in outcomes {
                let message = messages[item.index]
                if !terminal { message.trace?.mark("rpc_message_batch_partial_result") }
                switch item.outcome {
                case .result(.messaging(let result))
                    where RoomClusterPeer.validMessageBatchResult(result, for: message.item.operation):
                    message.completion.finishPhysical(with: .success(.messaging(result)))
                case .failure(let failure):
                    message.completion.finishPhysical(with: .failure(failure))
                default:
                    message.completion.finishPhysical(with: .failure(RoomCallFailure.outcomeUnknown))
                }
            }
        }
    }
    private struct PendingMessageBatch {
        let id: UUID
        let timer: Task<Void, Never>
        var ready = false
        var messages: [QueuedMessage] = []
        var roomIDs: Set<RoomID> = []
    }
    private var pendingMessageBatches: [ActorHostIdentity: [PendingMessageBatch]] = [:]
    // Bounded independently of in-flight wire credits. The usual batch wait and all
    // caller deadlines still apply. Multiple rooms can continue filling the next frame.
    private static let maximumPendingBatchesPerHost = 64
    private var dispatchedMessages: [UUID: RoomRPCCompletion<RoomResponse>] = [:]
    private var windowControls: [UUID: Task<Void, Error>] = [:]
    private struct WindowWaiter {
        let deadline: ContinuousClock.Instant
        let wake: CheckedContinuation<Void, Never>
    }
    private struct WindowWaitGroup {
        var waiters: [WindowWaiter] = []
        var alarm: Task<Void, Never>?
        var due: ContinuousClock.Instant?
    }
    private var windowWaiters: [UUID: WindowWaitGroup] = [:]
    private var idleWindowTimers: [UUID: Task<Void, Never>] = [:]

    private var messageBatchQueueFull: UInt64 = 0
    private var sendWindowWaitExpired: UInt64 = 0
    private var sendWindowWaits: UInt64 = 0
    private var activeExchangesByHost: [ActorHostIdentity: Int] = [:]
    private var sessions: [ActorHostIdentity: Session] = [:]
    private var sessionClosures: [UUID: Task<Void, Never>] = [:]
    private var handshakes: [ActorHostIdentity: Task<Session, any Error>] = [:]
    private var handshakeIDs: [ActorHostIdentity: UUID] = [:]
    private var handshakeWaiters: [ActorHostIdentity: [UUID: HandshakeWaiter]] = [:]
    private var handshakeWaiterCount = 0
    private var nextDescriptorGeneration: UInt64 = 0
    private var descriptorGenerations: [ActorHostIdentity: UInt64] = [:]
    private let stableHostID: ActorHostID
    private let budget: RoomClusterBudget
    private var dispatchedCalls: [UUID: DispatchedCall] = [:]
    private var localSendDispatches: UInt64 = 0
    private var remoteSendDispatches: UInt64 = 0
    private var remoteMessageBatches: UInt64 = 0
    private var remoteBatchedMessages: UInt64 = 0
    private var unsentMessageSubmits: UInt64 = 0
    private var unsentMessageRecoveries: UInt64 = 0
    private var roomInvocations: UInt64 = 0
    private var activeExchanges = 0
    private var activeRecoveryBatches = 0
    private var recoveryStageStates: [RoomTransportRecoveryStage: RecoveryStageState] = [:]
    private var batchCallerTimeouts: UInt64 = 0
    private var batchCallerCancellations: UInt64 = 0
    private var batchRejectedGlobal: UInt64 = 0
    private var batchRejectedPeer: UInt64 = 0
    private var recoveryBatchesByHost: [ActorHostID: Int] = [:]
    private var accepting = true

    init(system: IMActorSystem, signer: ActorSigningIdentity,
         trust: ActorTrustStore, limits: ActorAuthenticationLimits,
         configuration: RoomRuntimeConfiguration,
         callerIncarnation: UUID, localPort: RoomLocalPort?,
         stableHostID: ActorHostID, budget: RoomClusterBudget) {
        self.system = system
        self.signer = signer
        self.trust = trust
        self.limits = limits
        self.configuration = configuration
        self.callerIncarnation = callerIncarnation
        self.localPort = localPort
        self.stableHostID = stableHostID
        self.budget = budget
    }

    /// 重启会发布新的实例标识和 ActorID。已分发的调用及获准的预留
    /// 在结算前继续保留旧身份。
    public func register(_ descriptor: RoomClusterHostDescriptor) throws {
        try installDiscovered(descriptor)
        system.connect(host: descriptor.address, port: descriptor.port)
    }

    // Publish within this Peer turn so discovery and suspension cannot overwrite
    // each other's state across a control-Actor await. Directory locks never await.
    func installPublished(_ descriptor: RoomClusterHostDescriptor,
                          directory: RoomClusterDirectory) throws {
        try installDiscovered(descriptor)
        directory.publish(descriptor, peer: self, suspended: suspendedHosts.contains(descriptor.identity))
    }

    func suspendPublished(_ host: ActorHostIdentity, directory: RoomClusterDirectory) -> Bool {
        let drained = suspendUnreachableHost(host)
        directory.suspend(host)
        return drained
    }

    public func installDiscovered(_ descriptor: RoomClusterHostDescriptor) throws {
        guard accepting else { throw RoomCallFailure.notAccepted(.retired) }
        if let current = descriptors[descriptor.identity] {
            guard current.endpointID == descriptor.endpointID else {
                // 新的物理 ActorID 要求新的宿主实例标识。
                throw RoomCallFailure.notAccepted(.staleActivation)
            }
            descriptors[descriptor.identity] = descriptor
            if descriptor.isHealthy, suspendedHosts.contains(descriptor.identity), !hasRetiredWork(descriptor.identity) {
                sessions.removeValue(forKey: descriptor.identity)
                suspendedHosts.remove(descriptor.identity)
            }
            return
        }
        let previous = descriptors.keys.filter { $0.hostID == descriptor.identity.hostID }
        guard descriptors.count - previous.count < limits.maximumSessions else {
            throw RoomCallFailure.notAccepted(.overloaded)
        }
        for old in previous {
            let oldDescriptor = descriptors.removeValue(forKey: old)
            rejectPendingMessageBatch(on: old, reason: .staleActivation)
            suspendedHosts.remove(old)
            // 取消不一定会停止原生握手。在 finishHandshake 观察到实际结果前，
            // 将其 Task 保留在 `handshakes` 中。
            handshakes[old]?.cancel()
            failHandshakeWaiters(host: old, reason: .staleActivation)
            if let oldDescriptor, hasRetiredWork(old) {
                retiredDescriptors[old] = oldDescriptor
            }
            advanceDescriptorGeneration(old)
            pruneRetiredDescriptor(old)
        }
        advanceDescriptorGeneration(descriptor.identity)
        descriptors[descriptor.identity] = descriptor
    }

    /// Resolve only the configured stable host. Zero free room slots do not
    /// make a policy owner unavailable or authorize selecting another host.
    package func resolvePolicyHost(hostID: ActorHostID, endpoint: String) throws -> ActorHostIdentity {
        guard accepting else { throw RoomCallFailure.notAccepted(.retired) }
        let matches = descriptors.values.filter {
            $0.identity.hostID == hostID && $0.accessibleShardIDs.contains(endpoint)
                && $0.isHealthy && !suspendedHosts.contains($0.identity)
        }
        guard matches.count == 1, let descriptor = matches.first else { throw RoomCallFailure.notAccepted(.unavailable) }
        return descriptor.identity
    }

    public func stop() {
        accepting = false
        for timer in idleWindowTimers.values { timer.cancel() }
        idleWindowTimers.removeAll()
        for id in Array(windowWaiters.keys) { wakeWindowWaiters(id) }
        for host in Array(pendingMessageBatches.keys) { rejectPendingMessageBatch(on: host, reason: .retired) }
        for task in handshakes.values { task.cancel() }
        for host in Array(handshakeWaiters.keys) {
            failHandshakeWaiters(host: host, reason: .retired)
        }
        finishStopIfIdle()
    }

    /// 调用方超时后停止等待；已分发的 RPC 仍被追踪，直到原生或远程调用实际返回。
    /// 结果未完成时保留 Cluster 资源，供之后重试停止操作。
    public func quiesce(deadline: ContinuousClock.Instant) async -> Bool {
        stop()
        while !isQuiescent && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { break }
        }
        if isQuiescent {
            clearStoppedState()
            return true
        }
        return false
    }

    private func clearStoppedState() {
        sessions.removeAll()
        retiredDescriptors.removeAll()
        descriptors.removeAll()
        suspendedHosts.removeAll()

    }

    private var isQuiescent: Bool {
        sessionClosures.isEmpty && handshakes.isEmpty && dispatchedCalls.isEmpty && activeExchanges == 0 &&
            windowControls.isEmpty && dispatchedMessages.isEmpty
    }

    private func finishStopIfIdle() {
        guard !accepting && isQuiescent else { return }
        // All admitted calls have settled. Keep the transport alive until each
        // bounded close RPC settles, then release local descriptors and keys.
        let closing = sessions
        sessions.removeAll()
        for (host, session) in closing {
            guard let descriptor = descriptors[host] ?? retiredDescriptors[host] else { continue }
            scheduleClose(session, host: host, descriptor: descriptor)
        }
        if sessionClosures.isEmpty { clearStoppedState() }
    }

    private func scheduleClose(_ session: Session, host: ActorHostIdentity, descriptor: RoomClusterHostDescriptor) {
            let id = session.grant.sessionID
            sessionClosures[id] = Task { [self] in
                do {
                    let packet = try signer.sign(session.grant, maximumBytes: 16_384)
                    if let port = localPort, port.identity == host, port.endpointID == descriptor.endpointID {
                        try await port.inbound.closeSession(packet)
                    } else {
                        let endpoint = try RoomHostEndpoint.resolve(id: descriptor.endpointID, using: system)
                        try await IMRemoteCall.with(timeout: .seconds(2)) {
                            try await endpoint.closeSession(packet)
                        }
                    }
                } catch {
                    // A departed recipient cannot ACK; its bounded TTL remains
                    // the fallback. Never extend shutdown by retrying forever.
                }
                completeSessionClose(id)
            }
    }

    private func retireWindowSession(_ host: ActorHostIdentity, descriptor: RoomClusterHostDescriptor) {
        if let old = sessions.removeValue(forKey: host) {
            idleWindowTimers.removeValue(forKey: old.grant.sessionID)?.cancel()
            wakeWindowWaiters(old.grant.sessionID)
            scheduleClose(old, host: host, descriptor: descriptor)
        }
    }

    private func completeSessionClose(_ id: UUID) {
        sessionClosures.removeValue(forKey: id)
        finishStopIfIdle()
    }

    public func callMetricsSnapshot() -> RoomTransportCallMetricsSnapshot {
        var result = RoomTransportCallMetricsSnapshot(roomInvocations: roomInvocations,
              recoveryStages: recoveryStageSnapshots(), batchCallerTimeouts: batchCallerTimeouts,
              batchCallerCancellations: batchCallerCancellations, batchRejectedGlobal: batchRejectedGlobal,
              batchRejectedPeer: batchRejectedPeer)
        result.localSendDispatches = localSendDispatches
        result.remoteSendDispatches = remoteSendDispatches
        result.remoteMessageBatches = remoteMessageBatches
        result.remoteBatchedMessages = remoteBatchedMessages
        result.unsentMessageSubmits = unsentMessageSubmits
        result.unsentMessageRecoveries = unsentMessageRecoveries
        result.rpcAdmissionRejections = [
            "gateway_message_batch_queue_full": messageBatchQueueFull,
            "gateway_core_window_wait_expired": sendWindowWaitExpired,
        ]
        result.messageCreditWaits = ["gateway_core_window_wait": sendWindowWaits]
        return result
    }

    public func sessionCount() -> Int { sessions.count }
    public func handshakeWaiterSnapshot() -> Int { handshakeWaiterCount }
    public func retiredDescriptorCount() -> Int { retiredDescriptors.count }
    public func dispatchedCallCount() -> Int { dispatchedCalls.count }
    func call(_ request: RoomRequest, on host: ActorHostIdentity, principal: RoomClientPrincipal,
              deadline: ContinuousClock.Instant) async throws -> RoomResponse {
        if let operation = batchedMessage(request, host: host, principal: principal) {
            return try await enqueueMessage(operation, host: host, deadline: deadline)
        }
        switch try await exchange(.roomCommand(request), on: host, principal: principal.actorPrincipal,
                                  deadline: deadline) {
        case .result(let value): return value
        case .failure(let failure): throw failure
        default: throw RoomCallFailure.outcomeUnknown
        }
    }

    private func batchedMessage(_ request: RoomRequest, host: ActorHostIdentity,
        principal: RoomClientPrincipal) -> MessageSendOperationCommand? {
        guard localPort?.identity != host,
              limits.maximumRequestBytes >= RoomMessageBatchItem.maximumRequestBytes,
              limits.maximumReplyBytes >= RoomMessageBatchItem.maximumReplyBytes,
              case .messaging(.sendOperation(let operation)) = request,
              case .user(let sender) = principal.actorPrincipal, sender == operation.command.senderUserID,
              RoomMessageBatchItem.allows(operation) else { return nil }
        return operation
    }

    private func enqueueMessage(_ operation: MessageSendOperationCommand, host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> RoomResponse {
        let id = FastClusterUUID.shared.next()
        let completion = RoomRPCCompletion<RoomResponse>()
        let trace = SendPathTrace.current
        trace?.mark("rpc_message_batch_queued")
        defer { trace?.mark("rpc_message_batch_return") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, deadline > .now else {
                    continuation.resume(throwing: RoomCallFailure.notAccepted(
                        Task.isCancelled ? .cancelled : .deadlineExceeded))
                    return
                }
                guard accepting, !suspendedHosts.contains(host), descriptors[host] != nil else {
                    continuation.resume(throwing: RoomCallFailure.notAccepted(.unavailable))
                    return
                }
                let roomID = operation.command.roomID
                if let tail = pendingMessageBatches[host]?.last, !tail.ready,
                   tail.messages.count == RoomMessageBatchItem.maximumCount ||
                     tail.roomIDs.contains(roomID) {
                    flushMessageBatch(host: host, id: tail.id)
                }
                if pendingMessageBatches[host]?.last?.ready != false {
                    guard (pendingMessageBatches[host]?.count ?? 0) < Self.maximumPendingBatchesPerHost else {
                        messageBatchQueueFull &+= 1
                        continuation.resume(throwing: RoomCallFailure.notAccepted(.overloaded))
                        return
                    }
                    let batchID = FastClusterUUID.shared.next()
                    let collectUntil = min(deadline, .now + .milliseconds(2))
                    let timer = Task { [weak self] in
                        do { try await Task.sleep(until: collectUntil) } catch { return }
                        await self?.flushMessageBatch(host: host, id: batchID)
                    }
                    pendingMessageBatches[host, default: []].append(.init(id: batchID, timer: timer))
                }
                completion.install(continuation)
                let tailIndex = pendingMessageBatches[host]!.count - 1
                pendingMessageBatches[host]![tailIndex].roomIDs.insert(roomID)
                pendingMessageBatches[host]![tailIndex].messages.append(.init(id: id,
                    item: .init(operation: operation), deadline: deadline, completion: completion,
                    trace: trace))
                if let tail = pendingMessageBatches[host]?.last, tail.messages.count == RoomMessageBatchItem.maximumCount {
                    flushMessageBatch(host: host, id: tail.id)
                }
            }
        } onCancel: {
            Task { await self.cancelQueuedMessage(host: host, id: id) }
        }
    }

    private func cancelQueuedMessage(host: ActorHostIdentity, id: UUID) {
        if let batches = pendingMessageBatches[host] {
            for (i, batch) in batches.enumerated() {
                guard let j = batch.messages.firstIndex(where: { $0.id == id }) else { continue }
                let message = pendingMessageBatches[host]![i].messages.remove(at: j)
                pendingMessageBatches[host]![i].roomIDs.remove(message.item.operation.command.roomID)
                message.completion.finishPhysical(with: .failure(RoomCallFailure.notAccepted(.cancelled)))
                if pendingMessageBatches[host]![i].messages.isEmpty {
                    pendingMessageBatches[host]!.remove(at: i).timer.cancel()
                    if pendingMessageBatches[host]!.isEmpty { pendingMessageBatches.removeValue(forKey: host) }
                    drainReadyBatches(on: host)
                }
                return
            }
        }
        dispatchedMessages[id]?.cancelCaller(with: RoomCallFailure.outcomeUnknown)
    }

    private func flushMessageBatch(host: ActorHostIdentity, id: UUID) {
        guard let i = pendingMessageBatches[host]?.firstIndex(where: { $0.id == id }) else { return }
        pendingMessageBatches[host]![i].ready = true
        drainReadyBatches(on: host)
    }

    private func drainReadyBatches(on host: ActorHostIdentity) {
        guard accepting, descriptors[host] != nil, !suspendedHosts.contains(host) else {
            rejectPendingMessageBatch(on: host, reason: .unavailable)
            return
        }
        while let head = pendingMessageBatches[host]?.first, head.ready {
            let now = ContinuousClock.now
            pendingMessageBatches[host]!.removeFirst().timer.cancel()
            if pendingMessageBatches[host]!.isEmpty { pendingMessageBatches.removeValue(forKey: host) }
            let live = head.messages.filter { message in
                if message.deadline > now { return true }
                message.completion.finishPhysical(with: .failure(RoomCallFailure.notAccepted(.deadlineExceeded)))
                return false
            }
            guard !live.isEmpty else { continue }
            for message in live { dispatchedMessages[message.id] = message.completion }
            Task { await SendPathTrace.$current.withValue(nil) { await self.sendMessageBatch(live, id: head.id, on: host) } }
        }
    }

    private func rejectPendingMessageBatch(on host: ActorHostIdentity, reason: RoomFailureReason) {
        for batch in pendingMessageBatches.removeValue(forKey: host) ?? [] {
            batch.timer.cancel()
            for message in batch.messages {
                message.completion.finishPhysical(with: .failure(RoomCallFailure.notAccepted(reason)))
            }
        }
    }

    private func sendMessageBatch(_ messages: [QueuedMessage], id: UUID, on host: ActorHostIdentity) async {
        defer {
            for message in messages { dispatchedMessages.removeValue(forKey: message.id) }
            finishStopIfIdle()
        }
        guard let deadline = messages.map(\.deadline).min() else { return }
        do {
            let items = messages.map(\.item)
            if messages.count == 1, let message = messages.first {
                let item = message.item
                let reply = try await SendPathTrace.$current.withValue(message.trace) {
                    try await exchange(.roomCommand(item.request), on: host,
                        principal: .user(item.operation.command.senderUserID), deadline: deadline)
                }
                switch reply {
                case .result(let result): message.completion.finishPhysical(with: .success(result))
                case .failure(let failure): message.completion.finishPhysical(with: .failure(failure))
                default: throw RoomCallFailure.outcomeUnknown
                }
                return
            }
            let trace: SendPathTrace?
            if SendPathTrace.enabled {
                let operations = items.compactMap { try? $0.operation.identity.operation.rawOperationID }
                trace = SendPathTrace.shouldCollect(operations: operations)
                    ? SendPathTrace(operations: operations, segment: "gateway_rpc_batch") : nil
            } else {
                trace = nil
            }
            let receipts = MessageBatchReceipts(messages)
            let response: ActorRPCResponse
            if let trace {
                defer { trace.finish() }
                response = try await SendPathTrace.$current.withValue(trace) {
                    try await exchange(.messageBatch(items), on: host, principal: .service,
                        deadline: deadline, batchReceipts: receipts)
                }
            } else {
                response = try await exchange(.messageBatch(items), on: host, principal: .service,
                    deadline: deadline, batchReceipts: receipts)
            }
            if case .failure(let failure) = response { throw failure }
            guard case .messageBatch(let outcomes) = response else { throw RoomCallFailure.outcomeUnknown }
            try receipts.apply(outcomes, terminal: true)
        } catch {
            for message in messages { message.completion.finishPhysical(with: .failure(error)) }
        }
    }

    private static func validMessageBatchResult(_ result: RoomMessagingResult,
        for operation: MessageSendOperationCommand) -> Bool {
        switch result {
        case .sendOperation(.receipt(let receipt)):
            return (try? receipt.validates(identity: operation.identity, fingerprint: operation.fingerprint)) == true
        case .sendOperation(.deferred(let hint)):
            return (try? hint.validates(identity: operation.identity, fingerprint: operation.fingerprint)) == true
        case .sendOperation, .failure: return true
        default: return false
        }
    }



    func recover(_ queries: [ActorRoomRecoveryItemQuery], on host: ActorHostIdentity,
                 deadline: ContinuousClock.Instant) async throws -> [RoomRecoveryQueryOutcome] {
        guard !queries.isEmpty, queries.count <= 100 else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        let response = try await exchange(.recoveryBatch(queries), on: host, principal: .service,
                                          deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .recoveryBatch(let results) = response, results.map(\.query) == queries else {
            throw RoomCallFailure.outcomeUnknown
        }
        return try results.map { value in
            switch value.outcome {
            case .failure(let failure): return .init(query: value.query, result: .failure(failure))
            case .result(let result):
                switch result {
                case .recovery(.state(.state(let state))) where state.roomID != value.query.roomID: throw RoomCallFailure.outcomeUnknown
                case .recovery(.state), .recovery(.failure): return .init(query: value.query, result: .success(result))
                default: throw RoomCallFailure.outcomeUnknown
                }
            }
        }
    }

    private func exchange(_ request: ActorRPCRequest, on host: ActorHostIdentity,
                          principal: ActorCallPrincipal, deadline: ContinuousClock.Instant,
                          batchReceipts: MessageBatchReceipts? = nil) async throws -> ActorRPCResponse {
        let sendTrace: SendPathTrace?
        switch request {
        case .roomCommand(.messaging(.sendOperation)), .messageBatch: sendTrace = SendPathTrace.current
        default: sendTrace = nil
        }
        let inlineMessageCodec: Bool
        switch request {
        case .roomCommand(.messaging(.sendOperation(let command))):
            inlineMessageCodec = command.estimatedRetainedBytes <= Self.maximumInlineMessageCodecBytes
        case .messageBatch(let items):
            inlineMessageCodec = items.count <= 16 && request.actorRetainedBytes <= Self.maximumInlineMessageCodecBytes
        default:
            inlineMessageCodec = false
        }
        sendTrace?.mark("rpc_exchange_enter")
        defer { sendTrace?.mark("rpc_exchange_return") }
        let recoveryBatch: Bool
        switch request { case .recoveryBatch: recoveryBatch = true; default: recoveryBatch = false }
        let boundedBatch = recoveryBatch || request.isMessageBatch
        let requestBytes = boundedBatch ? min(RoomMessageBatchItem.maximumRequestBytes, limits.maximumRequestBytes) : limits.maximumRequestBytes
        let replyBytes = boundedBatch ? min(RoomMessageBatchItem.maximumReplyBytes, limits.maximumReplyBytes) : limits.maximumReplyBytes
        guard accepting, !suspendedHosts.contains(host),
              let descriptor = descriptors[host] else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        let exchangePermit = try budget.acquire(.exchange)
        defer { exchangePermit.release() }
        activeExchanges += 1
        activeExchangesByHost[host, default: 0] += 1
        defer {
            activeExchanges -= 1
            if activeExchangesByHost[host] == 1 {
                activeExchangesByHost.removeValue(forKey: host)
            } else {
                activeExchangesByHost[host, default: 1] -= 1
            }
            pruneRetiredDescriptor(host)
            finishStopIfIdle()
        }
        let generation = descriptorGenerations[host, default: 0]
        let sessionStartedAt = ContinuousClock.now
        let session: Session
        do {
            if recoveryBatch {
                session = try await recoveryBatchSession(for: descriptor, deadline: deadline, request: request)
            } else { session = try await self.session(for: descriptor, deadline: deadline) }
        } catch {
            let local = localPort.map { descriptor.identity == $0.identity && descriptor.endpointID == $0.endpointID } == true
            logSendFailure(error, request: request, stage: "session", local: local, deadline: deadline)
            throw error
        }
        sendTrace?.record("rpc_session", from: sessionStartedAt)
        guard accepting, !suspendedHosts.contains(host), descriptorGenerations[host] == generation else {
            throw RoomCallFailure.notAccepted(.staleActivation)
        }
        let claim: RoomSendClaim?
        if let measured = request.measuredSendBytes {
            let cost = try measured.reduce(RoomSendCost.zero) { try $0.adding(.init(requests: 1, bytes: $1)) }
            let windowStart = sendTrace.map { _ in ContinuousClock.now }
            defer { if let windowStart { sendTrace?.record("rpc_core_window_admission", from: windowStart) } }
            claim = try await claimWindow(cost, descriptor: descriptor, id: session.grant.sessionID, deadline: deadline)
        } else { claim = nil }
        var authenticatedResult = false
        defer {
            if claim != nil, !authenticatedResult, sessions[host]?.grant.sessionID == session.grant.sessionID {
                retireWindowSession(host, descriptor: descriptor)
            }
        }
        guard var live = sessions[host], live.grant.sessionID == session.grant.sessionID,
              live.nextSequence < UInt64.max else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        live.nextSequence += 1
        sessions[host] = live
        let budget = try remainingBudget(deadline)
        let call = ActorAuthenticatedCall(
            serviceID: signer.serviceID, callerIncarnation: callerIncarnation,
            recipient: host, sessionID: live.grant.sessionID, sequence: live.nextSequence,
            attemptID: FastClusterUUID.shared.next(), traceID: FastClusterUUID.shared.next(), remainingBudget: budget,
            principal: principal, sendClaim: claim, request: request
        )
        if case .policySnapshots = request {
            SendPathTrace.current?.mark("policy_rpc_link_" + call.traceID.uuidString)
        }
        let isLocal = (localPort.map { descriptor.identity == $0.identity &&
                                      descriptor.endpointID == $0.endpointID } == true &&
                      live.localCapability != nil)
        // A warm remote send already owns a bounded physical worker. Encode the
        // request and verify its reply there with the captured session, so
        // separate rooms do not serialize their codecs on this Peer.
        let remotePacket: ActorSignedPacket?
        if isLocal {
            remotePacket = nil
        } else {
            do {
                sendTrace?.mark("rpc_signing_dispatch")
                if inlineMessageCodec {
                    sendTrace?.mark("rpc_request_codec_inline")
                    remotePacket = try signRequest(call, mac: live.mac, maximumBytes: requestBytes)
                } else {
                    sendTrace?.mark("rpc_request_codec_offloaded")
                    remotePacket = try await signRequestOffloaded(call, mac: live.mac, maximumBytes: requestBytes)
                }
                sendTrace?.mark("rpc_signing_resumed")
            }
            catch { throw RoomCallFailure.notAccepted(.invalidRequest) }
        }
        guard accepting, descriptorGenerations[host] == generation,
              !suspendedHosts.contains(host) else {
            throw RoomCallFailure.notAccepted(.staleActivation)
        }
        let messageOperation: Bool = switch request {
        case .roomCommand(.messaging(.sendOperation)), .roomCommand(.messaging(.recoverSendOperation)), .messageBatch: true
        default: false
        }
        let messageSubmit = request.isMessageSubmit
        let transportReply: TransportReply
        sendTrace?.mark("rpc_transport_dispatch")
        sendTrace?.mark(isLocal ? "rpc_transport_local" : "rpc_transport_remote")
        do {
            let timeout = boundedTimeout(deadline)
            if let port = localPort, let capability = live.localCapability, isLocal {
                let payload: ActorLocalPayload<ActorAuthenticatedCall>
                do { payload = try .init(call) }
                catch { throw RoomCallFailure.notAccepted(.invalidRequest) }
                guard payload.byteCount > 0, payload.byteCount <= requestBytes else {
                    throw RoomCallFailure.notAccepted(.invalidRequest)
                }
                transportReply = try await boundedDispatch(deadline: deadline, request: request,
                                                           host: host, local: isLocal) {
                    .local(try await port.inbound.exchangeLocal(payload, capability: capability,
                        generation: port.generation))
                }
            } else {
                guard let packet = remotePacket else { throw RoomCallFailure.notAccepted(.invalidRequest) }
                let endpoint = try RoomHostEndpoint.resolve(id: descriptor.endpointID, using: system)
                transportReply = try await boundedDispatch(deadline: deadline, request: request,
                    host: host, local: isLocal) { [self, mac = live.mac] in
                    let reply = try await IMRPCAdmission.$usesMessageWindow.withValue(messageOperation) {
                        try await IMRemoteCall.with(timeout: timeout) {
                            switch request {
                            case .roomCommand(.messaging(.sendOperation)): return try await endpoint.submitMessage(packet)
                            case .recoveryBatch: return try await endpoint.transfer(packet)
                            case .messageBatch:
                                guard let batchReceipts else {
                                    throw RoomCallFailure.notAccepted(.invalidRequest)
                                }
                                let wireTrace: IMRPCAdmission.WireTrace?
                                if let sendTrace {
                                    wireTrace = { stage in sendTrace.mark(stage.rawValue) }
                                } else {
                                    wireTrace = nil
                                }
                                return try await IMRPCAdmission.$wireTrace.withValue(wireTrace) {
                                    try await IMReplyParts.withReceiver({ bytes in
                                        do {
                                            var bytes = bytes
                                            let part = try ActorSignedPacket.decodeWire(from: &bytes)
                                            try bytes.imRequireEnd()
                                            let response = try self.verifyReply(.signed(part), for: call, mac: mac, maximumBytes: replyBytes)
                                            guard case .messageBatch(let outcomes) = response, !outcomes.isEmpty else {
                                                throw ActorAuthenticationError.invalidRequest
                                            }
                                            try batchReceipts.apply(outcomes, terminal: false)
                                        } catch {
                                            throw ReplyVerificationFailure(underlying: error)
                                        }
                                    }) { try await endpoint.submitMessageBatch(packet) }
                                }
                            default: return try await endpoint.exchange(packet)
                            }
                        }
                    }
                    sendTrace?.mark("rpc_remote_return")
                    if case .policySnapshots = request { SendPathTrace.current?.mark("policy_rpc_remote_return") }
                    return .signed(reply)
                }
            }
        } catch let failure as ReplyVerificationFailure {
            logSendFailure(failure.underlying, request: request, stage: "reply_verification", local: isLocal,
                           deadline: deadline)
            throw transportFailure(for: request)
        } catch let refusal as IMRPCAdmission.Refusal {
            if refusal.reason != .receiverAdmission {
                if messageSubmit { unsentMessageSubmits &+= 1 }
                if case .messageBatch(let items) = request { unsentMessageSubmits &+= UInt64(items.count) }
                if case .roomCommand(.messaging(.recoverSendOperation)) = request { unsentMessageRecoveries &+= 1 }
            }
            throw RoomCallFailure.notAccepted(refusal.reason == .peerFrame ? .invalidRequest : .overloaded)
        } catch let failure as RoomCallFailure {
            if failure == .outcomeUnknown {
                logSendFailure(failure, request: request, stage: "dispatch", local: isLocal,
                               deadline: deadline)
            }
            throw failure
        }
        catch {
            logSendFailure(error, request: request, stage: "dispatch", local: isLocal,
                           deadline: deadline)
            let underlying = error
            if underlying as? ActorAuthenticationError == .sessionExpired,
               sessions[host]?.grant.sessionID == call.sessionID {
                // Receiver expiry invalidates this grant even when our local
                // deadline has not elapsed. A late error for an older grant
                // must never remove the replacement installed by another call.
                sessions.removeValue(forKey: host)
            }
            throw transportFailure(for: request)
        }
        sendTrace?.mark("rpc_transport_return")
        do {
            sendTrace?.mark("rpc_reply_verification_dispatch")
            let response: ActorRPCResponse
            if case .verified(let result) = transportReply {
                response = result
            } else if isLocal || (inlineMessageCodec && transportReply.codecBytes <= Self.maximumInlineMessageCodecBytes) {
                sendTrace?.mark("rpc_reply_codec_inline")
                response = try verifyReply(transportReply, for: call, mac: live.mac, maximumBytes: replyBytes)
            } else {
                sendTrace?.mark("rpc_reply_codec_offloaded")
                response = try await verifyReplyOffloaded(transportReply, for: call, mac: live.mac, maximumBytes: replyBytes)
            }
            sendTrace?.mark("rpc_reply_verification_resumed")
            // 节点替换不会使已分发调用的正确签名响应失效。
            // 旧令牌不能授权新激活，但调用方必须收到实际结果。
            if case .failure(let failure) = response {
                if failure == .outcomeUnknown {
                    logSendFailure(failure, request: request, stage: "authenticated_response", local: isLocal,
                                   deadline: deadline)
                }
            }
            authenticatedResult = true
            return response
        }
        catch let failure as RoomCallFailure { throw failure }
        catch {
            logSendFailure(error, request: request, stage: "reply_verification", local: isLocal,
                           deadline: deadline)
            throw transportFailure(for: request)
        }
    }

    /// At most one bounded control RPC per authenticated session. Every caller
    /// waiting here already owns one of the finite physical exchange slots.
    private func claimWindow(_ cost: RoomSendCost, descriptor: RoomClusterHostDescriptor, id: UUID,
                             deadline: ContinuousClock.Instant) async throws -> RoomSendClaim {
        let host = descriptor.identity
        // Amortize the control round-trip over the workers actually assigned
        // to RPC. The authenticated Core remains the only issuer of capacity.
        let items = UInt64(max(1, min(configuration.maximumActivationWaitersPerHost, system.settings.threadPoolSize * 512)))
        let demand = RoomSendCost(requests: max(items, cost.requests), bytes: max(items * 2048, cost.bytes))
        var waited = false
        let waitUntil = min(deadline, .now + .milliseconds(100))
        while accepting, !Task.isCancelled, ContinuousClock.now < waitUntil {
            guard var live = sessions[host], live.grant.sessionID == id else { throw RoomCallFailure.notAccepted(.unavailable) }
            if try live.sendWindow.available.covers(cost) {
                let batch = try live.sendWindow.spend(cost)
                live.lastSend = .now
                let left = try live.sendWindow.available
                sessions[host] = live
                if (left.requests <= demand.requests / 2 || left.bytes <= demand.bytes / 2), live.nextControl <= .now {
                    _ = control(descriptor, id: id, demand: demand, idle: false, deadline: deadline)
                }
                scheduleIdleWindowReturn(descriptor, id: id)
                return .init(batch: batch, cost: cost)
            }
            if !waited {
                sendWindowWaits &+= 1
                waited = true
                live.lastSend = .now
                sessions[host] = live
                scheduleIdleWindowReturn(descriptor, id: id)
            }
            _ = control(descriptor, id: id, demand: demand, idle: false, deadline: deadline)
            // The shared update can outlive this batch. A lost control reply
            // must not hold every data caller until the business RPC timeout.
            await withCheckedContinuation(isolation: self) { continuation in
                windowWaiters[id, default: .init()].waiters.append(.init(deadline: waitUntil, wake: continuation))
                armWindowAlarm(id, until: waitUntil)
            }
        }
        sendWindowWaitExpired &+= 1
        throw RoomCallFailure.notAccepted(Task.isCancelled ? .cancelled : accepting ? .overloaded : .retired)
    }

    /// One alarm per session, armed only while data callers have no grant.
    /// Registration, cumulative grants, retirement and wakeup share the Peer.
    private func armWindowAlarm(_ id: UUID, until deadline: ContinuousClock.Instant) {
        if let due = windowWaiters[id]?.due, due <= deadline { return }
        windowWaiters[id]?.alarm?.cancel()
        windowWaiters[id]?.due = deadline
        windowWaiters[id]?.alarm = Task {
            do { try await Task.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, windowWaiters[id]?.due == deadline else { return }
            wakeWindowWaiters(id, expiredAt: .now)
        }
    }

    private func wakeWindowWaiters(_ id: UUID, expiredAt cutoff: ContinuousClock.Instant? = nil) {
        guard let group = windowWaiters.removeValue(forKey: id) else { return }
        group.alarm?.cancel()
        var next: ContinuousClock.Instant?
        for waiter in group.waiters {
            if let cutoff, cutoff < waiter.deadline {
                windowWaiters[id, default: .init()].waiters.append(waiter)
                next = min(next ?? waiter.deadline, waiter.deadline)
            } else {
                waiter.wake.resume()
            }
        }
        if let next { armWindowAlarm(id, until: next) }
    }

    private func control(_ descriptor: RoomClusterHostDescriptor, id: UUID, demand: RoomSendCost,
                         idle: Bool, deadline: ContinuousClock.Instant) -> Task<Void, Error> {
        if let pending = windowControls[id] { return pending }
        let task = Task<Void, Error> {
            defer {
                self.windowControls.removeValue(forKey: id)
                self.wakeWindowWaiters(id)
                self.finishStopIfIdle()
            }
            guard let current = self.sessions[descriptor.identity], current.grant.sessionID == id else {
                throw RoomCallFailure.notAccepted(.unavailable)
            }
            if current.nextControl > .now {
                try await Task.sleep(until: min(deadline, current.nextControl))
            }
            guard .now < deadline, self.accepting else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            try await self.refreshWindow(descriptor, id: id, demand: demand, idle: idle, deadline: deadline)
        }
        windowControls[id] = task
        return task
    }

    private func refreshWindow(_ descriptor: RoomClusterHostDescriptor, id: UUID, demand: RoomSendCost,
                               idle: Bool, deadline: ContinuousClock.Instant) async throws {
        let host = descriptor.identity
        guard var live = sessions[host], live.grant.sessionID == id, live.nextSequence < UInt64.max else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        if idle {
            guard let last = live.lastSend, last + .milliseconds(100) <= .now else { return }
            _ = try live.sendWindow.returnIdle(live.sendWindow.available)
        }
        live.nextSequence += 1
        sessions[host] = live
        let call = ActorAuthenticatedCall(serviceID: signer.serviceID, callerIncarnation: callerIncarnation,
            recipient: host, sessionID: id, sequence: live.nextSequence, attemptID: FastClusterUUID.shared.next(), traceID: FastClusterUUID.shared.next(),
            remainingBudget: try remainingBudget(deadline), principal: .service,
            request: .sendWindow(demand: try live.sendWindow.spent.adding(live.sendWindow.returned).adding(demand),
                                 returned: live.sendWindow.returned))
        let reply: TransportReply
        do {
            if let port = localPort, port.identity == host, port.endpointID == descriptor.endpointID, let cap = live.localCapability {
                reply = .local(try await port.inbound.exchangeLocal(ActorLocalPayload(call), capability: cap, generation: port.generation))
            } else {
                let endpoint = try RoomHostEndpoint.resolve(id: descriptor.endpointID, using: system)
                let packet = try signRequest(call, mac: live.mac, maximumBytes: min(4096, limits.maximumRequestBytes))
                reply = .signed(try await IMRemoteCall.with(timeout: boundedTimeout(deadline)) {
                    try await endpoint.updateSendWindow(packet)
                })
            }
            guard case .sendWindow(let cumulative) = try verifyReply(reply, for: call, mac: live.mac,
                maximumBytes: min(4096, limits.maximumReplyBytes)), var current = sessions[host],
                  current.grant.sessionID == id else { throw RoomCallFailure.notAccepted(.unavailable) }
            try current.sendWindow.observeGrant(sessionID: id, cumulative: cumulative)
            current.nextControl = .now + .microseconds(cumulative == live.sendWindow.granted ? 2_000 : 250)
            sessions[host] = current
        } catch {
            // A lost control reply cannot double-grant. Retry with the last
            // observed cumulative total and the same cumulative idle return.
            if sessions[host]?.grant.sessionID == id {
                if let failure = error as? ActorAuthenticationError, failure != .overloaded {
                    retireWindowSession(host, descriptor: descriptor)
                } else {
                    sessions[host]?.nextControl = .now + .milliseconds(2)
                }
            }
            throw RoomCallFailure.notAccepted(.unavailable)
        }
    }

    private func scheduleIdleWindowReturn(_ descriptor: RoomClusterHostDescriptor, id: UUID) {
        guard idleWindowTimers[id] == nil else { return }
        idleWindowTimers[id] = Task {
            defer { idleWindowTimers.removeValue(forKey: id) }
            while !Task.isCancelled, accepting, let live = sessions[descriptor.identity],
                  live.grant.sessionID == id, let last = live.lastSend {
                do { try await Task.sleep(until: last + .milliseconds(100)) } catch { return }
                guard !Task.isCancelled, accepting, let current = sessions[descriptor.identity],
                      current.grant.sessionID == id else { return }
                if current.lastSend != last { continue }
                if let pending = windowControls[id] { _ = await pending.result; continue }
                _ = await control(descriptor, id: id, demand: .zero, idle: true,
                                  deadline: .now + configuration.callTimeout.duration).result
                // Sends may resume while returning idle credit.
                if sessions[descriptor.identity]?.lastSend == last { return }
            }
        }
    }

    // Keep the original conservative wire outcome. This observation distinguishes
    // failures hidden by that mapping without logging payloads or remote error text.
    private func logSendFailure(_ error: any Error, request: ActorRPCRequest,
                                stage: String, local: Bool, deadline: ContinuousClock.Instant) {
        guard case .roomCommand(.messaging(.sendOperation)) = request else { return }
        system.log.warning("Room message send failed before outcome mapping", metadata: [
            "send_failure_stage": .string(stage),
            "send_failure_reason": .string(Self.sendFailureReason(error)),
            "send_failure_transport": .string(local ? "local" : "remote"),
            "send_failure_deadline_elapsed": .string(String(ContinuousClock.now >= deadline)),
            "send_failure_cancelled": .string(String(Task.isCancelled)),
        ])
    }

    nonisolated static func sendFailureReason(_ error: any Error) -> String {
        let underlying = error
        if let authentication = underlying as? ActorAuthenticationError {
            return "authentication_" + String(describing: authentication)
        }
        if let actorError = underlying as? IMActorError {
            switch actorError {
            case .malformed: return "malformed"
            case .incompatibleProtocol: return "incompatible_protocol"
            case .unknownMethod: return "unknown_method"
            case .unknownActor: return "unknown_actor"
            case .staleIncarnation: return "stale_incarnation"
            case .overloaded: return "overloaded"
            case .deadlineExceeded: return "deadline_exceeded"
            case .cancelled: return "actor_cancelled"
            case .connectionLost: return "connection_lost"
            case .shuttingDown: return "shutting_down"
            case .remoteFailure: return "remote_failure"
            case .forbidden: return "forbidden"
            case .invalidConfiguration: return "invalid_configuration"
            case .registrationComplete: return "registration_complete"
            }
        }
        if underlying is CancellationError { return "cancelled" }
        if let failure = underlying as? RoomCallFailure {
            switch failure {
            case .outcomeUnknown: return "outcome_unknown"
            case .notAccepted: return "not_accepted"
            case .rolledBack: return "rolled_back"
            }
        }
        return "other"
    }

    @concurrent private nonisolated func signRequestOffloaded(_ call: ActorAuthenticatedCall, mac: ActorSessionMAC?,
        maximumBytes: Int) async throws -> ActorSignedPacket {
        try signRequest(call, mac: mac, maximumBytes: maximumBytes)
    }
    private nonisolated func signRequest(_ call: ActorAuthenticatedCall, mac: ActorSessionMAC?,
        maximumBytes: Int) throws -> ActorSignedPacket {
        let trace = SendPathTrace.current
        trace?.mark("rpc_signing_enter")
        defer { trace?.mark("rpc_signing_return") }
        if let mac { return try mac.seal(call, reply: false, maximumBytes: maximumBytes) }
        return try signer.sign(call, maximumBytes: maximumBytes)
    }

    @concurrent private nonisolated func verifyReplyOffloaded(_ reply: TransportReply,
        for call: ActorAuthenticatedCall, mac: ActorSessionMAC?, maximumBytes: Int) async throws -> ActorRPCResponse {
        try verifyReply(reply, for: call, mac: mac, maximumBytes: maximumBytes)
    }
    private nonisolated func verifyReply(_ reply: TransportReply,
        for call: ActorAuthenticatedCall, mac: ActorSessionMAC?, maximumBytes: Int) throws -> ActorRPCResponse {
        let trace = SendPathTrace.current
        trace?.mark("rpc_reply_verification_enter")
        defer { trace?.mark("rpc_reply_verification_return") }
        switch reply {
        case .verified(let response): return response
        case .signed(let packet):
            if let mac {
                let reply = try mac.open(packet, as: ActorAuthenticatedReply.self, reply: true, maximumBytes: maximumBytes)
                return try trust.verifyReplyBinding(reply, for: call)
            }
            return try trust.verifyReply(packet, for: call, maximumBytes: maximumBytes)
        case .local(let payload):
            guard let port = localPort else { throw ActorAuthenticationError.wrongRecipient }
            return try trust.verifyLocalReply(payload, for: call, from: port.identity, maximumBytes: maximumBytes)
        }
    }

    private func transportFailure(for request: ActorRPCRequest) -> RoomCallFailure {
        return .outcomeUnknown
    }

    private func boundedDispatch(
        deadline: ContinuousClock.Instant, request: ActorRPCRequest,
        host: ActorHostIdentity, local: Bool = false,
        operation: @escaping @Sendable () async throws -> TransportReply
    ) async throws -> TransportReply {
        let sendTrace: SendPathTrace?
        let tracePrefix: String
        switch request {
        case .roomCommand(.messaging(.sendOperation)):
            if local { localSendDispatches &+= 1 } else { remoteSendDispatches &+= 1 }
            sendTrace = SendPathTrace.current; tracePrefix = "rpc"
        case .messageBatch(let items):
            remoteSendDispatches &+= 1
            remoteMessageBatches &+= 1
            remoteBatchedMessages &+= UInt64(items.count)
            sendTrace = SendPathTrace.current; tracePrefix = "rpc"
        case .policySnapshots:
            sendTrace = SendPathTrace.current; tracePrefix = "policy_rpc"
        default:
            sendTrace = nil; tracePrefix = "rpc"
        }
        defer { sendTrace?.mark("\(tracePrefix)_waiter_resumed") }
        guard accepting, ContinuousClock.now < deadline else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        guard !Task.isCancelled else { throw RoomCallFailure.notAccepted(.cancelled) }
        let dispatchPermit = try budget.acquire(.transport)
        let recoveryBatch: Bool
        switch request { case .recoveryBatch: recoveryBatch = true; default: recoveryBatch = false }
        // Maintenance has its own per-host quota. The outer actual-dispatch
        // limit still bounds total transport work, including timed-out callers.

        if recoveryBatch {
            guard activeRecoveryBatches < 4 else {
                batchRejectedGlobal = Self.increment(batchRejectedGlobal)
                throw RoomCallFailure.notAccepted(.overloaded)
            }
            guard recoveryBatchesByHost[host.hostID, default: 0] < 2 else {
                batchRejectedPeer = Self.increment(batchRejectedPeer)
                throw RoomCallFailure.notAccepted(.overloaded)
            }
        }
        let recoveryPermit = recoveryBatch ? try budget.acquire(.recovery) : nil
        let id = FastClusterUUID.shared.next()
        let failure = transportFailure(for: request)
        let completion = RoomRPCCompletion<TransportReply>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TransportReply, any Error>) in
                if Task.isCancelled || ContinuousClock.now >= deadline {
                    continuation.resume(throwing: RoomCallFailure.notAccepted(
                        Task.isCancelled ? .cancelled : .deadlineExceeded
                    ))
                    return
                }
                switch request {
                case .messageBatch(let items): roomInvocations &+= UInt64(items.count)
                case .roomCommand:
                    roomInvocations &+= 1
                default: break
                }
                completion.install(continuation)
                let timer = system.eventLoop.scheduleTask(
                    in: TimeAmount(max(.zero, ContinuousClock.now.duration(to: deadline)))
                ) { [self] in
                    if completion.cancelCaller(with: failure), recoveryBatch {
                        Task { await recordDispatchTimeout(recoveryBatch: true, cancelled: false) }
                    }
                }
                // Shutdown cancels the timer too. Unblock the caller, while the
                // actual operation below keeps ownership until it really settles.
                timer.futureResult.whenFailure { _ in _ = completion.cancelCaller(with: failure) }
                dispatchedCalls[id] = .init(host: host, completion: completion, timer: timer,
                    permit: dispatchPermit, recoveryPermit: recoveryPermit,
                    recoveryBatch: recoveryBatch)
                if recoveryBatch {
                    startRecoveryStage(.actualDispatch, id: id, items: Self.batchItemCount(request))
                    activeRecoveryBatches += 1
                    recoveryBatchesByHost[host.hostID, default: 0] += 1
                }
                // 物理调用在启动前就完成登记。唯一的任务负责结算，
                // 并在操作实际返回前持有此客户端，即使调用方已经退出。
                sendTrace?.mark("\(tracePrefix)_dispatch_registered")
                launchPhysicalDispatch(id: id, sendTrace: sendTrace, tracePrefix: tracePrefix,
                                       completion: completion, timer: timer, operation: operation)
            }
        } onCancel: {
            if completion.cancelCaller(with: failure) {
                Task { await self.recordDispatchTimeout(recoveryBatch: recoveryBatch,
                    cancelled: true) }
            }
        }
    }

    private nonisolated func launchPhysicalDispatch(
        id: UUID,
        sendTrace: SendPathTrace?,
        tracePrefix: String,
        completion: RoomRPCCompletion<TransportReply>,
        timer: Scheduled<Void>,
        operation: @escaping @Sendable () async throws -> TransportReply
    ) {
        Task { [self] in
            sendTrace?.mark("\(tracePrefix)_dispatch_task_enter")
            let result: Result<TransportReply, any Error>
            do { result = .success(try await SendPathTrace.$current.withValue(sendTrace) { try await operation() }) }
            catch { result = .failure(error) }
            sendTrace?.mark("\(tracePrefix)_dispatch_settle")
            completion.finishPhysical(with: result)
            timer.cancel()
            await completeDispatch(id: id)
        }
    }

    private func recordDispatchTimeout(recoveryBatch: Bool, cancelled: Bool) {
        if recoveryBatch {
            if cancelled { batchCallerCancellations = Self.increment(batchCallerCancellations) }
            else { batchCallerTimeouts = Self.increment(batchCallerTimeouts) }
        }
    }

    private func completeDispatch(id: UUID) {
        guard let call = dispatchedCalls.removeValue(forKey: id) else { return }

        if call.recoveryBatch {
            finishRecoveryStage(.actualDispatch, id: id)
            activeRecoveryBatches -= 1
            let remaining = recoveryBatchesByHost[call.host.hostID, default: 1] - 1
            if remaining == 0 { recoveryBatchesByHost.removeValue(forKey: call.host.hostID) }
            else { recoveryBatchesByHost[call.host.hostID] = remaining }
        }
        call.timer.cancel()
        call.permit.release()
        call.recoveryPermit?.release()
        pruneRetiredDescriptor(call.host)
        finishStopIfIdle()
    }

    // Session caller latency includes joining an existing actual handshake. It
    // is deliberately separate from the independently owned dispatch lifetime.
    private func recoveryBatchSession(for descriptor: RoomClusterHostDescriptor,
                                      deadline: ContinuousClock.Instant,
                                      request: ActorRPCRequest) async throws -> Session {
        let id = FastClusterUUID.shared.next()
        startRecoveryStage(.sessionCallerWait, id: id, items: Self.batchItemCount(request))
        defer { finishRecoveryStage(.sessionCallerWait, id: id) }
        return try await session(for: descriptor, deadline: deadline)
    }

    private static func batchItemCount(_ request: ActorRPCRequest) -> Int {
        if case .recoveryBatch(let items) = request { return items.count }
        return 0
    }

    private static func increment(_ value: UInt64, by amount: UInt64 = 1) -> UInt64 {
        let result = value.addingReportingOverflow(amount)
        return result.overflow ? .max : result.partialValue
    }

    private func startRecoveryStage(_ stage: RoomTransportRecoveryStage, id: UUID, items: Int) {
        var state = recoveryStageStates[stage] ?? .init()
        state.starts[id] = .now
        state.started = Self.increment(state.started)
        state.itemsStarted = Self.increment(state.itemsStarted, by: UInt64(items))
        recoveryStageStates[stage] = state
    }

    private func finishRecoveryStage(_ stage: RoomTransportRecoveryStage, id: UUID) {
        guard var state = recoveryStageStates[stage], let start = state.starts.removeValue(forKey: id) else { return }
        let elapsed = Self.milliseconds(start.duration(to: .now))
        state.completed = Self.increment(state.completed)
        state.totalMilliseconds += elapsed
        state.maxMilliseconds = max(state.maxMilliseconds, elapsed)
        recoveryStageStates[stage] = state
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return max(0, Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1_000_000_000_000_000)
    }

    private func recoveryStageSnapshots() -> [RoomTransportRecoveryStage: RoomTransportRecoveryStageSnapshot] {
        let now = ContinuousClock.now
        return Dictionary(uniqueKeysWithValues: RoomTransportRecoveryStage.allCases.map { stage in
            let state = recoveryStageStates[stage] ?? .init()
            return (stage, .init(active: state.starts.count, started: state.started, completed: state.completed,
                totalMilliseconds: state.totalMilliseconds, maxMilliseconds: state.maxMilliseconds,
                oldestMilliseconds: state.starts.values.min().map { Self.milliseconds($0.duration(to: now)) } ?? 0,
                itemsStarted: state.itemsStarted))
        })
    }

    private func session(for descriptor: RoomClusterHostDescriptor,
                         deadline: ContinuousClock.Instant) async throws -> Session {
        guard ContinuousClock.now < deadline else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        guard !Task.isCancelled else { throw RoomCallFailure.notAccepted(.cancelled) }
        let host = descriptor.identity
        let minimumExpiry = ContinuousClock.now + .milliseconds(100)
        if let current = sessions[host], current.expires > minimumExpiry { return current }
        sessions = sessions.filter { $0.value.expires > minimumExpiry }
        let waiterPermit = try budget.acquire(.waiter)
        defer { waiterPermit.release() }
        let generation = descriptorGenerations[host, default: 0]
        let handshakeID: UUID
        if let currentID = handshakeIDs[host] {
            handshakeID = currentID
        } else {
            guard handshakes.count < limits.maximumSessions,
                  sessions.count < limits.maximumSessions else {
                throw RoomCallFailure.notAccepted(.overloaded)
            }
            let handshakePermit = try budget.acquire(.transport)
            handshakeID = UUID()
            let task = Task { [weak self] () throws -> Session in
                guard let self else { throw RoomCallFailure.notAccepted(.retired) }
                return try await self.openSession(descriptor, deadline: deadline)
            }
            handshakes[host] = task
            handshakeIDs[host] = handshakeID
            Task { [weak self] in
                let result = await task.result
                await self?.finishHandshake(host: host, id: handshakeID,
                                            generation: generation, result: result)
                handshakePermit.release()
            }
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: RoomCallFailure.notAccepted(.cancelled))
                    return
                }
                let timer = Task { [weak self] in
                    do { try await ContinuousClock().sleep(until: deadline) }
                    catch { return }
                    await self?.removeHandshakeWaiter(host: host, id: handshakeID,
                                                      waiterID: waiterID, reason: .deadlineExceeded)
                }
                handshakeWaiters[host, default: [:]][waiterID] =
                    .init(continuation: continuation, timer: timer)
                handshakeWaiterCount += 1
            }
        } onCancel: {
            Task { await self.removeHandshakeWaiter(host: host, id: handshakeID,
                                                    waiterID: waiterID, reason: .cancelled) }
        }
    }

    private func openSession(_ descriptor: RoomClusterHostDescriptor,
                             deadline: ContinuousClock.Instant) async throws -> Session {
        let local = localPort.map { descriptor.identity == $0.identity && descriptor.endpointID == $0.endpointID } == true
        let agreement: Curve25519.KeyAgreement.PrivateKey? = local ? nil : .init()
        let hello = ActorSessionHello(
            serviceID: signer.serviceID, callerIncarnation: callerIncarnation,
            recipient: descriptor.identity, handshakeID: UUID(), agreementKey: agreement?.publicKey.rawRepresentation
        )
        let packet = try signer.sign(hello, maximumBytes: min(16_384, limits.maximumRequestBytes))
        var last: (any Error)?
        for attempt in 0..<configuration.maximumSessionOpenAttempts {
            guard !Task.isCancelled else { throw RoomCallFailure.notAccepted(.retired) }
            guard ContinuousClock.now < deadline else { break }
            let callStarted = ContinuousClock.now
            do {
                let reply: ActorSignedPacket
                let capability: ActorLocalCapability?
                if let port = localPort, descriptor.identity == port.identity,
                   descriptor.endpointID == port.endpointID {
                    (reply, capability) = try await port.inbound.openLocalSession(
                        packet, generation: port.generation)
                } else {
                    let endpoint = try RoomHostEndpoint.resolve(id: descriptor.endpointID, using: system)
                    reply = try await IMRemoteCall.with(timeout: boundedTimeout(deadline)) {
                        try await endpoint.openSession(packet)
                    }
                    capability = nil
                }
                let grant = try trust.verifySessionGrant(reply, for: hello,
                                                         maximumBytes: limits.maximumReplyBytes)
                guard grant.remainingLifetime.rawValue > 100 else {
                    throw ActorAuthenticationError.sessionExpired
                }
                let expires = callStarted + grant.remainingLifetime.duration - .milliseconds(100)
                let permit = try budget.acquire(.session, expiresAt: expires)
                let mac = try agreement.map { try ActorSessionMAC(privateKey: $0, peerKey: grant.agreementKey ?? Data(),
                    transcript: ActorProtobuf.encode(hello), sessionID: grant.sessionID, client: signer.serviceID,
                    server: trust.configuredHostServiceID(for: descriptor.identity.hostID)) }
                return Session(grant: grant, mac: mac, expires: expires,
                    nextSequence: 0, sendWindow: .init(sessionID: grant.sessionID), localCapability: capability, permit: permit)
            } catch {
                last = error
                if attempt + 1 < configuration.maximumSessionOpenAttempts {
                    try? await Task.sleep(for: min(.milliseconds(50),
                                                   max(.zero, ContinuousClock.now.duration(to: deadline))))
                }
            }
        }
        throw last ?? RoomCallFailure.notAccepted(.unavailable)
    }

    private func remainingBudget(_ deadline: ContinuousClock.Instant) throws -> ActorMilliseconds {
        let remaining = ContinuousClock.now.duration(to: deadline)
        let components = remaining.components
        let milliseconds = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        guard milliseconds > 0 else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        return try .init(min(milliseconds, configuration.callTimeout.rawValue))
    }

    private func boundedTimeout(_ deadline: ContinuousClock.Instant) -> Duration {
        max(.milliseconds(1), min(ContinuousClock.now.duration(to: deadline), configuration.callTimeout.duration))
    }

    private func hasRetiredWork(_ host: ActorHostIdentity) -> Bool {
        activeExchangesByHost[host, default: 0] > 0 || handshakes[host] != nil ||
            dispatchedCalls.values.contains(where: { $0.host == host })
    }

    /// 发现组件的所有者只有在旧 IMNode 的原生或远程调用、
    /// 握手及预留授权均已结算后，才可将其标记为下线。
    public func retiredIdentityIsDrained(_ host: ActorHostIdentity) -> Bool {
        return descriptors[host] == nil && !hasRetiredWork(host)
    }

    /// Close new admission immediately, then report whether actual old work drained.
    /// Exact existing grants may still settle; signed advertisements can reopen admission.
    func directorySuspended(_ host: ActorHostIdentity) -> Bool { suspendedHosts.contains(host) }

    public func suspendUnreachableHost(_ host: ActorHostIdentity) -> Bool {
        guard descriptors[host] != nil else { return false }
        // Close admission first: repeated recovery calls must not prevent the
        // Discovery owner from ever observing an actually drained old node.
        suspendedHosts.insert(host)
        rejectPendingMessageBatch(on: host, reason: .unavailable)
        guard !hasRetiredWork(host) else { return false }
        sessions.removeValue(forKey: host)
        return true
    }

    private func pruneRetiredDescriptor(_ host: ActorHostIdentity) {
        guard retiredDescriptors[host] != nil, !hasRetiredWork(host) else { return }
        retiredDescriptors.removeValue(forKey: host)
        suspendedHosts.remove(host)
        sessions.removeValue(forKey: host)
        descriptorGenerations.removeValue(forKey: host)

    }

    private func finishHandshake(host: ActorHostIdentity, id: UUID,
                                 generation: UInt64, result: Result<Session, any Error>) {
        guard handshakeIDs[host] == id else { return }
        handshakes.removeValue(forKey: host)
        handshakeIDs.removeValue(forKey: host)
        let waiters = handshakeWaiters.removeValue(forKey: host) ?? [:]
        handshakeWaiterCount -= waiters.count
        let delivered: Result<Session, any Error>
        if !accepting || descriptorGenerations[host] != generation {
            delivered = .failure(RoomCallFailure.notAccepted(.retired))
        } else {
            if case .success(let opened) = result { sessions[host] = opened }
            delivered = result
        }
        for waiter in waiters.values {
            waiter.timer.cancel()
            waiter.continuation.resume(with: delivered)
        }
        pruneRetiredDescriptor(host)
        finishStopIfIdle()
    }

    private func removeHandshakeWaiter(host: ActorHostIdentity, id: UUID,
                                       waiterID: UUID, reason: RoomFailureReason) {
        guard handshakeIDs[host] == id,
              let waiter = handshakeWaiters[host]?.removeValue(forKey: waiterID) else { return }
        handshakeWaiterCount -= 1
        if handshakeWaiters[host]?.isEmpty == true { handshakeWaiters.removeValue(forKey: host) }
        waiter.timer.cancel()
        waiter.continuation.resume(throwing: RoomCallFailure.notAccepted(reason))
    }

    private func failHandshakeWaiters(host: ActorHostIdentity, reason: RoomFailureReason) {
        let waiters = handshakeWaiters.removeValue(forKey: host) ?? [:]
        handshakeWaiterCount -= waiters.count
        for waiter in waiters.values {
            waiter.timer.cancel()
            waiter.continuation.resume(throwing: RoomCallFailure.notAccepted(reason))
        }
    }

    private func advanceDescriptorGeneration(_ host: ActorHostIdentity) {
        precondition(nextDescriptorGeneration < UInt64.max)
        nextDescriptorGeneration += 1
        descriptorGenerations[host] = nextDescriptorGeneration
    }

    private struct Session: Sendable {
        let grant: ActorSessionGrant
        let mac: ActorSessionMAC?
        let expires: ContinuousClock.Instant
        var nextSequence: UInt64
        var sendWindow: GatewayCoreSendWindow
        var lastSend: ContinuousClock.Instant?
        var nextControl = ContinuousClock.now
        let localCapability: ActorLocalCapability?
        let permit: RoomClusterBudget.Permit
    }

    private struct ReplyVerificationFailure: Error {
        let underlying: any Error
    }

    private enum TransportReply: Sendable {
        case verified(ActorRPCResponse)
        case signed(ActorSignedPacket)
        case local(ActorLocalPayload<ActorAuthenticatedReply>)
        var codecBytes: Int {
            switch self {
            case .verified: 0
            case .signed(let packet): packet.body.count
            case .local(let payload): payload.byteCount
            }
        }
    }

    private struct HandshakeWaiter {
        let continuation: CheckedContinuation<Session, any Error>
        let timer: Task<Void, Never>
    }

    private struct RecoveryStageState {
        var starts: [UUID: ContinuousClock.Instant] = [:]
        var started: UInt64 = 0
        var completed: UInt64 = 0
        var totalMilliseconds: Double = 0
        var maxMilliseconds: Double = 0
        var itemsStarted: UInt64 = 0
    }

    private struct DispatchedCall {
        let host: ActorHostIdentity
        let completion: RoomRPCCompletion<TransportReply>
        let timer: Scheduled<Void>
        let permit: RoomClusterBudget.Permit
        let recoveryPermit: RoomClusterBudget.Permit?
        let recoveryBatch: Bool
    }
}

private extension RoomClientPrincipal {
    var actorPrincipal: ActorCallPrincipal {
        switch self {
        case .user(let id): .user(id)
        case .service: .service
        }
    }
}

/// 跨节点 RPC 批次与跟踪用的无系统调用原子 UUID 生成器。
private final class FastClusterUUID: Sendable {
    static let shared = FastClusterUUID()

    private let prefix: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
    private let counter = Atomic<UInt64>(0)

    private init() {
        let seed = UUID().uuid
        self.prefix = (seed.0, seed.1, seed.2, seed.3, seed.4, seed.5, (seed.6 & 0x0F) | 0x40, seed.7)
    }

    @inline(__always)
    func next() -> UUID {
        let seq = counter.wrappingAdd(1, ordering: .relaxed).newValue
        return UUID(uuid: (
            prefix.0, prefix.1, prefix.2, prefix.3,
            prefix.4, prefix.5, prefix.6, prefix.7,
            UInt8((seq >> 56) & 0x3F) | 0x80,
            UInt8((seq >> 48) & 0xFF),
            UInt8((seq >> 40) & 0xFF),
            UInt8((seq >> 32) & 0xFF),
            UInt8((seq >> 24) & 0xFF),
            UInt8((seq >> 16) & 0xFF),
            UInt8((seq >> 8) & 0xFF),
            UInt8(seq & 0xFF)
        ))
    }
}
