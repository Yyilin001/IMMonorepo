import Foundation
import Synchronization
import NIOCore
import IMActorWire

/// Message operations use bounded credit admission. Its local refusal has no wire encoding.
package enum IMRPCAdmission {
    package struct Refusal: Error, Equatable {
        package let reason: IMRPCRejection
        package let beforeLocalWrite: Bool
        package init(beforeWrite reason: IMRPCRejection) { self.reason = reason; beforeLocalWrite = true }
        fileprivate init(receiver reason: IMRPCRejection) { self.reason = reason; beforeLocalWrite = false }
    }
    package enum WireStage: String, Sendable {
        case requestQueued = "rpc_wire_request_queued"
        case eventLoopEntered = "rpc_wire_event_loop_entered"
        case frameEnqueued = "rpc_wire_frame_enqueued"
        case frameWritten = "rpc_wire_frame_written"
        case firstPartReceived = "rpc_wire_first_part_received"
        case terminalReceived = "rpc_wire_terminal_received"
    }
    package typealias WireTrace = @Sendable (WireStage) -> Void
    @TaskLocal package static var usesMessageWindow = false
    package final class InboundTiming: Sendable {
        package struct Stages: Sendable {
            package var envelopeChecked: ContinuousClock.Instant?
            package var invoking: ContinuousClock.Instant?
            package var argumentStart: ContinuousClock.Instant?
            package var argumentEnd: ContinuousClock.Instant?
        }
        package let stages = Mutex(Stages())
        package let onMessageWorkers: Bool
        init(frameDecoded: ContinuousClock.Instant, taskStarted: ContinuousClock.Instant, onMessageWorkers: Bool) {
            self.onMessageWorkers = onMessageWorkers
            self.frameDecoded = frameDecoded; self.taskStarted = taskStarted
        }
        package let frameDecoded: ContinuousClock.Instant
        package let taskStarted: ContinuousClock.Instant
    }
    @TaskLocal package static var inboundTiming: InboundTiming?
    @TaskLocal package static var wireTrace: WireTrace?
}

private final class IMCancellation: Sendable {
    private struct State { var cancelled = false; var id: UInt64? }
    private let state = Mutex(State())
    var isCancelled: Bool { state.withLock { $0.cancelled } }
    func install(_ id: UInt64) -> Bool { state.withLock { $0.id = id; return $0.cancelled } }
    func cancel() -> UInt64? { state.withLock { $0.cancelled = true; return $0.id } }
}

