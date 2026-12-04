import Distributed
import IMActorSystem
import Crypto
import Foundation
import NIOCore
import IMV2ActorContracts
import IMV2ActorRuntime
import IMV2Core
import Synchronization

actor V2RoomClusterPeer {
    // Bound inline codec work by the already prepared model cost and received
    // reply bytes. This only selects execution; wire admission limits are unchanged.
    private static let maximumInlineMessageCodecBytes = 16_384
    package func forwardPair(_ pair: V2ActorForwardPairWire, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> V2ActorForwardMessageResultWire {
        let response = try await exchange(.forwardPair(pair), on: host,
            principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .forwardPair(let result) = response,
              result.sourceMessageID == pair.source.messageID, result.targetRoomID == pair.targetRoomID else {
            throw V2RoomCallFailure.outcomeUnknown
        }
        return result
    }
    package func policyPressure(endpoint: String, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> V2PolicyDirectoryPressure {
        let response = try await exchange(.policyPressure(endpoint: endpoint), on: host,
            principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .policyPressure(let value) = response, value.owners >= 0, value.inFlight >= 0 else {
            throw V2ActorAuthenticationError.invalidRequest
        }
        return value
    }

    package func mutatePolicy(_ mutation: V2PolicyMutationWire, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> V2PolicyMutationReceiptWire {
        let response = try await exchange(.mutatePolicy(mutation), on: host,
            principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        if case .policyMutationIdentityConflict(let original) = response {
            guard original == mutation else { throw V2RoomCallFailure.outcomeUnknown }
            throw V2PolicyMutationServiceError.identityConflict
        }
        guard case .policyMutationCommitted(let receipt) = response, receipt.matches(mutation) else {
            throw V2RoomCallFailure.outcomeUnknown
        }
        return receipt
    }
    package func policySnapshots(_ request: V2PolicySnapshotRequestWire, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> V2PolicySnapshotBatchWire {
        V2SendPathTrace.current?.mark("policy_rpc_client_enter")
        defer { V2SendPathTrace.current?.mark("policy_rpc_client_return") }
        let response = try await exchange(.policySnapshots(request), on: host, principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .policySnapshots(let batch) = response, batch.session.source == host,
              batch.session.recipient == request.subscriber.host, batch.interestRevision == request.interestRevision,
              batch.snapshots.count == request.scopes.count,
              Set(batch.snapshots.map { $0.scope.key }) == Set(request.scopes.map(\.key)) else { throw V2RoomCallFailure.outcomeUnknown }
        return batch
    }
    package func releasePolicyInterests(_ request: V2PolicyInterestReleaseWire, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws {
        guard request.source == host else { throw V2RoomCallFailure.notAccepted(.invalidRequest) }
        let response = try await exchange(.releasePolicyInterests(request), on: host, principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .acknowledged = response else { throw V2RoomCallFailure.outcomeUnknown }
    }
    package func updatePolicySnapshot(_ request: V2PolicySnapshotUpdateWire, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws {
        let response = try await exchange(.updatePolicySnapshot(request), on: host, principal: .service, deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .acknowledged = response else { throw V2RoomCallFailure.outcomeUnknown }
    }
    private let system: IMActorSystem
    private let signer: V2ActorSigningIdentity
    private let trust: V2ActorTrustStore
    private let limits: V2ActorAuthenticationLimits
    private let configuration: V2RoomRuntimeConfiguration
    public nonisolated let callerIncarnation: UUID
    private let localPort: V2RoomLocalPort?
    private var descriptors: [V2ActorHostIdentity: V2RoomClusterHostDescriptor] = [:]
    private var retiredDescriptors: [V2ActorHostIdentity: V2RoomClusterHostDescriptor] = [:]
    private var suspendedHosts: Set<V2ActorHostIdentity> = []
    private struct QueuedMessage: Sendable {
        let id: UUID
        let item: V2RoomMessageBatchItem
        let deadline: ContinuousClock.Instant
        let completion: V2RoomRPCCompletion<V2RoomResponse>
        let trace: V2SendPathTrace?
    }

    private final class MessageBatchReceipts: Sendable {
        private let messages: [QueuedMessage]
        private let settled = Mutex<UInt64>(0)

        init(_ messages: [QueuedMessage]) { self.messages = messages }

        func apply(_ outcomes: [V2RoomMessageBatchReplyItem], terminal: Bool) throws {
            try settled.withLock { indices in
                var next = indices
                for item in outcomes {
                    guard messages.indices.contains(item.index), item.index < UInt64.bitWidth else {
                        throw V2RoomCallFailure.outcomeUnknown
                    }
                    let bit = UInt64(1) << item.index
                    guard next & bit == 0 else { throw V2RoomCallFailure.outcomeUnknown }
                    next |= bit
                }
                guard !terminal || next.nonzeroBitCount == messages.count else { throw V2RoomCallFailure.outcomeUnknown }
                indices = next
            }
            for item in outcomes {
                let message = messages[item.index]
                if !terminal { message.trace?.mark("rpc_message_batch_partial_result") }
                switch item.outcome {
                case .result(.messaging(let result))
                    where V2RoomClusterPeer.validMessageBatchResult(result, for: message.item.operation):
                    message.completion.finishPhysical(with: .success(.messaging(result)))
                case .failure(let failure):
                    message.completion.finishPhysical(with: .failure(failure))
                default:
                    message.completion.finishPhysical(with: .failure(V2RoomCallFailure.outcomeUnknown))
                }
            }
        }
    }
    private struct PendingMessageBatch {
        let id: UUID
        let timer: Task<Void, Never>
        var ready = false
        var messages: [QueuedMessage] = []
    }
    private var pendingMessageBatches: [V2ActorHostIdentity: [PendingMessageBatch]] = [:]
    // Bounded independently of in-flight wire credits. The usual batch wait and all
    // caller deadlines still apply. Multiple rooms can continue filling the next frame.
    private static let maximumPendingBatchesPerHost = 8
    private var dispatchedMessages: [UUID: V2RoomRPCCompletion<V2RoomResponse>] = [:]
    private var windowControls: [UUID: Task<Void, Error>] = [:]
    private struct WindowWaiter {
        let entered: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let cost: V2RoomSendCost
        var progress = V2WindowWaitProgress.beforeCall
        let completion: CheckedContinuation<V2RoomSendClaim, any Error>
    }
    private struct WindowWaitGroup {
        var waiters: [WindowWaiter] = []
        var alarm: Task<Void, Never>?
        var due: ContinuousClock.Instant?
    }
    private var windowWaiters: [UUID: WindowWaitGroup] = [:]
    private var idleWindowTimers: [UUID: Task<Void, Never>] = [:]

    private var messageBatchQueueFull: UInt64 = 0
    private var prewriteWindowReuses: UInt64 = 0
    private var sendWindowWaitExpired: UInt64 = 0
    private var sendWindowWaits: UInt64 = 0
    private var windowExpiryProgress = [UInt64](repeating: 0, count: V2WindowWaitProgress.allCases.count)
    private var controlsExpandedForWaiters: UInt64 = 0
    private var activeExchangesByHost: [V2ActorHostIdentity: Int] = [:]
    private var sessions: [V2ActorHostIdentity: Session] = [:]
    private var sessionClosures: [UUID: Task<Void, Never>] = [:]
    private var handshakes: [V2ActorHostIdentity: Task<Session, any Error>] = [:]
    private var handshakeIDs: [V2ActorHostIdentity: UUID] = [:]
    private var handshakeWaiters: [V2ActorHostIdentity: [UUID: HandshakeWaiter]] = [:]
    private var handshakeWaiterCount = 0
    private var nextDescriptorGeneration: UInt64 = 0
    private var descriptorGenerations: [V2ActorHostIdentity: UInt64] = [:]
    private let stableHostID: V2ActorHostID
    private let budget: V2RoomClusterBudget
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
    private var recoveryStageStates: [V2RoomTransportRecoveryStage: RecoveryStageState] = [:]
    private var batchCallerTimeouts: UInt64 = 0
    private var batchCallerCancellations: UInt64 = 0
    private var batchRejectedGlobal: UInt64 = 0
    private var batchRejectedPeer: UInt64 = 0
    private var recoveryBatchesByHost: [V2ActorHostID: Int] = [:]
    private var accepting = true

    init(system: IMActorSystem, signer: V2ActorSigningIdentity,
         trust: V2ActorTrustStore, limits: V2ActorAuthenticationLimits,
         configuration: V2RoomRuntimeConfiguration,
         callerIncarnation: UUID, localPort: V2RoomLocalPort?,
         stableHostID: V2ActorHostID, budget: V2RoomClusterBudget) {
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
    public func register(_ descriptor: V2RoomClusterHostDescriptor) throws {
        try installDiscovered(descriptor)
        system.connect(host: descriptor.address, port: descriptor.port)
    }

    // Publish within this Peer turn so discovery and suspension cannot overwrite
    // each other's state across a control-Actor await. Directory locks never await.
    func installPublished(_ descriptor: V2RoomClusterHostDescriptor,
                          directory: V2RoomClusterDirectory) throws {
        try installDiscovered(descriptor)
        directory.publish(descriptor, peer: self, suspended: suspendedHosts.contains(descriptor.identity))
    }

    func suspendPublished(_ host: V2ActorHostIdentity, directory: V2RoomClusterDirectory) -> Bool {
        let drained = suspendUnreachableHost(host)
        directory.suspend(host)
        return drained
    }

    public func installDiscovered(_ descriptor: V2RoomClusterHostDescriptor) throws {
        guard accepting else { throw V2RoomCallFailure.notAccepted(.retired) }
        if let current = descriptors[descriptor.identity] {
            guard current.endpointID == descriptor.endpointID else {
                // 新的物理 ActorID 要求新的宿主实例标识。
                throw V2RoomCallFailure.notAccepted(.staleActivation)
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
            throw V2RoomCallFailure.notAccepted(.overloaded)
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
    package func resolvePolicyHost(hostID: V2ActorHostID, endpoint: String) throws -> V2ActorHostIdentity {
        guard accepting else { throw V2RoomCallFailure.notAccepted(.retired) }
        let matches = descriptors.values.filter {
            $0.identity.hostID == hostID && $0.accessibleShardIDs.contains(endpoint)
                && $0.isHealthy && !suspendedHosts.contains($0.identity)
        }
        guard matches.count == 1, let descriptor = matches.first else { throw V2RoomCallFailure.notAccepted(.unavailable) }
        return descriptor.identity
    }

    public func stop() {
        accepting = false
        for timer in idleWindowTimers.values { timer.cancel() }
        idleWindowTimers.removeAll()
        for id in Array(windowWaiters.keys) { failWindowWaiters(id, reason: .retired) }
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

    private func scheduleClose(_ session: Session, host: V2ActorHostIdentity, descriptor: V2RoomClusterHostDescriptor) {
            let id = session.grant.sessionID
            sessionClosures[id] = Task { [self] in
                do {
                    let packet = try signer.sign(session.grant, maximumBytes: 16_384)
                    if let port = localPort, port.identity == host, port.endpointID == descriptor.endpointID {
                        try await port.inbound.closeSession(packet)
                    } else {
                        let endpoint = try V2RoomHostEndpoint.resolve(id: descriptor.endpointID, using: system)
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

    private func retireWindowSession(_ host: V2ActorHostIdentity, descriptor: V2RoomClusterHostDescriptor) {
        if let old = sessions.removeValue(forKey: host) {
            idleWindowTimers.removeValue(forKey: old.grant.sessionID)?.cancel()
            failWindowWaiters(old.grant.sessionID, reason: .unavailable)
            scheduleClose(old, host: host, descriptor: descriptor)
        }
    }

    private func completeSessionClose(_ id: UUID) {
        sessionClosures.removeValue(forKey: id)
        finishStopIfIdle()
    }

    public func callMetricsSnapshot() -> V2RoomTransportCallMetricsSnapshot {
        var result = V2RoomTransportCallMetricsSnapshot(roomInvocations: roomInvocations,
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
        result.messageCreditWaits = ["gateway_core_window_wait": sendWindowWaits, "gateway_core_local_prewrite_reclaimed": prewriteWindowReuses,
                                     "gateway_core_window_demand_expanded": controlsExpandedForWaiters]
        for stage in V2WindowWaitProgress.allCases {
            result.messageCreditWaits[stage.metric] = windowExpiryProgress[stage.rawValue]
        }
        return result
    }

    public func sessionCount() -> Int { sessions.count }
    public func handshakeWaiterSnapshot() -> Int { handshakeWaiterCount }
    public func retiredDescriptorCount() -> Int { retiredDescriptors.count }
    public func dispatchedCallCount() -> Int { dispatchedCalls.count }
    func call(_ request: V2RoomRequest, on host: V2ActorHostIdentity, principal: V2RoomClientPrincipal,
              deadline: ContinuousClock.Instant) async throws -> V2RoomResponse {
        if let operation = batchedMessage(request, host: host, principal: principal) {
            return try await enqueueMessage(operation, host: host, deadline: deadline)
        }
        switch try await exchange(.roomCommand(request), on: host, principal: principal.actorPrincipal,
                                  deadline: deadline) {
        case .result(let value): return value
        case .failure(let failure): throw failure
        default: throw V2RoomCallFailure.outcomeUnknown
        }
    }

    private func batchedMessage(_ request: V2RoomRequest, host: V2ActorHostIdentity,
        principal: V2RoomClientPrincipal) -> V2MessageSendOperationCommand? {
        guard localPort?.identity != host,
              limits.maximumRequestBytes >= V2RoomMessageBatchItem.maximumRequestBytes,
              limits.maximumReplyBytes >= V2RoomMessageBatchItem.maximumReplyBytes,
              case .messaging(.sendOperation(let operation)) = request,
              case .user(let sender) = principal.actorPrincipal, sender == operation.command.senderUserID,
              V2RoomMessageBatchItem.allows(operation) else { return nil }
        return operation
    }

    private func enqueueMessage(_ operation: V2MessageSendOperationCommand, host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> V2RoomResponse {
        let id = UUID()
        let completion = V2RoomRPCCompletion<V2RoomResponse>()
        let trace = V2SendPathTrace.current
        trace?.mark("rpc_message_batch_queued")
        defer { trace?.mark("rpc_message_batch_return") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, deadline > .now else {
                    continuation.resume(throwing: V2RoomCallFailure.notAccepted(
                        Task.isCancelled ? .cancelled : .deadlineExceeded))
                    return
                }
                guard accepting, !suspendedHosts.contains(host), descriptors[host] != nil else {
                    continuation.resume(throwing: V2RoomCallFailure.notAccepted(.unavailable))
                    return
                }
                if let tail = pendingMessageBatches[host]?.last, !tail.ready,
                   tail.messages.count == V2RoomMessageBatchItem.maximumCount ||
                     tail.messages.contains(where: { $0.item.operation.command.roomID == operation.command.roomID }) {
                    flushMessageBatch(host: host, id: tail.id)
                }
                if pendingMessageBatches[host]?.last?.ready != false {
                    guard (pendingMessageBatches[host]?.count ?? 0) < Self.maximumPendingBatchesPerHost else {
                        messageBatchQueueFull &+= 1
                        continuation.resume(throwing: V2RoomCallFailure.notAccepted(.overloaded))
                        return
                    }
                    let batchID = UUID()
                    let collectUntil = min(deadline, .now + .milliseconds(2))
                    let timer = Task { [weak self] in
                        do { try await Task.sleep(until: collectUntil) } catch { return }
                        await self?.flushMessageBatch(host: host, id: batchID)
                    }
                    pendingMessageBatches[host, default: []].append(.init(id: batchID, timer: timer))
                }
                completion.install(continuation)
                let tailIndex = pendingMessageBatches[host]!.count - 1
                pendingMessageBatches[host]![tailIndex].messages.append(.init(id: id,
                    item: .init(operation: operation), deadline: deadline, completion: completion,
                    trace: trace))
                if let tail = pendingMessageBatches[host]?.last, tail.messages.count == V2RoomMessageBatchItem.maximumCount {
                    flushMessageBatch(host: host, id: tail.id)
                }
            }
        } onCancel: {
            Task { await self.cancelQueuedMessage(host: host, id: id) }
        }
    }

    private func cancelQueuedMessage(host: V2ActorHostIdentity, id: UUID) {
        if let batches = pendingMessageBatches[host] {
            for (i, batch) in batches.enumerated() {
                guard let j = batch.messages.firstIndex(where: { $0.id == id }) else { continue }
                let message = pendingMessageBatches[host]![i].messages.remove(at: j)
                message.completion.finishPhysical(with: .failure(V2RoomCallFailure.notAccepted(.cancelled)))
                if pendingMessageBatches[host]![i].messages.isEmpty {
                    pendingMessageBatches[host]!.remove(at: i).timer.cancel()
                    if pendingMessageBatches[host]!.isEmpty { pendingMessageBatches.removeValue(forKey: host) }
                    drainReadyBatches(on: host)
                }
                return
            }
        }
        dispatchedMessages[id]?.cancelCaller(with: V2RoomCallFailure.outcomeUnknown)
    }

    private func flushMessageBatch(host: V2ActorHostIdentity, id: UUID) {
        guard let i = pendingMessageBatches[host]?.firstIndex(where: { $0.id == id }) else { return }
        pendingMessageBatches[host]![i].ready = true
        drainReadyBatches(on: host)
    }

    private func drainReadyBatches(on host: V2ActorHostIdentity) {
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
                message.completion.finishPhysical(with: .failure(V2RoomCallFailure.notAccepted(.deadlineExceeded)))
                return false
            }
            guard !live.isEmpty else { continue }
            // Bound ready batches before allocating their Swift tasks. Transfer the
            // same process exchange permit used by direct RPCs to the batch owner.
            let permit: V2RoomClusterBudget.Permit
            do { permit = try budget.acquire(.exchange) } catch {
                for message in live { message.completion.finishPhysical(with: .failure(error)) }
                continue
            }
            for message in live { dispatchedMessages[message.id] = message.completion }
            Task { await V2SendPathTrace.$current.withValue(nil) {
                await self.sendMessageBatch(live, on: host, permit: permit)
            } }
        }
    }

    private func rejectPendingMessageBatch(on host: V2ActorHostIdentity, reason: V2RoomFailureReason) {
        for batch in pendingMessageBatches.removeValue(forKey: host) ?? [] {
            batch.timer.cancel()
            for message in batch.messages {
                message.completion.finishPhysical(with: .failure(V2RoomCallFailure.notAccepted(reason)))
            }
        }
    }

    private func sendMessageBatch(_ messages: [QueuedMessage], on host: V2ActorHostIdentity,
                                  permit: V2RoomClusterBudget.Permit) async {
        defer {
            permit.release()
            for message in messages { dispatchedMessages.removeValue(forKey: message.id) }
            finishStopIfIdle()
        }
        guard messages.count > 1 else { await sendPhysicalBatch(messages, on: host, permit: permit); return }
        do {
            guard let descriptor = descriptors[host], let deadline = messages.map(\.deadline).min() else {
                throw V2RoomCallFailure.notAccepted(.unavailable)
            }
            let maximum: V2RoomSendCost
            if let cached = sessions[host], cached.expires > .now + .milliseconds(100) {
                maximum = cached.grant.maximumSendClaim
            } else {
                maximum = try await session(for: descriptor, deadline: deadline).grant.maximumSendClaim
            }
            guard maximum.requests > 0 else { throw V2RoomCallFailure.notAccepted(.unavailable) }
            // Batched operations contain bounded plain text and exactly three IDs.
            let maxItemBytes = UInt64(192 + RoomID.maximumUTF8Bytes + UserID.maximumUTF8Bytes
                                       + ClientMessageID.maximumUTF8Bytes + V2RoomMessageBatchItem.maximumPlainTextBytes)
            if maximum.requests >= UInt64(messages.count), maximum.bytes >= UInt64(messages.count) * maxItemBytes {
                await sendPhysicalBatch(messages, on: host, permit: permit)
                return
            }
            var part: [QueuedMessage] = [], bytes: UInt64 = 0
            for message in messages {
                let cost = V2ActorRPCRequest.charge(message.item.operation)
                guard cost <= maximum.bytes else {
                    message.completion.finishPhysical(with: .failure(V2RoomCallFailure.notAccepted(.overloaded)))
                    continue
                }
                if !part.isEmpty, UInt64(part.count) >= maximum.requests || cost > maximum.bytes - bytes {
                    await sendPhysicalBatch(part, on: host, permit: permit)
                    part.removeAll(keepingCapacity: true)
                    bytes = 0
                }
                part.append(message)
                bytes += cost
            }
            if !part.isEmpty { await sendPhysicalBatch(part, on: host, permit: permit) }
        } catch {
            for message in messages { message.completion.finishPhysical(with: .failure(error)) }
        }
    }

    private func sendPhysicalBatch(_ messages: [QueuedMessage], on host: V2ActorHostIdentity,
                                   permit: V2RoomClusterBudget.Permit) async {
        guard let deadline = messages.map(\.deadline).min() else { return }
        do {
            let items = messages.map(\.item)
            if messages.count == 1, let message = messages.first {
                let item = message.item
                let reply = try await V2SendPathTrace.$current.withValue(message.trace) {
                    try await exchange(.roomCommand(item.request), on: host,
                        principal: .user(item.operation.command.senderUserID), deadline: deadline, reservedExchange: permit)
                }
                switch reply {
                case .result(let result): message.completion.finishPhysical(with: .success(result))
                case .failure(let failure): message.completion.finishPhysical(with: .failure(failure))
                default: throw V2RoomCallFailure.outcomeUnknown
                }
                return
            }
            let trace: V2SendPathTrace?
            if V2SendPathTrace.enabled {
                let operations = items.compactMap { try? $0.operation.identity.operation.rawOperationID }
                trace = V2SendPathTrace.shouldCollect(operations: operations)
                    ? V2SendPathTrace(operations: operations, segment: "gateway_rpc_batch") : nil
            } else {
                trace = nil
            }
            let receipts = MessageBatchReceipts(messages)
            let response: V2ActorRPCResponse
            if let trace {
                defer { trace.finish() }
                response = try await V2SendPathTrace.$current.withValue(trace) {
                    try await exchange(.messageBatch(items), on: host, principal: .service,
                        deadline: deadline, batchReceipts: receipts, reservedExchange: permit)
                }
            } else {
                response = try await exchange(.messageBatch(items), on: host, principal: .service,
                    deadline: deadline, batchReceipts: receipts, reservedExchange: permit)
            }
            if case .failure(let failure) = response { throw failure }
            guard case .messageBatch(let outcomes) = response else { throw V2RoomCallFailure.outcomeUnknown }
            try receipts.apply(outcomes, terminal: true)
        } catch {
            for message in messages { message.completion.finishPhysical(with: .failure(error)) }
        }
    }

    private static func validMessageBatchResult(_ result: V2RoomMessagingResult,
        for operation: V2MessageSendOperationCommand) -> Bool {
        switch result {
        case .sendOperation(.receipt(let receipt)):
            return (try? receipt.validates(identity: operation.identity, fingerprint: operation.fingerprint)) == true
        case .sendOperation(.deferred(let hint)):
            return (try? hint.validates(identity: operation.identity, fingerprint: operation.fingerprint)) == true
        case .sendOperation, .failure: return true
        default: return false
        }
    }



    func recover(_ queries: [V2ActorRoomRecoveryItemQuery], on host: V2ActorHostIdentity,
                 deadline: ContinuousClock.Instant) async throws -> [V2RoomRecoveryQueryOutcome] {
        guard !queries.isEmpty, queries.count <= 100 else { throw V2RoomCallFailure.notAccepted(.invalidRequest) }
        let response = try await exchange(.recoveryBatch(queries), on: host, principal: .service,
                                          deadline: deadline)
        if case .failure(let failure) = response { throw failure }
        guard case .recoveryBatch(let results) = response, results.map(\.query) == queries else {
            throw V2RoomCallFailure.outcomeUnknown
        }
        return try results.map { value in
            switch value.outcome {
            case .failure(let failure): return .init(query: value.query, result: .failure(failure))
            case .result(let result):
                switch result {
                case .recovery(.state(.state(let state))) where state.roomID != value.query.roomID: throw V2RoomCallFailure.outcomeUnknown
                case .recovery(.state), .recovery(.failure): return .init(query: value.query, result: .success(result))
                default: throw V2RoomCallFailure.outcomeUnknown
                }
            }
        }
    }

    private func exchange(_ request: V2ActorRPCRequest, on host: V2ActorHostIdentity,
                          principal: V2ActorCallPrincipal, deadline: ContinuousClock.Instant,
                          batchReceipts: MessageBatchReceipts? = nil, reservedExchange: V2RoomClusterBudget.Permit? = nil) async throws -> V2ActorRPCResponse {
        let sendTrace: V2SendPathTrace?
        switch request {
        case .roomCommand(.messaging(.sendOperation)), .messageBatch: sendTrace = V2SendPathTrace.current
        default: sendTrace = nil
        }
        let inlineMessageCodec: Bool
        if case .roomCommand(.messaging(.sendOperation(let command))) = request {
            inlineMessageCodec = command.estimatedRetainedBytes <= Self.maximumInlineMessageCodecBytes
        } else { inlineMessageCodec = false }
        sendTrace?.mark("rpc_exchange_enter")
        defer { sendTrace?.mark("rpc_exchange_return") }
        let recoveryBatch: Bool
        switch request { case .recoveryBatch: recoveryBatch = true; default: recoveryBatch = false }
        let boundedBatch = recoveryBatch || request.isMessageBatch
        let requestBytes = boundedBatch ? min(V2RoomMessageBatchItem.maximumRequestBytes, limits.maximumRequestBytes) : limits.maximumRequestBytes
        let replyBytes = boundedBatch ? min(V2RoomMessageBatchItem.maximumReplyBytes, limits.maximumReplyBytes) : limits.maximumReplyBytes
        guard accepting, !suspendedHosts.contains(host),
              let descriptor = descriptors[host] else {
            throw V2RoomCallFailure.notAccepted(.unavailable)
        }
        let exchangePermit = try reservedExchange == nil ? budget.acquire(.exchange) : nil
        defer { exchangePermit?.release() }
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
            throw V2RoomCallFailure.notAccepted(.staleActivation)
        }
        let claim: V2RoomSendClaim?
        if let measured = request.measuredSendBytes {
            let cost = try measured.reduce(V2RoomSendCost.zero) { try $0.adding(.init(requests: 1, bytes: $1)) }
            let windowStart = sendTrace.map { _ in ContinuousClock.now }
            defer { if let windowStart { sendTrace?.record("rpc_core_window_admission", from: windowStart) } }
            claim = try await claimWindow(cost, descriptor: descriptor, id: session.grant.sessionID, deadline: deadline)
        } else { claim = nil }
        var windowSettled = false
        defer {
            if claim != nil, !windowSettled, sessions[host]?.grant.sessionID == session.grant.sessionID {
                retireWindowSession(host, descriptor: descriptor)
            }
        }
        guard var live = sessions[host], live.grant.sessionID == session.grant.sessionID,
              live.nextSequence < UInt64.max else {
            throw V2RoomCallFailure.notAccepted(.unavailable)
        }
        live.nextSequence += 1
        sessions[host] = live
        let budget = try remainingBudget(deadline)
        let call = V2ActorAuthenticatedCall(
            serviceID: signer.serviceID, callerIncarnation: callerIncarnation,
            recipient: host, sessionID: live.grant.sessionID, sequence: live.nextSequence,
            attemptID: UUID(), traceID: UUID(), remainingBudget: budget,
            principal: principal, sendClaim: claim, request: request
        )
        if case .policySnapshots = request {
            V2SendPathTrace.current?.mark("policy_rpc_link_" + call.traceID.uuidString)
        }
        let isLocal = (localPort.map { descriptor.identity == $0.identity &&
                                      descriptor.endpointID == $0.endpointID } == true &&
                      live.localCapability != nil)
        // A warm remote send already owns a bounded physical worker. Encode the
        // request and verify its reply there with the captured session, so
        // separate rooms do not serialize their codecs on this Peer.
        let remotePacket: V2ActorSignedPacket?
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
            catch { throw V2RoomCallFailure.notAccepted(.invalidRequest) }
        }
        guard accepting, descriptorGenerations[host] == generation,
              !suspendedHosts.contains(host) else {
            throw V2RoomCallFailure.notAccepted(.staleActivation)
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
                let payload: V2ActorLocalPayload<V2ActorAuthenticatedCall>
                do { payload = try .init(call) }
                catch { throw V2RoomCallFailure.notAccepted(.invalidRequest) }
                guard payload.byteCount > 0, payload.byteCount <= requestBytes else {
                    throw V2RoomCallFailure.notAccepted(.invalidRequest)
                }
                transportReply = try await boundedDispatch(deadline: deadline, request: request,
                                                           host: host, local: isLocal) {
                    .local(try await port.inbound.exchangeLocal(payload, capability: capability,
                        generation: port.generation))
                }
            } else {
                guard let packet = remotePacket else { throw V2RoomCallFailure.notAccepted(.invalidRequest) }
                let endpoint = try V2RoomHostEndpoint.resolve(id: descriptor.endpointID, using: system)
                transportReply = try await boundedDispatch(deadline: deadline, request: request,
                    host: host, local: isLocal) { [self, mac = live.mac] in
                    let reply = try await IMRPCAdmission.$usesMessageWindow.withValue(messageOperation) {
                        try await IMRemoteCall.with(timeout: timeout) {
                            switch request {
                            case .roomCommand(.messaging(.sendOperation)): return try await endpoint.submitMessage(packet)
                            case .recoveryBatch: return try await endpoint.transfer(packet)
                            case .messageBatch:
                                guard let batchReceipts else {
                                    throw V2RoomCallFailure.notAccepted(.invalidRequest)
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
                                            let part = try V2ActorSignedPacket.decodeWire(from: &bytes)
                                            try bytes.imRequireEnd()
                                            let response = try self.verifyReply(.signed(part), for: call, mac: mac, maximumBytes: replyBytes)
                                            guard case .messageBatch(let outcomes) = response, !outcomes.isEmpty else {
                                                throw V2ActorAuthenticationError.invalidRequest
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
                    if case .policySnapshots = request { V2SendPathTrace.current?.mark("policy_rpc_remote_return") }
                    return .signed(reply)
                }
            }
        } catch let failure as ReplyVerificationFailure {
            logSendFailure(failure.underlying, request: request, stage: "reply_verification", local: isLocal,
                           deadline: deadline)
            throw transportFailure(for: request)
        } catch let refusal as IMRPCAdmission.Refusal {
            if refusal.beforeLocalWrite {
                if let claim, var current = sessions[host], current.grant.sessionID == call.sessionID {
                    // Only this completed physical call can undo its own reservation.
                    // A late result after caller timeout cannot reach this catch again.
                    do {
                        try current.sendWindow.undoUnwritten(claim, maximumHoles: limits.replayWindow)
                        sessions[host] = current
                        windowSettled = true
                        prewriteWindowReuses &+= 1
                        serviceWindowWaiters(descriptor, id: call.sessionID)
                    } catch { /* The defer fences an epoch whose lost slots cannot be represented. */ }
                }
                if messageSubmit { unsentMessageSubmits &+= 1 }
                if case .messageBatch(let items) = request { unsentMessageSubmits &+= UInt64(items.count) }
                if case .roomCommand(.messaging(.recoverSendOperation)) = request { unsentMessageRecoveries &+= 1 }
            }
            throw V2RoomCallFailure.notAccepted(refusal.reason == .peerFrame ? .invalidRequest : .overloaded)
        } catch let failure as V2RoomCallFailure {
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
            if underlying as? V2ActorAuthenticationError == .sessionExpired,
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
            let response: V2ActorRPCResponse
            if case .verified(let result) = transportReply {
                response = result
            } else if inlineMessageCodec, transportReply.codecBytes <= Self.maximumInlineMessageCodecBytes {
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
            windowSettled = true
            return response
        }
        catch let failure as V2RoomCallFailure { throw failure }
        catch {
            logSendFailure(error, request: request, stage: "reply_verification", local: isLocal,
                           deadline: deadline)
            throw transportFailure(for: request)
        }
    }

    /// At most one bounded control RPC per authenticated session. Every caller
    /// waiting here already owns one of the finite physical exchange slots.
    private func claimWindow(_ cost: V2RoomSendCost, descriptor: V2RoomClusterHostDescriptor, id: UUID,
                             deadline: ContinuousClock.Instant) async throws -> V2RoomSendClaim {
        let host = descriptor.identity
        guard accepting else { throw V2RoomCallFailure.notAccepted(.retired) }
        guard !Task.isCancelled else { throw V2RoomCallFailure.notAccepted(.cancelled) }
        guard deadline > .now else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
        guard var live = sessions[host], live.grant.sessionID == id else { throw V2RoomCallFailure.notAccepted(.unavailable) }
        guard live.grant.maximumSendClaim.covers(cost) else { throw V2RoomCallFailure.notAccepted(.overloaded) }
        live.lastSend = .now
        scheduleIdleWindowReturn(descriptor, id: id)
        if windowWaiters[id] == nil, try live.sendWindow.available.covers(cost) {
            do {
                let batch = try live.sendWindow.spend(cost)
                let left = try live.sendWindow.available
                sessions[host] = live
                let demand = windowDemand(for: cost)
                if (left.requests <= demand.requests / 4 || left.bytes <= demand.bytes / 4), live.nextControl <= .now {
                    _ = control(descriptor, id: id, demand: demand, idle: false, deadline: deadline)
                }
                return .init(batch: batch, cost: cost)
            } catch {
                retireWindowSession(host, descriptor: descriptor)
                throw V2RoomCallFailure.notAccepted(.unavailable)
            }
        }
        sessions[host] = live
        let entered = ContinuousClock.now
        let until = min(deadline, entered + .milliseconds(25))
        sendWindowWaits &+= 1
        return try await withCheckedThrowingContinuation(isolation: self) { continuation in
            windowWaiters[id, default: .init()].waiters.append(.init(entered: entered, deadline: until, cost: cost, completion: continuation))
            armWindowAlarm(descriptor, id: id, until: until)
            _ = control(descriptor, id: id, demand: windowDemand(for: cost), idle: false, deadline: deadline)
        }
    }

    private func windowDemand(for cost: V2RoomSendCost) -> V2RoomSendCost {
        let items = UInt64(max(1, min(configuration.maximumActivationWaitersPerHost, system.settings.threadPoolSize * 128)))
        return .init(requests: max(items, cost.requests), bytes: max(items * 2048, cost.bytes))
    }

    private func armWindowAlarm(_ descriptor: V2RoomClusterHostDescriptor, id: UUID, until deadline: ContinuousClock.Instant) {
        if let due = windowWaiters[id]?.due, due <= deadline { return }
        windowWaiters[id]?.alarm?.cancel()
        windowWaiters[id]?.due = deadline
        windowWaiters[id]?.alarm = Task {
            do { try await Task.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, windowWaiters[id]?.due == deadline else { return }
            serviceWindowWaiters(descriptor, id: id)
        }
    }

    private func failWindowWaiters(_ id: UUID, reason: V2RoomFailureReason) {
        guard let group = windowWaiters.removeValue(forKey: id) else { return }
        group.alarm?.cancel()
        for waiter in group.waiters { waiter.completion.resume(throwing: V2RoomCallFailure.notAccepted(reason)) }
    }

    /// Spend credit before resuming its owner. A poll without new capacity must
    /// not wake every suspended batch to race for the same unsigned remainder.
    private func serviceWindowWaiters(_ descriptor: V2RoomClusterHostDescriptor, id: UUID) {
        guard var group = windowWaiters.removeValue(forKey: id) else { return }
        let host = descriptor.identity
        guard accepting, var live = sessions[host], live.grant.sessionID == id else {
            group.alarm?.cancel()
            let failure = V2RoomCallFailure.notAccepted(accepting ? .unavailable : .retired)
            for waiter in group.waiters { waiter.completion.resume(throwing: failure) }
            return
        }
        let now = ContinuousClock.now
        var waiting: [WindowWaiter] = [], next: ContinuousClock.Instant?
        var exhausted = false, spent = false
        for var waiter in group.waiters {
            waiter.progress.observe(live.lastWindowControl, since: waiter.entered, until: waiter.deadline)
            if waiter.deadline <= now {
                sendWindowWaitExpired &+= 1
                windowExpiryProgress[waiter.progress.rawValue] &+= 1
                waiter.completion.resume(throwing: V2RoomCallFailure.notAccepted(.overloaded))
            } else if exhausted {
                waiter.completion.resume(throwing: V2RoomCallFailure.notAccepted(.unavailable))
            } else if waiting.isEmpty, (try? live.sendWindow.available.covers(waiter.cost)) == true {
                do {
                    let batch = try live.sendWindow.spend(waiter.cost)
                    spent = true
                    live.lastSend = now
                    waiter.completion.resume(returning: .init(batch: batch, cost: waiter.cost))
                } catch {
                    exhausted = true
                    waiter.completion.resume(throwing: V2RoomCallFailure.notAccepted(.unavailable))
                }
            } else {
                waiting.append(waiter)
                next = min(next ?? waiter.deadline, waiter.deadline)
            }
        }
        sessions[host] = live
        if exhausted {
            group.alarm?.cancel()
            retireWindowSession(host, descriptor: descriptor)
        } else if let next, let head = waiting.first {
            group.waiters = waiting
            if group.due != next { group.alarm?.cancel(); group.alarm = nil; group.due = nil }
            windowWaiters[id] = group
            armWindowAlarm(descriptor, id: id, until: next)
            _ = control(descriptor, id: id, demand: windowDemand(for: head.cost), idle: false,
                        deadline: now + configuration.callTimeout.duration)
        } else {
            group.alarm?.cancel()
            // A grant can be exhausted by queued callers in this turn. Refill at
            // the same low water as a fast-path spend without waiting for the next sender.
            if spent, let left = try? live.sendWindow.available {
                let demand = windowDemand(for: .zero)
                if left.requests <= demand.requests / 4 || left.bytes <= demand.bytes / 4 {
                    _ = control(descriptor, id: id, demand: demand, idle: false, deadline: now + configuration.callTimeout.duration)
                }
            }
        }
    }

    private func control(_ descriptor: V2RoomClusterHostDescriptor, id: UUID, demand: V2RoomSendCost,
                         idle: Bool, deadline: ContinuousClock.Instant) -> Task<Void, Error> {
        if let pending = windowControls[id] { return pending }
        let queuedAt = V2SendPathTrace.enabled ? ContinuousClock.now : nil
        let task = Task<Void, Error> {
            let startedAt = queuedAt.map { _ in ContinuousClock.now }
            defer {
                self.windowControls.removeValue(forKey: id)
                self.serviceWindowWaiters(descriptor, id: id)
                self.finishStopIfIdle()
            }
            guard let current = self.sessions[descriptor.identity], current.grant.sessionID == id else {
                throw V2RoomCallFailure.notAccepted(.unavailable)
            }
            if current.nextControl > .now {
                try await Task.sleep(until: min(deadline, current.nextControl))
            }
            guard .now < deadline, self.accepting else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
            do {
                let now = ContinuousClock.now
                // Coalesced callers may have arrived while this control was waiting
                // to run or sleeping. Count their actual still-live costs only here.
                var target = V2WindowRefillDemand(limit: .init(
                    requests: max(current.grant.maximumSendClaim.requests, UInt64(self.configuration.maximumActivationWaitersPerHost)),
                    bytes: current.grant.maximumSendClaim.bytes), floor: demand)
                var hasWaiter = false
                if let group = self.windowWaiters[id] {
                    for waiter in group.waiters where waiter.deadline > now { target.include(waiter.cost); hasWaiter = true }
                }
                if !demand.covers(target.target) { self.controlsExpandedForWaiters &+= 1 }
                try await self.refreshWindow(descriptor, id: id, demand: target.target, idle: idle && !hasWaiter,
                                             deadline: deadline, queuedAt: queuedAt, startedAt: startedAt)
            } catch V2RoomSendWindowError.exhaustedEpoch {
                if self.sessions[descriptor.identity]?.grant.sessionID == id {
                    self.retireWindowSession(descriptor.identity, descriptor: descriptor)
                }
                throw V2RoomCallFailure.notAccepted(.unavailable)
            }
        }
        windowControls[id] = task
        return task
    }

    private func refreshWindow(_ descriptor: V2RoomClusterHostDescriptor, id: UUID, demand: V2RoomSendCost,
                               idle: Bool, deadline: ContinuousClock.Instant, queuedAt: ContinuousClock.Instant?,
                               startedAt: ContinuousClock.Instant?) async throws {
        let host = descriptor.identity
        guard var live = sessions[host], live.grant.sessionID == id else {
            throw V2RoomCallFailure.notAccepted(.unavailable)
        }
        guard live.nextSequence < UInt64.max else { throw V2RoomSendWindowError.exhaustedEpoch }
        if idle {
            guard let last = live.lastSend, last + .milliseconds(100) <= .now else { return }
            _ = try live.sendWindow.returnIdle(live.sendWindow.available)
        }
        live.nextSequence += 1
        sessions[host] = live
        let call = V2ActorAuthenticatedCall(serviceID: signer.serviceID, callerIncarnation: callerIncarnation,
            recipient: host, sessionID: id, sequence: live.nextSequence, attemptID: UUID(), traceID: UUID(),
            remainingBudget: try remainingBudget(deadline), principal: .service,
            request: .sendWindow(demand: try live.sendWindow.spent.adding(live.sendWindow.returned).adding(demand),
                                 returned: live.sendWindow.returned))
        let reply: TransportReply
        let trace: V2SendPathTrace?
        if let queuedAt, let startedAt, V2SendPathTrace.shouldCollect(operations: [call.attemptID.uuidString]) {
            trace = V2SendPathTrace(operations: [call.attemptID.uuidString], segment: "gateway_window_control")
            trace?.record("control_task_wait", from: queuedAt, to: startedAt)
            trace?.record("control_preparation_and_backoff", from: startedAt)
        } else { trace = nil }
        defer { trace?.finish() }
        var launched = false
        do {
            if let port = localPort, port.identity == host, port.endpointID == descriptor.endpointID, let cap = live.localCapability {
                sessions[host]?.lastWindowControl = .init(started: .now)
                launched = true
                reply = .local(try await port.inbound.exchangeLocal(V2ActorLocalPayload(call), capability: cap, generation: port.generation))
            } else {
                let endpoint = try V2RoomHostEndpoint.resolve(id: descriptor.endpointID, using: system)
                let packet = try signRequest(call, mac: live.mac, maximumBytes: min(4096, limits.maximumRequestBytes))
                sessions[host]?.lastWindowControl = .init(started: .now)
                launched = true
                reply = .signed(try await IMRemoteCall.with(timeout: boundedTimeout(deadline)) {
                    guard let trace else { return try await endpoint.updateSendWindow(packet) }
                    let wire: IMRPCAdmission.WireTrace = { trace.mark($0.rawValue) }
                    return try await IMRPCAdmission.$wireTrace.withValue(wire) { try await endpoint.updateSendWindow(packet) }
                })
            }
            guard case .sendWindow(let cumulative) = try verifyReply(reply, for: call, mac: live.mac,
                maximumBytes: min(4096, limits.maximumReplyBytes)), var current = sessions[host],
                  current.grant.sessionID == id else { throw V2RoomCallFailure.notAccepted(.unavailable) }
            try current.sendWindow.observeGrant(sessionID: id, cumulative: cumulative)
            trace?.mark("control_grant_observed")
            if let began = current.lastWindowControl?.started { trace?.record("control_call_to_verified_grant", from: began) }
            current.lastWindowControl?.ended = .now
            current.lastWindowControl?.verified = true
            current.nextControl = .now + .microseconds(cumulative == live.sendWindow.granted ? 2_000 : 250)
            sessions[host] = current
        } catch {
            // A lost control reply cannot double-grant. Retry with the last
            // observed cumulative total and the same cumulative idle return.
            if sessions[host]?.grant.sessionID == id {
                if launched { sessions[host]?.lastWindowControl?.ended = .now }
                if (error as? V2ActorAuthenticationError).map({ $0 != .overloaded }) == true || error is V2RoomSendWindowError {
                    retireWindowSession(host, descriptor: descriptor)
                } else {
                    sessions[host]?.nextControl = .now + .milliseconds(2)
                }
            }
            throw V2RoomCallFailure.notAccepted(.unavailable)
        }
    }

    private func scheduleIdleWindowReturn(_ descriptor: V2RoomClusterHostDescriptor, id: UUID) {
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
    private func logSendFailure(_ error: any Error, request: V2ActorRPCRequest,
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
        if let authentication = underlying as? V2ActorAuthenticationError {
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
        if let failure = underlying as? V2RoomCallFailure {
            switch failure {
            case .outcomeUnknown: return "outcome_unknown"
            case .notAccepted: return "not_accepted"
            case .rolledBack: return "rolled_back"
            }
        }
        return "other"
    }

    @concurrent private nonisolated func signRequestOffloaded(_ call: V2ActorAuthenticatedCall, mac: V2ActorSessionMAC?,
        maximumBytes: Int) async throws -> V2ActorSignedPacket {
        try signRequest(call, mac: mac, maximumBytes: maximumBytes)
    }
    private nonisolated func signRequest(_ call: V2ActorAuthenticatedCall, mac: V2ActorSessionMAC?,
        maximumBytes: Int) throws -> V2ActorSignedPacket {
        let trace = V2SendPathTrace.current
        trace?.mark("rpc_signing_enter")
        defer { trace?.mark("rpc_signing_return") }
        if let mac { return try mac.seal(call, reply: false, maximumBytes: maximumBytes) }
        return try signer.sign(call, maximumBytes: maximumBytes)
    }

    @concurrent private nonisolated func verifyReplyOffloaded(_ reply: TransportReply,
        for call: V2ActorAuthenticatedCall, mac: V2ActorSessionMAC?, maximumBytes: Int) async throws -> V2ActorRPCResponse {
        try verifyReply(reply, for: call, mac: mac, maximumBytes: maximumBytes)
    }
    private nonisolated func verifyReply(_ reply: TransportReply,
        for call: V2ActorAuthenticatedCall, mac: V2ActorSessionMAC?, maximumBytes: Int) throws -> V2ActorRPCResponse {
        let trace = V2SendPathTrace.current
        trace?.mark("rpc_reply_verification_enter")
        defer { trace?.mark("rpc_reply_verification_return") }
        switch reply {
        case .verified(let response): return response
        case .signed(let packet):
            if let mac {
                let reply = try mac.open(packet, as: V2ActorAuthenticatedReply.self, reply: true, maximumBytes: maximumBytes)
                return try trust.verifyReplyBinding(reply, for: call)
            }
            return try trust.verifyReply(packet, for: call, maximumBytes: maximumBytes)
        case .local(let payload):
            guard let port = localPort else { throw V2ActorAuthenticationError.wrongRecipient }
            return try trust.verifyLocalReply(payload, for: call, from: port.identity, maximumBytes: maximumBytes)
        }
    }

    private func transportFailure(for request: V2ActorRPCRequest) -> V2RoomCallFailure {
        return .outcomeUnknown
    }

    private func boundedDispatch(
        deadline: ContinuousClock.Instant, request: V2ActorRPCRequest,
        host: V2ActorHostIdentity, local: Bool = false,
        operation: @escaping @Sendable () async throws -> TransportReply
    ) async throws -> TransportReply {
        let sendTrace: V2SendPathTrace?
        let tracePrefix: String
        switch request {
        case .roomCommand(.messaging(.sendOperation)):
            if local { localSendDispatches &+= 1 } else { remoteSendDispatches &+= 1 }
            sendTrace = V2SendPathTrace.current; tracePrefix = "rpc"
        case .messageBatch(let items):
            remoteSendDispatches &+= 1
            remoteMessageBatches &+= 1
            remoteBatchedMessages &+= UInt64(items.count)
            sendTrace = V2SendPathTrace.current; tracePrefix = "rpc"
        case .policySnapshots:
            sendTrace = V2SendPathTrace.current; tracePrefix = "policy_rpc"
        default:
            sendTrace = nil; tracePrefix = "rpc"
        }
        defer { sendTrace?.mark("\(tracePrefix)_waiter_resumed") }
        guard accepting, ContinuousClock.now < deadline else {
            throw V2RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        guard !Task.isCancelled else { throw V2RoomCallFailure.notAccepted(.cancelled) }
        let dispatchPermit = try budget.acquire(.transport)
        let recoveryBatch: Bool
        switch request { case .recoveryBatch: recoveryBatch = true; default: recoveryBatch = false }
        // Maintenance has its own per-host quota. The outer actual-dispatch
        // limit still bounds total transport work, including timed-out callers.

        if recoveryBatch {
            guard activeRecoveryBatches < 4 else {
                batchRejectedGlobal = Self.increment(batchRejectedGlobal)
                throw V2RoomCallFailure.notAccepted(.overloaded)
            }
            guard recoveryBatchesByHost[host.hostID, default: 0] < 2 else {
                batchRejectedPeer = Self.increment(batchRejectedPeer)
                throw V2RoomCallFailure.notAccepted(.overloaded)
            }
        }
        let recoveryPermit = recoveryBatch ? try budget.acquire(.recovery) : nil
        let id = UUID()
        let failure = transportFailure(for: request)
        let completion = V2RoomRPCCompletion<TransportReply>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TransportReply, any Error>) in
                if Task.isCancelled || ContinuousClock.now >= deadline {
                    continuation.resume(throwing: V2RoomCallFailure.notAccepted(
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
                Task.detached { [self] in
                    sendTrace?.mark("\(tracePrefix)_dispatch_task_enter")
                    let result: Result<TransportReply, any Error>
                    do { result = .success(try await V2SendPathTrace.$current.withValue(sendTrace) { try await operation() }) }
                    catch { result = .failure(error) }
                    sendTrace?.mark("\(tracePrefix)_dispatch_settle")
                    completion.finishPhysical(with: result)
                    timer.cancel()
                    await completeDispatch(id: id)
                }
            }
        } onCancel: {
            if completion.cancelCaller(with: failure) {
                Task { await self.recordDispatchTimeout(recoveryBatch: recoveryBatch,
                    cancelled: true) }
            }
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
    private func recoveryBatchSession(for descriptor: V2RoomClusterHostDescriptor,
                                      deadline: ContinuousClock.Instant,
                                      request: V2ActorRPCRequest) async throws -> Session {
        let id = UUID()
        startRecoveryStage(.sessionCallerWait, id: id, items: Self.batchItemCount(request))
        defer { finishRecoveryStage(.sessionCallerWait, id: id) }
        return try await session(for: descriptor, deadline: deadline)
    }

    private static func batchItemCount(_ request: V2ActorRPCRequest) -> Int {
        if case .recoveryBatch(let items) = request { return items.count }
        return 0
    }

    private static func increment(_ value: UInt64, by amount: UInt64 = 1) -> UInt64 {
        let result = value.addingReportingOverflow(amount)
        return result.overflow ? .max : result.partialValue
    }

    private func startRecoveryStage(_ stage: V2RoomTransportRecoveryStage, id: UUID, items: Int) {
        var state = recoveryStageStates[stage] ?? .init()
        state.starts[id] = .now
        state.started = Self.increment(state.started)
        state.itemsStarted = Self.increment(state.itemsStarted, by: UInt64(items))
        recoveryStageStates[stage] = state
    }

    private func finishRecoveryStage(_ stage: V2RoomTransportRecoveryStage, id: UUID) {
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

    private func recoveryStageSnapshots() -> [V2RoomTransportRecoveryStage: V2RoomTransportRecoveryStageSnapshot] {
        let now = ContinuousClock.now
        return Dictionary(uniqueKeysWithValues: V2RoomTransportRecoveryStage.allCases.map { stage in
            let state = recoveryStageStates[stage] ?? .init()
            return (stage, .init(active: state.starts.count, started: state.started, completed: state.completed,
                totalMilliseconds: state.totalMilliseconds, maxMilliseconds: state.maxMilliseconds,
                oldestMilliseconds: state.starts.values.min().map { Self.milliseconds($0.duration(to: now)) } ?? 0,
                itemsStarted: state.itemsStarted))
        })
    }

    private func session(for descriptor: V2RoomClusterHostDescriptor,
                         deadline: ContinuousClock.Instant) async throws -> Session {
        guard ContinuousClock.now < deadline else {
            throw V2RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        guard !Task.isCancelled else { throw V2RoomCallFailure.notAccepted(.cancelled) }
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
                throw V2RoomCallFailure.notAccepted(.overloaded)
            }
            let handshakePermit = try budget.acquire(.transport)
            handshakeID = UUID()
            let task = Task { [weak self] () throws -> Session in
                guard let self else { throw V2RoomCallFailure.notAccepted(.retired) }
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
                    continuation.resume(throwing: V2RoomCallFailure.notAccepted(.cancelled))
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

    private func openSession(_ descriptor: V2RoomClusterHostDescriptor,
                             deadline: ContinuousClock.Instant) async throws -> Session {
        let local = localPort.map { descriptor.identity == $0.identity && descriptor.endpointID == $0.endpointID } == true
        let agreement: Curve25519.KeyAgreement.PrivateKey? = local ? nil : .init()
        let hello = V2ActorSessionHello(
            serviceID: signer.serviceID, callerIncarnation: callerIncarnation,
            recipient: descriptor.identity, handshakeID: UUID(), agreementKey: agreement?.publicKey.rawRepresentation
        )
        let packet = try signer.sign(hello, maximumBytes: min(16_384, limits.maximumRequestBytes))
        var last: (any Error)?
        for attempt in 0..<configuration.maximumSessionOpenAttempts {
            guard !Task.isCancelled else { throw V2RoomCallFailure.notAccepted(.retired) }
            guard ContinuousClock.now < deadline else { break }
            let callStarted = ContinuousClock.now
            do {
                let reply: V2ActorSignedPacket
                let capability: V2ActorLocalCapability?
                if let port = localPort, descriptor.identity == port.identity,
                   descriptor.endpointID == port.endpointID {
                    (reply, capability) = try await port.inbound.openLocalSession(
                        packet, generation: port.generation)
                } else {
                    let endpoint = try V2RoomHostEndpoint.resolve(id: descriptor.endpointID, using: system)
                    reply = try await IMRemoteCall.with(timeout: boundedTimeout(deadline)) {
                        try await endpoint.openSession(packet)
                    }
                    capability = nil
                }
                let grant = try trust.verifySessionGrant(reply, for: hello,
                                                         maximumBytes: limits.maximumReplyBytes)
                guard grant.remainingLifetime.rawValue > 100 else {
                    throw V2ActorAuthenticationError.sessionExpired
                }
                let expires = callStarted + grant.remainingLifetime.duration - .milliseconds(100)
                let permit = try budget.acquire(.session, expiresAt: expires)
                let mac = try agreement.map { try V2ActorSessionMAC(privateKey: $0, peerKey: grant.agreementKey ?? Data(),
                    transcript: V2ActorProtobuf.encode(hello), sessionID: grant.sessionID, client: signer.serviceID,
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
        throw last ?? V2RoomCallFailure.notAccepted(.unavailable)
    }

    private func remainingBudget(_ deadline: ContinuousClock.Instant) throws -> V2ActorMilliseconds {
        let remaining = ContinuousClock.now.duration(to: deadline)
        let components = remaining.components
        let milliseconds = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        guard milliseconds > 0 else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
        return try .init(min(milliseconds, configuration.callTimeout.rawValue))
    }

    private func boundedTimeout(_ deadline: ContinuousClock.Instant) -> Duration {
        max(.milliseconds(1), min(ContinuousClock.now.duration(to: deadline), configuration.callTimeout.duration))
    }

    private func hasRetiredWork(_ host: V2ActorHostIdentity) -> Bool {
        activeExchangesByHost[host, default: 0] > 0 || handshakes[host] != nil ||
            dispatchedCalls.values.contains(where: { $0.host == host })
    }

    /// 发现组件的所有者只有在旧 IMNode 的原生或远程调用、
    /// 握手及预留授权均已结算后，才可将其标记为下线。
    public func retiredIdentityIsDrained(_ host: V2ActorHostIdentity) -> Bool {
        return descriptors[host] == nil && !hasRetiredWork(host)
    }

    /// Close new admission immediately, then report whether actual old work drained.
    /// Exact existing grants may still settle; signed advertisements can reopen admission.
    func directorySuspended(_ host: V2ActorHostIdentity) -> Bool { suspendedHosts.contains(host) }

    public func suspendUnreachableHost(_ host: V2ActorHostIdentity) -> Bool {
        guard descriptors[host] != nil else { return false }
        // Close admission first: repeated recovery calls must not prevent the
        // Discovery owner from ever observing an actually drained old node.
        suspendedHosts.insert(host)
        rejectPendingMessageBatch(on: host, reason: .unavailable)
        guard !hasRetiredWork(host) else { return false }
        sessions.removeValue(forKey: host)
        return true
    }

    private func pruneRetiredDescriptor(_ host: V2ActorHostIdentity) {
        guard retiredDescriptors[host] != nil, !hasRetiredWork(host) else { return }
        retiredDescriptors.removeValue(forKey: host)
        suspendedHosts.remove(host)
        sessions.removeValue(forKey: host)
        descriptorGenerations.removeValue(forKey: host)

    }

    private func finishHandshake(host: V2ActorHostIdentity, id: UUID,
                                 generation: UInt64, result: Result<Session, any Error>) {
        guard handshakeIDs[host] == id else { return }
        handshakes.removeValue(forKey: host)
        handshakeIDs.removeValue(forKey: host)
        let waiters = handshakeWaiters.removeValue(forKey: host) ?? [:]
        handshakeWaiterCount -= waiters.count
        let delivered: Result<Session, any Error>
        if !accepting || descriptorGenerations[host] != generation {
            delivered = .failure(V2RoomCallFailure.notAccepted(.retired))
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

    private func removeHandshakeWaiter(host: V2ActorHostIdentity, id: UUID,
                                       waiterID: UUID, reason: V2RoomFailureReason) {
        guard handshakeIDs[host] == id,
              let waiter = handshakeWaiters[host]?.removeValue(forKey: waiterID) else { return }
        handshakeWaiterCount -= 1
        if handshakeWaiters[host]?.isEmpty == true { handshakeWaiters.removeValue(forKey: host) }
        waiter.timer.cancel()
        waiter.continuation.resume(throwing: V2RoomCallFailure.notAccepted(reason))
    }

    private func failHandshakeWaiters(host: V2ActorHostIdentity, reason: V2RoomFailureReason) {
        let waiters = handshakeWaiters.removeValue(forKey: host) ?? [:]
        handshakeWaiterCount -= waiters.count
        for waiter in waiters.values {
            waiter.timer.cancel()
            waiter.continuation.resume(throwing: V2RoomCallFailure.notAccepted(reason))
        }
    }

    private func advanceDescriptorGeneration(_ host: V2ActorHostIdentity) {
        precondition(nextDescriptorGeneration < UInt64.max)
        nextDescriptorGeneration += 1
        descriptorGenerations[host] = nextDescriptorGeneration
    }

    private struct Session: Sendable {
        let grant: V2ActorSessionGrant
        let mac: V2ActorSessionMAC?
        let expires: ContinuousClock.Instant
        var nextSequence: UInt64
        var sendWindow: V2GatewayCoreSendWindow
        var lastSend: ContinuousClock.Instant?
        var nextControl = ContinuousClock.now
        var lastWindowControl: V2WindowControlSample?
        let localCapability: V2ActorLocalCapability?
        let permit: V2RoomClusterBudget.Permit
    }

    private struct ReplyVerificationFailure: Error {
        let underlying: any Error
    }

    private enum TransportReply: Sendable {
        case verified(V2ActorRPCResponse)
        case signed(V2ActorSignedPacket)
        case local(V2ActorLocalPayload<V2ActorAuthenticatedReply>)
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
        let host: V2ActorHostIdentity
        let completion: V2RoomRPCCompletion<TransportReply>
        let timer: Scheduled<Void>
        let permit: V2RoomClusterBudget.Permit
        let recoveryPermit: V2RoomClusterBudget.Permit?
        let recoveryBatch: Bool
    }
}

private extension V2RoomClientPrincipal {
    var actorPrincipal: V2ActorCallPrincipal {
        switch self {
        case .user(let id): .user(id)
        case .service: .service
        }
    }
}