/// @unchecked is restricted to NIO's handler boundary: every mutable field below
/// is EventLoop-confined, except remoteState which uses a Mutex for pool queries.
final class IMConnection: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = IMFrame
    let id = UUID()
    let channel: any Channel
    let expected: IMEndpoint?
    let ready: EventLoopPromise<Void>
    private let transport: IMTransport
    private var lane: IMTrafficClass?
    private var context: ChannelHandlerContext?
    private var remote: IMNode?
    private let remoteState = Mutex<IMNode?>(nil)
    var remoteSnapshot: IMNode? { remoteState.withLock { $0 } }
    private var authenticated = false
    private var closed = false
    private var draining = false
    private var nextID: UInt64 = 1
    private var lastIncomingID: UInt64 = 0
    private var sendCredits = 0
    private var sendBytes = 0
    private var maximumSendCredits = 0
    private var maximumSendBytes = 0
    private var peerMaximumFrame = 0
    private var executing: [UInt64: Task<Void, Never>] = [:]
    private var executionTimers: [UInt64: Scheduled<Void>] = [:]
    private struct PartBudget {
        var count = IMReplyParts.maximumCount
        var bytes = IMReplyParts.maximumBytes

        mutating func consume(_ size: Int) -> Bool {
            guard size > 0, count > 0, size <= bytes else { return false }
            count -= 1
            bytes -= size
            return true
        }
    }
    private var sendingParts: [UInt64: PartBudget] = [:]
    private var executingBytes = 0
    private let replyChannel = IMReplyChannelState()
    private let replyExecutor: IMReplyParts.LoopExecutor
    private var replyStalledSince: NIODeadline?
    private var writingBytes = 0
    private struct Pending {
        let continuation: CheckedContinuation<IMTransportReply, any Error>
        let deadline: NIODeadline
        let messageAdmission: Bool
        let receivePart: (@Sendable (ByteBuffer) -> Bool)?
        let wireTrace: IMRPCAdmission.WireTrace?
        var parts = PartBudget()
    }
    private struct OutboundCall: Sendable {
        let frame: IMFrame
        let expectedNode: IMNode?
        let deadline: ContinuousClock.Instant
        let cancellation: IMCancellation
        let messageAdmission: Bool
        let receivePart: (@Sendable (ByteBuffer) -> Bool)?
        let wireTrace: IMRPCAdmission.WireTrace?
        let result: CheckedContinuation<IMTransportReply, any Error>
        var bytes: Int { frame.body.readableBytes + IMFrame.headerBytes }
    }
    private struct CreditWaiter {
        let call: OutboundCall
        let expires: NIODeadline
        let timer: Scheduled<Void>
    }
    private var creditWaiters: [ObjectIdentifier: CreditWaiter] = [:]
    private var creditOrder = CircularBuffer<IMCancellation>()
    private var creditWaitBytes = 0
    // Leave a fraction of this shared lane available for dependency and delivery RPCs.
    private var messageCreditReserve: Int { lane == .rpc ? maximumSendCredits / 8 : 0 }
    private var pending: [UInt64: Pending] = [:]
    private var deadlines = DeadlineHeap()
    private var deadlineTimer: Scheduled<Void>?
    private var deadlineAt: NIODeadline?
    private var handshakeTimer: Scheduled<Void>?
    private var heartbeat: RepeatedTask?
    private var lastRead = NIODeadline.now()
    private var flushScheduled = false
    private var flushFrames = 0
    private var flushBytes = 0

    init(transport: IMTransport, channel: any Channel, expected: IMEndpoint?, lane: IMTrafficClass?) {
        self.replyExecutor = .init(channel.eventLoop)
        self.transport = transport; self.channel = channel; self.expected = expected; self.lane = lane
        self.ready = channel.eventLoop.makePromise(of: Void.self)
    }
    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func channelActive(context: ChannelHandlerContext) {
        handshakeTimer = context.eventLoop.scheduleTask(in: transport.configuration.handshakeTimeout) { [self] in
            fail(IMActorError.deadlineExceeded)
        }
        if let lane { do { try sendHello(lane) } catch { fail(error) } }
        context.fireChannelActive()
    }
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if !closed {
            let writable = context.channel.isWritable
            replyChannel.setWritable(writable)
            replyStalledSince = writable ? nil : (replyStalledSince ?? .now())
        }
        context.fireChannelWritabilityChanged()
    }

    private func sendHello(_ lane: IMTrafficClass) throws {
        var bytes = ByteBuffer()
        try transport.configuration.node.encodeWire(into: &bytes)
        bytes.writeBytes(transport.configuration.protocolDigest)
        bytes.writeInteger(lane.rawValue)
        bytes.writeInteger(UInt32(transport.configuration.maximumCallsPerConnection))
        bytes.writeInteger(UInt32(transport.configuration.maximumBytesPerConnection))
        bytes.writeInteger(UInt32(transport.configuration.maximumFrameBytes))
        try write(.init(kind: .hello, body: bytes), immediate: true)
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        lastRead = .now()
        let frame = unwrapInboundIn(data)
        do {
            if !authenticated { try acceptHello(frame); return }
            guard let remote else { throw IMActorError.malformed }
            switch frame.kind {
            case .hello: throw IMActorError.malformed
            case .request, .lookup, .streamingRequest: try acceptRequest(frame, remote: remote)
            case .responsePart:
                guard lane == .message else { throw IMActorError.malformed }
                if var call = pending[frame.callID] {
                    guard let receive = call.receivePart, call.parts.consume(frame.body.readableBytes) else {
                        throw IMActorError.malformed
                    }
                    if call.parts.count == IMReplyParts.maximumCount - 1 { call.wireTrace?(.firstPartReceived) }
                    guard receive(frame.body) else { throw IMActorError.malformed }
                    pending[frame.callID] = call
                }
            case .response, .failure:
                if let call = pending.removeValue(forKey: frame.callID) {
                    call.wireTrace?(.terminalReceived)
                    call.continuation.resume(returning: .init(body: frame.body, isFailure: frame.kind == .failure))
                    scheduleDeadline()
                } // Unknown/late replies cannot re-create an entry or complete it twice.
            case .refused:
                guard frame.body.readableBytes == 0 else { throw IMActorError.malformed }
                if let call = pending.removeValue(forKey: frame.callID) {
                    transport.recordRejection(.peerAdmissionRefusal, lane: lane)
                    if call.messageAdmission {
                        call.continuation.resume(throwing: IMRPCAdmission.Refusal(receiver: .receiverAdmission))
                    } else {
                        call.continuation.resume(throwing: IMActorError.overloaded)
                    }
                    scheduleDeadline()
                }
            case .cancel: executing[frame.callID]?.cancel()
            case .credit:
                var body = frame.body
                let count = Int(try body.imRead(UInt32.self)), bytes = Int(try body.imRead(UInt32.self))
                try body.imRequireEnd()
                guard count <= maximumSendCredits - sendCredits, bytes <= maximumSendBytes - sendBytes else { throw IMActorError.malformed }
                sendCredits += count; sendBytes += bytes
                if !creditWaiters.isEmpty { dispatchCreditWaiters() }
            case .ping: try write(.init(kind: .pong, callID: frame.callID), immediate: true)
            case .pong: break
            case .drain: draining = true; failCreditWaiters(IMActorError.shuttingDown)
            case .retired:
                guard frame.actorID > 0 else { throw IMActorError.malformed }
                transport.referenceRetired(.init(node: remote, localID: frame.actorID))
            }
        } catch { fail(error) }
    }
    private func acceptHello(_ frame: IMFrame) throws {
        guard frame.kind == .hello, frame.callID == 0 else { throw IMActorError.incompatibleProtocol }
        var bytes = frame.body
        let node = try IMNode.decodeWire(from: &bytes)
        guard bytes.readBytes(length: 32) == transport.configuration.protocolDigest,
              let peerLane = IMTrafficClass(rawValue: try bytes.imRead(UInt8.self)),
              peerLane != .message || transport.configuration.messageLaneEnabled,
              lane == nil || lane == peerLane,
              expected == nil || expected == node.endpoint,
              node != transport.configuration.node else { throw IMActorError.incompatibleProtocol }
        let calls = Int(try bytes.imRead(UInt32.self)), capacity = Int(try bytes.imRead(UInt32.self))
        let frameLimit = Int(try bytes.imRead(UInt32.self)); try bytes.imRequireEnd()
        guard calls > 0, calls <= 65_536, capacity >= frameLimit,
              capacity <= 1_073_741_824, frameLimit >= 1024, frameLimit <= 33_554_432 else { throw IMActorError.malformed }
        if lane == nil { lane = peerLane; try sendHello(peerLane) }
        remote = node; remoteState.withLock { $0 = node }
        sendCredits = calls; maximumSendCredits = calls
        sendBytes = capacity; maximumSendBytes = capacity; peerMaximumFrame = frameLimit
        authenticated = true; handshakeTimer?.cancel(); handshakeTimer = nil
        ready.succeed(())
        transport.becameReady(self, node: node, lane: peerLane)
        heartbeat = channel.eventLoop.scheduleRepeatedTask(initialDelay: .seconds(5), delay: .seconds(5)) { [weak self] _ in
            guard let self, !self.closed else { return }
            if let since = self.replyStalledSince, self.lane == .message || self.lane == .rpc,
               NIODeadline.now() - since >= .seconds(30) {
                self.fail(IMActorError.deadlineExceeded); return
            }
            if NIODeadline.now() - self.lastRead > .seconds(30) { self.fail(IMActorError.connectionLost); return }
            do { try self.write(.init(kind: .ping), immediate: true) } catch { self.fail(error) }
        }
    }

    func request(_ original: IMFrame, expectedNode: IMNode?, deadline: ContinuousClock.Instant) async throws -> IMTransportReply {
        let cancellation = IMCancellation()
        let messageAdmission = IMRPCAdmission.usesMessageWindow
        let receivePart = IMReplyParts.receive
        let wireTrace = IMRPCAdmission.wireTrace
        var frame = original
        if receivePart != nil {
            guard original.kind == .request else { throw IMActorError.malformed }
            frame.kind = .streamingRequest
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let call = OutboundCall(frame: frame, expectedNode: expectedNode, deadline: deadline,
                    cancellation: cancellation, messageAdmission: messageAdmission,
                    receivePart: receivePart, wireTrace: wireTrace, result: continuation)
                wireTrace?(.requestQueued)
                channel.eventLoop.execute {
                    call.wireTrace?(.eventLoopEntered)
                    self.submit(call, mayWait: true)
                }
            }
        } onCancel: {
            let id = cancellation.cancel()
            self.channel.eventLoop.execute {
                if let id { self.cancel(id, reason: .cancelled) }
                else if let waiter = self.removeCreditWaiter(cancellation) {
                    waiter.call.result.resume(throwing: IMActorError.cancelled)
                }
            }
        }
    }

    private func submit(_ call: OutboundCall, mayWait: Bool) {
        do {
            guard !closed, authenticated, !draining else { throw IMActorError.connectionLost }
            guard call.expectedNode == nil || remote == call.expectedNode else { throw IMActorError.staleIncarnation }
            guard call.receivePart == nil || lane == .message else { throw IMActorError.forbidden }
            let duration = ContinuousClock.now.duration(to: call.deadline)
            let parts = duration.components
            guard duration > .zero, parts.seconds <= 3600 else { throw IMActorError.deadlineExceeded }
            let ms = max(1, parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
            let bytes = call.bytes
            if let reason = requestRejection(bytes: bytes, messageAdmission: call.messageAdmission) {
                if call.messageAdmission {
                    guard !call.cancellation.isCancelled else { throw IMActorError.cancelled }
                    if mayWait, reason == .sendCallCredit || reason == .messageCreditReserve,
                       enqueueForCredit(call, remainingMilliseconds: ms) { return }
                    transport.recordRejection(reason, lane: lane)
                    throw IMRPCAdmission.Refusal(beforeWrite: reason)
                }
                transport.recordRejection(reason, lane: lane)
                throw IMActorError.overloaded
            }
            guard nextID < UInt64.max else { throw IMActorError.shuttingDown }
            let id = nextID; nextID += 1
            guard !call.cancellation.install(id) else { throw IMActorError.cancelled }
            var frame = call.frame; frame.callID = id; frame.budgetMilliseconds = UInt32(ms)
            let expires = NIODeadline.now() + .milliseconds(ms)
            pending[id] = Pending(continuation: call.result, deadline: expires, messageAdmission: call.messageAdmission,
                                  receivePart: call.receivePart, wireTrace: call.wireTrace)
            deadlines.push(.init(id: id, deadline: expires)); sendCredits -= 1; sendBytes -= bytes
            if !mayWait { transport.recordMessageCreditWait(.dispatched) }
            do {
                try write(frame, wireTrace: call.wireTrace)
                scheduleDeadline()
            } catch { fail(error) }
        } catch { call.result.resume(throwing: error) }
    }

    private func requestRejection(bytes: Int, messageAdmission: Bool) -> IMRPCRejection? {
        if bytes > peerMaximumFrame { return .peerFrame }
        if sendCredits == 0 { return .sendCallCredit }
        if sendBytes < bytes { return .sendByteCredit }
        if pending.count >= transport.configuration.maximumCallsPerConnection { return .pendingOnConnection }
        if !channel.isWritable { return .channelWritable }
        if messageAdmission, sendCredits <= messageCreditReserve { return .messageCreditReserve }
        return nil
    }

    private func enqueueForCredit(_ call: OutboundCall, remainingMilliseconds: Int64) -> Bool {
        guard creditWaiters.count < maximumSendCredits, call.bytes <= peerMaximumFrame,
              call.bytes <= maximumSendBytes - creditWaitBytes else { return false }
        let ticket = call.cancellation
        // Keep at most one window of waiters and honor earlier caller deadlines.
        // A short credit stall during a send burst should not cost a client retry.
        let expires = NIODeadline.now() + .milliseconds(min(100, remainingMilliseconds))
        let timer = channel.eventLoop.scheduleTask(deadline: expires) { [self] in
            if let waiter = removeCreditWaiter(ticket) { expireCreditWaiter(waiter) }
        }
        creditWaiters[ObjectIdentifier(ticket)] = .init(call: call, expires: expires, timer: timer)
        creditOrder.append(ticket); creditWaitBytes += call.bytes
        transport.recordMessageCreditWait(.enqueued)
        return true
    }

    private func removeCreditWaiter(_ ticket: IMCancellation) -> CreditWaiter? {
        guard let waiter = creditWaiters.removeValue(forKey: ObjectIdentifier(ticket)) else { return nil }
        waiter.timer.cancel(); creditWaitBytes -= waiter.call.bytes
        while let first = creditOrder.first, creditWaiters[ObjectIdentifier(first)] == nil {
            creditOrder.removeFirst()
        }
        // Cancelled tickets behind the head retain only their identity, never a payload.
        if creditOrder.count > 2 * maximumSendCredits {
            creditOrder = CircularBuffer(creditOrder.filter { creditWaiters[ObjectIdentifier($0)] != nil })
        }
        return waiter
    }

    private func expireCreditWaiter(_ waiter: CreditWaiter) {
        transport.recordMessageCreditWait(.expired)
        transport.recordRejection(.messageCreditWaitTimeout, lane: lane)
        waiter.call.result.resume(throwing: IMRPCAdmission.Refusal(beforeWrite: .messageCreditWaitTimeout))
    }

    private func dispatchCreditWaiters() {
        while sendCredits > messageCreditReserve, let ticket = creditOrder.first,
              let waiter = removeCreditWaiter(ticket) {
            if waiter.expires <= .now() { expireCreditWaiter(waiter) }
            else { submit(waiter.call, mayWait: false) }
        }
    }

    private func failCreditWaiters(_ error: any Error) {
        for waiter in creditWaiters.values {
            waiter.timer.cancel(); waiter.call.result.resume(throwing: error)
        }
        creditWaiters.removeAll(); creditOrder.removeAll(); creditWaitBytes = 0
    }

    private func cancel(_ id: UInt64, reason: IMActorError) {
        guard let call = pending.removeValue(forKey: id) else { return }
        call.continuation.resume(throwing: reason)
        // Credits are returned only by execution settlement, never by caller cancellation.
        do { try write(.init(kind: .cancel, callID: id), immediate: true) } catch { fail(error) }
        scheduleDeadline()
    }
    private func scheduleDeadline() {
        while let first = deadlines.first, pending[first.id] == nil { _ = deadlines.pop() }
        if deadlines.count > pending.count * 2 + 64 {
            deadlines = DeadlineHeap(entries: pending.map { .init(id: $0.key, deadline: $0.value.deadline) })
        }
        let next = deadlines.first?.deadline
        guard next != deadlineAt else { return }
        deadlineTimer?.cancel(); deadlineAt = next
        guard let next else { deadlineTimer = nil; return }
        deadlineTimer = channel.eventLoop.scheduleTask(deadline: next) { [weak self] in
            guard let self else { return }; self.deadlineAt = nil
            while let first = self.deadlines.first, first.deadline <= .now() {
                _ = self.deadlines.pop(); self.cancel(first.id, reason: .deadlineExceeded)
            }
            self.scheduleDeadline()
        }
    }
    private func acceptRequest(_ frame: IMFrame, remote: IMNode) throws {
        guard frame.callID > lastIncomingID, frame.budgetMilliseconds > 0,
              frame.budgetMilliseconds <= 3_600_000 else { throw IMActorError.malformed }
        guard frame.kind != .lookup || lane == .control else { throw IMActorError.forbidden }
        guard frame.kind != .streamingRequest || lane == .message else { throw IMActorError.forbidden }
        lastIncomingID = frame.callID
        let bytes = frame.body.readableBytes + IMFrame.headerBytes
        // Input ownership lasts through actual execution. Encoded replies have
        // independent byte admission before serialization, using their exact size.
        let reservation = bytes
        guard !draining, executing.count < transport.configuration.maximumCallsPerConnection,
              bytes <= transport.configuration.maximumBytesPerConnection - executingBytes,
              transport.acquireExecution(bytes: reservation, lane: lane ?? .rpc) else {
            transport.recordRejection(.receiverAdmission, lane: lane)
            try write(.init(kind: .refused, callID: frame.callID)); try returnCredit(bytes: bytes); return
        }
        executingBytes += bytes
        let partSender: IMReplyParts.Sender?
        if frame.kind == .streamingRequest {
            sendingParts[frame.callID] = PartBudget()
            partSender = .init(executor: replyExecutor) { [self] body, sample in
                try await writePart(body, id: frame.callID, sample: sample)
            }
        } else {
            partSender = nil
        }
        let traceable = partSender != nil || (lane == .control && frame.kind == .request && frame.methodID == transport.configuration.tracedControlMethod)
        let receivedFrameAt: ContinuousClock.Instant? = traceable && transport.configuration.traceInboundDispatch() ? .now : nil
        let executor = partSender != nil && frame.methodID == transport.configuration.inboundStreamingMethod
            ? transport.messageExecutor : nil
        let task = Task(executorPreference: executor) { [self] in
            let reply: IMTransportReply
            do {
                if let partSender {
                    let timing = receivedFrameAt.map { stamp in
                        assert(executor == nil || !channel.eventLoop.inEventLoop)
                        return IMRPCAdmission.InboundTiming(frameDecoded: stamp, taskStarted: .now,
                                                            onMessageWorkers: executor != nil)
                    }
                    reply = try await IMReplyParts.$send.withValue(partSender) {
                        try await IMRPCAdmission.$inboundTiming.withValue(timing) {
                            try await IMReplyChannelState.$current.withValue(replyChannel) {
                                try await transport.receive(remote, .message, frame)
                            }
                        }
                    }
                } else if let stamp = receivedFrameAt {
                    let timing = IMRPCAdmission.InboundTiming(frameDecoded: stamp, taskStarted: .now, onMessageWorkers: false)
                    reply = try await IMRPCAdmission.$inboundTiming.withValue(timing) {
                        try await IMReplyChannelState.$current.withValue(replyChannel) {
                            try await transport.receive(remote, lane ?? .rpc, frame)
                        }
                    }
                } else {
                    reply = try await IMReplyChannelState.$current.withValue(replyChannel) {
                        try await transport.receive(remote, lane ?? .rpc, frame)
                    }
                }
            }
            catch { reply = .failure(error as? IMActorError ?? .remoteFailure) }
            // Execution ownership remains alive even after the channel/caller disappears.
            channel.eventLoop.execute { [self] in
                defer { transport.releaseExecution(bytes: reservation, lane: lane ?? .rpc) }
                executing[frame.callID] = nil; executingBytes -= bytes
                sendingParts.removeValue(forKey: frame.callID)
                executionTimers.removeValue(forKey: frame.callID)?.cancel()
                guard !closed else { return }
                do { try sendReply(reply, id: frame.callID); try returnCredit(bytes: bytes) }
                catch { fail(error) }
            }
        }
        executing[frame.callID] = task
        executionTimers[frame.callID] = channel.eventLoop.scheduleTask(in: .milliseconds(Int64(frame.budgetMilliseconds))) {
            task.cancel()
        }
    }
    private func writePart(_ body: ByteBuffer, id: UInt64, sample: IMReplyParts.Sample?) async throws {
        try Task.checkCancellation()
        let started = sample.map { _ in ContinuousClock.now }
        let reservation = try transport.reserveReply(bytes: body.readableBytes, lane: .message)
        defer { withExtendedLifetime(reservation) {} }
        if channel.eventLoop.inEventLoop {
            try enqueuePart(body, id: id, sample: sample, started: started, inline: true)
        } else {
            try await channel.eventLoop.submit { [self] in
                try enqueuePart(body, id: id, sample: sample, started: started, inline: false)
            }.get()
        }
    }
    private func enqueuePart(_ body: ByteBuffer, id: UInt64, sample: IMReplyParts.Sample?,
                             started: ContinuousClock.Instant?, inline: Bool) throws {
        channel.eventLoop.preconditionInEventLoop()
        if let started { sample?(inline ? "receiver_part_inline_admission" : "receiver_part_submit_to_loop", started, .now) }
        let entered = sample.map { _ in ContinuousClock.now }
        guard !closed, var budget = sendingParts[id], executing[id]?.isCancelled == false else {
            throw IMActorError.cancelled
        }
        guard body.readableBytes + IMFrame.headerBytes <= peerMaximumFrame,
              budget.consume(body.readableBytes) else { throw IMActorError.overloaded }
        let wire: IMRPCAdmission.WireTrace? = sample.map { sample in
            { @Sendable stage in
                if stage == .frameWritten, let entered { sample("receiver_part_loop_to_write_complete", entered, .now) }
            }
        }
        try write(.init(kind: .responsePart, callID: id, body: body), wireTrace: wire)
        sendingParts[id] = budget
        if let entered { sample?("receiver_part_loop_enqueue", entered, .now) }
    }
    private func sendReply(_ reply: IMTransportReply, id: UInt64) throws {
        defer { withExtendedLifetime(reply) {} }
        let kind: IMFrameKind = reply.isFailure ? .failure : .response
        if reply.body.readableBytes + IMFrame.headerBytes > peerMaximumFrame {
            let failure = IMTransportReply.failure(.overloaded)
            try write(.init(kind: .failure, callID: id, body: failure.body)); return
        }
        try write(.init(kind: kind, callID: id, body: reply.body))
    }
    private func returnCredit(bytes: Int) throws {
        var body = ByteBuffer(); body.writeInteger(UInt32(1)); body.writeInteger(UInt32(bytes))
        try write(.init(kind: .credit, body: body))
    }
    private func write(_ frame: IMFrame, immediate: Bool = false, wireTrace: IMRPCAdmission.WireTrace? = nil) throws {
        guard !closed, let context else { throw IMActorError.connectionLost }
        let bytes = try frame.encode(maximumBytes: transport.configuration.maximumFrameBytes)
        // Even replies/control are bounded; a stalled peer cannot accumulate an unbounded writer queue.
        let count = bytes.readableBytes
        guard count <= transport.configuration.maximumBytesPerConnection + 65_536 - writingBytes,
              transport.acquireWrite(bytes: count, lane: lane ?? .control) else { throw IMActorError.overloaded }
        writingBytes += count
        let promise = channel.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenComplete { [self] result in
            writingBytes -= count; transport.releaseWrite(bytes: count, lane: lane ?? .control)
            if case .failure(let error) = result { fail(error) }
            else { wireTrace?(.frameWritten) }
        }
        wireTrace?(.frameEnqueued)
        context.write(NIOAny(bytes), promise: promise)
        flushFrames += 1; flushBytes += bytes.readableBytes
        if immediate || flushFrames >= 32 || flushBytes >= 65_536 { flush(); return }
        if !flushScheduled {
            flushScheduled = true
            context.eventLoop.execute { [weak self] in self?.flush() }
        }
    }
    private func flush() {
        flushScheduled = false; flushFrames = 0; flushBytes = 0
        context?.flush()
    }
    func sendRetirement(_ id: UInt64) {
        channel.eventLoop.execute { [self] in
            guard authenticated, !closed else { return }
            do { try write(.init(kind: .retired, actorID: id), immediate: true) } catch { fail(error) }
        }
    }
    func drain() {
        channel.eventLoop.execute { [self] in
            guard !closed else { return }
            guard authenticated else { fail(IMActorError.shuttingDown); return }
            draining = true
            failCreditWaiters(IMActorError.shuttingDown)
            if authenticated { do { try write(.init(kind: .drain), immediate: true) } catch { fail(error) } }
        }
    }
    func close() { channel.eventLoop.execute { self.fail(IMActorError.connectionLost) } }
    func errorCaught(context: ChannelHandlerContext, error: any Error) { fail(error) }
    func channelInactive(context: ChannelHandlerContext) { finish(IMActorError.connectionLost); context.fireChannelInactive() }
    func handlerRemoved(context: ChannelHandlerContext) { finish(IMActorError.connectionLost); self.context = nil }
    private func fail(_ error: any Error) {
        if !closed { transport.connectionFailed(error) }
        finish(error); channel.close(promise: nil)
    }
    private func finish(_ error: any Error) {
        guard !closed else { return }; closed = true
        replyChannel.close()
        failCreditWaiters(error)
        handshakeTimer?.cancel(); deadlineTimer?.cancel(); heartbeat?.cancel()
        if !authenticated { ready.fail(error) }
        let calls = pending.values; pending.removeAll(); deadlines = DeadlineHeap()
        for call in calls { call.continuation.resume(throwing: error) }
        for task in executing.values { task.cancel() }
        transport.disconnected(self, node: remote)
    }
}

private struct DeadlineHeap {
    struct Entry { let id: UInt64; let deadline: NIODeadline }
    private var values: [Entry] = []
    init(entries: [Entry] = []) { for entry in entries { push(entry) } }
    var first: Entry? { values.first }
    var count: Int { values.count }
    mutating func push(_ entry: Entry) {
        values.append(entry); var i = values.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            guard values[i].deadline < values[parent].deadline else { break }
            values.swapAt(i, parent); i = parent
        }
    }
    @discardableResult mutating func pop() -> Entry? {
        guard !values.isEmpty else { return nil }
        if values.count == 1 { return values.removeLast() }
        let first = values[0]; values[0] = values.removeLast(); var i = 0
        while i * 2 + 1 < values.count {
            var child = i * 2 + 1
            if child + 1 < values.count, values[child + 1].deadline < values[child].deadline { child += 1 }
            guard values[child].deadline < values[i].deadline else { break }
            values.swapAt(i, child); i = child
        }
        return first
    }
}
