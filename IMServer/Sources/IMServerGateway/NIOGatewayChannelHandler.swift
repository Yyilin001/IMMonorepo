import IMServerApplication
import IMServerContracts
import Foundation
import IMCore
import Logging
@preconcurrency import NIOCore
import Synchronization
import IMActorContracts

/// 单条已完成 TLS 解码的 NIO 通道。
///
/// 分帧与准入串行交给 ByteStream；认证后消息发送、同步 FIFO、会话控制 FIFO 分开执行。
/// 同步控制之间保持顺序，慢同步不再占住后续消息和心跳的入口。
public final class NIOGatewayChannelHandler: ChannelInboundHandler {
    public typealias InboundIn = ByteBuffer
    public typealias OutboundOut = ByteBuffer

    private let stream: GatewayByteStream
    private let timeouts: GatewayConnectionTimeouts
    private let transportMetrics: any GatewayTransportMetricsRecorder
    private let foregroundWriteScheduler: NIOForegroundWriteScheduler
    private let now: @Sendable () -> NIODeadline
    private let logger = Logger(label: "im.gateway.transport")
    private var decoder: NIOInboundFrameDecoder
    private var pending: GatewayInboundQueue
    private let maximumControlBytes: Int
    private let maximumControlBatches: Int
    private var sendAccount: GatewaySendAccount?
    private var processing = false
    /// 通道唯一的分帧准入任务；控制执行任务由 ByteStream 持有并回收。
    ///
    /// EOF、超时、吊销以及所有显式关闭路径都会在丢弃排队输入之前先取消它，
    /// 因此对已经消失的客户端不会继续执行数据库或连接池获取。
    private var processingTask: Task<Void, Never>?
    private var attachmentTask: Task<Void, Never>?
    private var revocationTask: Task<Void, Never>?
    private var cleanupStarted = false
    private let drained: GatewayConnectionDrainCompletion?
    private let onDrained: (@Sendable () -> Void)?
    /// 尽力而为的前台推送没有请求承诺，因而可以合并。
    ///
    /// 它们的事件循环切换与有序命令应答分开处理，使一次实时事件突发不会为每个接收者
    /// 各创建一个 Swift 任务与 actor 等待续期。
    private var foregroundWriter: NIOGatewayForegroundWriter?
    private struct PendingResponseWrite {
        let frame: GatewayOutboundFrame
        let promise: EventLoopPromise<Void>
    }
    private var pendingResponseWrite: PendingResponseWrite?
    /// 上一次有界解码批次可能仍在传输解码器中留下后续线路帧。
    ///
    /// 必须先排空它们再处理后续 TCP 分片，才能保持应答先进先出。
    private var needsFrameDrain = false
    private var closed = false
    // `GatewayByteStream` 是 Actor，安装通道回调会跨越异步边界。
    // 撤销关闭回调尚未就绪前，绝不能让认证帧在在线设备注册表中登记。
    private var callbacksReady = false
    private var lastInboundAt: NIODeadline?
    private var decodeChunkReceivedAt: UInt64 = 0
    private var decodeSendPathReceivedAt: ContinuousClock.Instant?
    private var processingCommands: [UInt16] = []
    private var decodeBlockingCommands: [UInt16] = []
    private var idleCheck: Scheduled<Void>?
    private var authenticationDeadline: Scheduled<Void>?
    private var closeReason: GatewayConnectionClosure?

    public convenience init(
        stream: GatewayByteStream,
        maximumQueuedInboundBytes: Int,
        maximumQueuedInboundChunks: Int,
        authenticationTimeoutMilliseconds: Int,
        idleTimeoutMilliseconds: Int,
        transportMetrics: any GatewayTransportMetricsRecorder
    ) throws {
        try self.init(
            stream: stream,
            maximumQueuedInboundBytes: maximumQueuedInboundBytes,
            maximumQueuedInboundChunks: maximumQueuedInboundChunks,
            authenticationTimeoutMilliseconds: authenticationTimeoutMilliseconds,
            idleTimeoutMilliseconds: idleTimeoutMilliseconds,
            transportMetrics: transportMetrics,
            foregroundWriteScheduler: .init(),
            drained: nil,
            onDrained: nil,
            now: { .now() }
        )
    }

    init(
        stream: GatewayByteStream,
        maximumQueuedInboundBytes: Int,
        maximumQueuedInboundChunks: Int,
        authenticationTimeoutMilliseconds: Int,
        idleTimeoutMilliseconds: Int,
        transportMetrics: any GatewayTransportMetricsRecorder,
        foregroundWriteScheduler: NIOForegroundWriteScheduler,
        drained: GatewayConnectionDrainCompletion? = nil,
        onDrained: (@Sendable () -> Void)? = nil,
        now: @escaping @Sendable () -> NIODeadline = { .now() }
    ) throws {
        self.timeouts = try .init(authenticationMilliseconds: authenticationTimeoutMilliseconds,
                                  idleMilliseconds: idleTimeoutMilliseconds)
        guard maximumQueuedInboundBytes >= 2 * Frame.headerLength,
              maximumQueuedInboundChunks >= 2 else { throw TLSGatewayServerError.invalidConfiguration }
        self.stream = stream
        self.maximumControlBytes = maximumQueuedInboundBytes
        self.maximumControlBatches = maximumQueuedInboundChunks
        self.decoder = .init(limits: stream.frameLimits)
        self.pending = .init(
            maximumBytes: maximumQueuedInboundBytes,
            maximumChunks: maximumQueuedInboundChunks
        )
        self.transportMetrics = transportMetrics
        self.foregroundWriteScheduler = foregroundWriteScheduler
        self.now = now
        self.drained = drained
        self.onDrained = onDrained
    }

    public func handlerAdded(context: ChannelHandlerContext) {
        sendAccount = stream.makeSendAccount(on: context.eventLoop)
        lastInboundAt = now()
        transportMetrics.connectionOpened()
        scheduleIdleCheck(context: context)
        scheduleAuthenticationDeadline(context: context)
        let boundContext = context.loopBound
        let boundHandler = NIOLoopBound(self, eventLoop: context.eventLoop)
        let eventLoop = context.eventLoop
        let stream = stream
        let socketGate = RoomSubscriptionSocketGate(eventLoop: eventLoop)
        let diagnosticPeerPort = GatewayCoverageDiagnostics.enabled ? context.channel.remoteAddress?.port : nil
        let foregroundWriter = NIOGatewayForegroundWriter(
            channel: context.channel,
            scheduler: foregroundWriteScheduler,
            metrics: transportMetrics
        )
        self.foregroundWriter = foregroundWriter
        attachmentTask = Task {
            let attached = await stream.attachNIOTransport(deviceRevocationHandler: {
                await withCheckedContinuation { continuation in
                    eventLoop.execute {
                        let handler = boundHandler.value
                        let context = boundContext.value
                        guard !handler.closed else {
                            context.channel.closeFuture.whenComplete { _ in continuation.resume() }
                            return
                        }
                        let closePromise = eventLoop.makePromise(of: Void.self)
                        closePromise.futureResult.whenComplete { _ in
                            continuation.resume()
                        }
                        handler.close(
                            context: context,
                            reason: .deviceRevoked,
                            revokeDevice: false,
                            closePromise: closePromise
                        )
                    }
                }
            }, outboundWriter: { bytes in
                // 等待这次事件循环跳转，防止通道停滞期间高频通知者
                // 排入无界数量的闭包。
                await withCheckedContinuation { continuation in
                    eventLoop.execute {
                        defer { continuation.resume() }
                        let context = boundContext.value
                        guard boundHandler.value.stream.connectionAllowsDispatch(),
                              context.channel.isActive, context.channel.isWritable else { return }
                        var buffer = context.channel.allocator.buffer(capacity: bytes.count)
                        buffer.writeBytes(bytes)
                        context.writeAndFlush(boundHandler.value.wrapOutboundOut(buffer), promise: nil)
                    }
                }
            }, requiredNotificationWriter: { bytes in
                await withCheckedContinuation { continuation in
                    eventLoop.execute {
                        let handler = boundHandler.value
                        let context = boundContext.value
                        guard handler.stream.connectionAllowsDispatch() else {
                            continuation.resume(returning: false)
                            return
                        }
                        guard !handler.closed, context.channel.isActive, context.channel.isWritable else {
                            let reason: GatewayConnectionClosure = context.channel.isActive && !context.channel.isWritable
                                ? .requiredNotificationBackpressure : .requestFailure
                            handler.close(context: context, reason: reason)
                            continuation.resume(returning: false)
                            return
                        }
                        let completion = NIOLoopBound(
                            RequiredNotificationCompletion(continuation), eventLoop: eventLoop)
                        let timeout = eventLoop.scheduleTask(in: .seconds(10)) {
                            if completion.value.finish(false) {
                                boundHandler.value.close(context: boundContext.value, reason: .requiredNotificationWriteTimeout)
                            }
                        }
                        let promise = eventLoop.makePromise(of: Void.self)
                        promise.futureResult.whenComplete { result in
                            timeout.cancel()
                            switch result {
                            case .success:
                                _ = completion.value.finish(true)
                            case .failure:
                                if completion.value.finish(false) {
                                    boundHandler.value.close(context: boundContext.value, reason: .requestFailure)
                                }
                            }
                        }
                        var buffer = context.channel.allocator.buffer(capacity: bytes.count)
                        buffer.writeBytes(bytes)
                        context.writeAndFlush(handler.wrapOutboundOut(buffer), promise: promise)
                    }
                }
            }, scopedNotificationWriter: { write in
                await withCheckedContinuation { continuation in
                    eventLoop.execute {
                        let handler = boundHandler.value, context = boundContext.value
                        // Recovery hints share no retry queue with responses.
                        // A congested channel leaves its scope recovering.
                        let headMetrics = RoomSubscriptionHeadDeliveryMetrics.shared
                        guard !handler.closed, context.channel.isActive else {
                            headMetrics.record(.socketClosed)
                            continuation.resume(returning: false); return
                        }
                        guard context.channel.isWritable else {
                            headMetrics.record(.socketNotWritable)
                            continuation.resume(returning: false); return
                        }
                        guard !handler.processing, !handler.needsFrameDrain,
                              handler.pendingResponseWrite == nil, !foregroundWriter.hasPendingFrames else {
                            headMetrics.record(.socketResponseBusy)
                            continuation.resume(returning: false); return
                        }
                        var buffer = context.channel.allocator.buffer(capacity: write.bytes.count)
                        buffer.writeBytes(write.bytes)
                        let outbound = buffer
                        let promise = eventLoop.makePromise(of: Void.self)
                        promise.futureResult.whenFailure { _ in headMetrics.record(.socketWriteFailed) }
                        let accepted = write.enqueueIfCurrent {
                            boundContext.value.write(boundHandler.value.wrapOutboundOut(outbound), promise: promise)
                        }
                        if accepted { context.flush() }
                        else { promise.succeed(()) } // No write owns this completion when the permit rejects.
                        headMetrics.record(accepted ? .socketEnqueued : .socketPermitRejected)
                        continuation.resume(returning: accepted)
                    }
                }
            }, requiredNotificationClose: {
                await withCheckedContinuation { continuation in
                    eventLoop.execute {
                        let promise = eventLoop.makePromise(of: Void.self)
                        promise.futureResult.whenComplete { _ in continuation.resume() }
                        boundHandler.value.close(context: boundContext.value, reason: .requestFailure,
                            revokeDevice: false, closePromise: promise)
                    }
                }
            }, foregroundWriter: foregroundWriter, authorPresentationWriter: { write in
                await withCheckedContinuation { continuation in
                    eventLoop.execute {
                        let handler = boundHandler.value, context = boundContext.value
                        // The socket owns no optional retry queue. The dispatcher
                        // may retain busy work within its existing budget.
                        guard !handler.closed, context.channel.isActive else {
                            continuation.resume(returning: .discarded); return
                        }
                        guard !handler.processing, !handler.needsFrameDrain,
                              handler.pendingResponseWrite == nil,
                              context.channel.isWritable, !foregroundWriter.hasPendingFrames else {
                            continuation.resume(returning: .temporarilyUnavailable); return
                        }
                        var buffer = context.channel.allocator.buffer(capacity: write.bytes.count)
                        buffer.writeBytes(write.bytes)
                        let outbound = buffer
                        let accepted = write.enqueueIfCurrent {
                            boundContext.value.write(boundHandler.value.wrapOutboundOut(outbound), promise: nil)
                        }
                        if accepted { context.flush() }
                        continuation.resume(returning: accepted ? .enqueued : .discarded)
                    }
                }
            }, roomSubscriptionSocketGate: socketGate, diagnosticPeerPort: diagnosticPeerPort)
            eventLoop.execute {
                let handler = boundHandler.value
                // Attachment has returned and has no remaining async work.
                // EOF already captured the task when an actual join is needed.
                handler.attachmentTask = nil
                guard attached, !handler.closed else { return }
                handler.callbacksReady = true
                handler.processNext(context: boundContext.value)
            }
        }
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        lastInboundAt = now()
        let buffer = unwrapInboundIn(data)
        guard pending.append(buffer,
            observedAt: GatewayHeartbeatDiagnostics.enabled ? NIODeadline.now().uptimeNanoseconds : 0,
            sendPathReceivedAt: Self.timeSendChunks ? .now : nil,
            blockingCommands: SendPathTrace.enabled && processing ? processingCommands : []) else {
            close(context: context, reason: .inboundQueueLimit)
            return
        }
        transportMetrics.observeQueuedInboundBytes(pending.queuedBytes)
        processNext(context: context)
    }

    public func errorCaught(context: ChannelHandlerContext, error: Error) {
        // Preserve ChannelInboundHandler's default propagation. A channel error
        // is not itself an additional close decision or a retry instruction.
        logger.warning("gateway channel error", metadata: gatewayTransportFailureMetadata(error))
        context.fireErrorCaught(error)
    }

    public func channelInactive(context: ChannelHandlerContext) {
        // Check EOF only after accepted complete batches have drained. A peer
        // disconnecting during business work can leave valid queued frames;
        // discarding them is not evidence of a malformed trailing frame.
        if closeReason == nil, !processing, pending.isEmpty, !needsFrameDrain {
            do { try decoder.finish() }
            catch { closeReason = gatewayClosureReason(for: error) }
        }
        closed = true
        stream.invalidateForegroundAuthorization()
        foregroundWriter?.finish()
        foregroundWriter = nil
        idleCheck?.cancel()
        idleCheck = nil
        authenticationDeadline?.cancel()
        authenticationDeadline = nil
        pending.removeAll()
        failPendingResponse(GatewayTransportWriteError.channelClosed)
        processingTask?.cancel()
        attachmentTask?.cancel()
        processing = false
        let stream = stream
        if !cleanupStarted {
            cleanupStarted = true
            let processingTask = processingTask
            let attachmentTask = attachmentTask
            let revocationTask = revocationTask
            let drained = drained
            let onDrained = onDrained
            Task {
                await stream.retireTransportConnection()
                await processingTask?.value
                await attachmentTask?.value
                await revocationTask?.value
                await stream.finishSilently()
                onDrained?()
                drained?.complete()
            }
        }
        let reason = closeReason ?? .peerDisconnected
        transportMetrics.connectionClosed(reason: reason)
        context.fireChannelInactive()
    }

    public func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            foregroundWriter?.resumeAfterWritabilityChange()
            flushPendingResponse(context: context)
            processNext(context: context)
        }
        context.fireChannelWritabilityChanged()
    }

    private static var timeSendChunks: Bool {
        #if VolatileSendBenchmark
        true
        #else
        SendPathTrace.enabled
        #endif
    }

    private func processNext(context: ChannelHandlerContext) {
        guard callbacksReady, !closed, !processing,
              context.channel.isWritable,
              (needsFrameDrain || !pending.isEmpty)
        else { return }
        // Decode bounded batches on the channel loop. Partial TCP reads do
        // not create business tasks or cross the actor boundary.
        var frames: [GatewayInboundFrame] = []
        do {
            repeat {
                let inbound: ByteBuffer
                if needsFrameDrain {
                    needsFrameDrain = false
                    inbound = ByteBuffer()
                } else {
                    guard let next = pending.popFirstObserved() else { return }
                    inbound = next.bytes
                    decodeChunkReceivedAt = next.observedAt
                    decodeSendPathReceivedAt = next.sendPathReceivedAt
                    decodeBlockingCommands = next.blockingCommands
                }
                frames = try decoder.append(inbound)
                needsFrameDrain = frames.count == stream.frameLimits.maximumFramesPerAppend
                    && decoder.hasBufferedBytes
            } while frames.isEmpty && (needsFrameDrain || !pending.isEmpty)
        } catch {
            close(context: context, reason: gatewayClosureReason(for: error))
            return
        }
        guard !frames.isEmpty, let sendAccount else { return }
        for i in frames.indices where frames[i].command == .messageSendOperation || frames[i].command == .messageSendOperationRecover {
            let bytes = frames[i].flags.contains(.compressed) ? stream.frameLimits.maximumMessageSendPayloadBytes : frames[i].payloadCount
            frames[i].sendAdmission = sendAccount.admit(bytes: bytes)
        }
        #if VolatileSendBenchmark
        for index in frames.indices where frames[index].command == .messageSendOperation {
            frames[index].benchmarkReceivedAt = decodeSendPathReceivedAt
        }
        #endif
        if SendPathTrace.enabled {
            for index in frames.indices where frames[index].command == .messageSendOperation {
                let trace = SendPathTrace(operations: [], segment: "gateway")
                if let receivedAt = decodeSendPathReceivedAt {
                    // Last contributing TCP chunk, excluding client/kernel/TLS time.
                    trace.record("gateway_chunk_to_dispatch", from: receivedAt)
                }
                trace.mark("gateway_frame_dispatched")
                for command in decodeBlockingCommands {
                    trace.mark("gateway_queued_behind_command_\(command)")
                }
                frames[index].sendTrace = trace
            }
        }
        if GatewayHeartbeatDiagnostics.enabled, stream.heartbeatDiagnosticsSelected {
            for index in frames.indices where frames[index].command == .heartbeat {
                let probe = GatewayHeartbeatProbe(chunkReceivedAt: decodeChunkReceivedAt)
                probe.mark(.dispatched)
                frames[index].heartbeatProbe = probe
            }
        }
        processing = true
        if SendPathTrace.enabled { processingCommands = Array(Set(frames.map { $0.command.rawValue })) }
        let inboundFrames = frames
        let stream = stream
        let boundHandler = NIOLoopBound(self, eventLoop: context.eventLoop)
        let boundContext = context.loopBound
        let eventLoop = context.eventLoop
        let logger = logger
        let maximumControlBytes = maximumControlBytes
        let maximumControlBatches = maximumControlBatches
        processingTask = Task {
            for frame in inboundFrames { frame.sendTrace?.mark("gateway_frame_task_entered") }
            for frame in inboundFrames { frame.heartbeatProbe?.mark(.taskEntered) }
            let outcome: GatewayProcessingOutcome
            do {
                try Task.checkCancellation()
                let writeResponse: @Sendable (GatewayOutboundFrame) async throws -> Void = { response in
                    try Task.checkCancellation()
                    response.heartbeatProbe?.mark(.writeSubmitted)
                    try await eventLoop.flatSubmit {
                        boundHandler.value.writeFrameWhenWritable(
                            response,
                            context: boundContext.value
                        )
                    }.get()
                }
                try await stream.receiveTransportFrames(inboundFrames,
                    maximumControlBytes: maximumControlBytes, maximumControlBatches: maximumControlBatches,
                    authenticationCompleted: { allowsLargeFrames in
                    await withCheckedContinuation { continuation in
                        eventLoop.execute {
                            let handler = boundHandler.value
                            handler.decoder.setAllowsLargeMessageSendFrames(allowsLargeFrames)
                            handler.authenticationDeadline?.cancel()
                            handler.authenticationDeadline = nil
                            continuation.resume()
                        }
                    }
                }, respond: writeResponse, controlFailed: { error in
                    eventLoop.execute {
                        let handler = boundHandler.value
                        guard !handler.closed else { return }
                        let reason = gatewayClosureReason(for: error)
                        var metadata = gatewayTransportFailureMetadata(error)
                        metadata["closure_reason"] = "\(reason.rawValue)"
                        logger.warning("gateway control processing failed", metadata: metadata)
                        handler.close(context: boundContext.value, reason: reason)
                    }
                })
                try Task.checkCancellation()
                outcome = .success(
                    authenticated: await stream.isAuthenticated()
                )
            } catch {
                // 公开协议规定请求格式错误或无效时关闭连接。
                // 对客户端保持不透明；服务端只记录固定分类和错误类型，
                // 不输出可能包含协议载荷、连接地址或凭据的异常描述。
                let closeReason = gatewayClosureReason(for: error)
                var metadata = gatewayTransportFailureMetadata(error)
                metadata["closure_reason"] = "\(closeReason.rawValue)"
                logger.warning(
                    "gateway request processing failed",
                    metadata: metadata
                )
                outcome = .failure(reason: closeReason)
            }
            eventLoop.execute {
                boundHandler.value.completeProcessing(
                    outcome,
                    context: boundContext.value
                )
            }
        }
    }

    private func completeProcessing(
        _ outcome: GatewayProcessingOutcome,
        context: ChannelHandlerContext
    ) {
        guard !closed else { return }
        processingTask = nil
        processing = false
        switch outcome {
        case .success(let authenticated):
            if authenticated {
                authenticationDeadline?.cancel()
                authenticationDeadline = nil
            }
            processNext(context: context)
        case .failure(let reason):
            close(context: context, reason: reason)
        }
    }

    private func close(
        context: ChannelHandlerContext,
        reason: GatewayConnectionClosure,
        revokeDevice: Bool = true,
        closePromise: EventLoopPromise<Void>? = nil
    ) {
        guard !closed else {
            closePromise?.succeed(())
            return
        }
        closed = true
        stream.invalidateForegroundAuthorization()
        closeReason = reason
        foregroundWriter?.finish()
        foregroundWriter = nil
        idleCheck?.cancel()
        idleCheck = nil
        authenticationDeadline?.cancel()
        authenticationDeadline = nil
        pending.removeAll()
        failPendingResponse(GatewayTransportWriteError.channelClosed)
        processingTask?.cancel()
        processing = false
        if revokeDevice {
            let stream = stream
            revocationTask = Task { await stream.revokeDevice() }
        }
        context.close(promise: closePromise)
    }

    private func writeFrameWhenWritable(
        _ frame: GatewayOutboundFrame,
        context: ChannelHandlerContext
    ) -> EventLoopFuture<Void> {
        frame.heartbeatProbe?.mark(.writeEntered)
        let promise = context.eventLoop.makePromise(of: Void.self)
        if let ticket = frame.sendTicket {
            ticket.readyOnLoop()
            promise.futureResult.whenComplete { _ in ticket.finishOnLoop() }
        }
        if let probe = frame.heartbeatProbe {
            promise.futureResult.whenComplete { result in
                probe.mark(.writeCompleted)
                if case .success = result, frame.header.command == .heartbeatAck { probe.finish(success: true) }
                else { probe.finish(success: false) }
            }
        }
        guard !closed, context.channel.isActive else {
            promise.fail(GatewayTransportWriteError.channelClosed)
            return promise.futureResult
        }
        if context.channel.isWritable {
            write(frame, promise: promise, context: context)
        } else if pendingResponseWrite == nil {
            // 停滞通道只保留一个完整响应；其他并发写入按既有规则失败关闭。
            pendingResponseWrite = .init(frame: frame, promise: promise)
        } else {
            promise.fail(GatewayTransportWriteError.responseAlreadyPending)
        }
        return promise.futureResult
    }

    private func flushPendingResponse(context: ChannelHandlerContext) {
        guard context.channel.isWritable, let pendingResponseWrite else { return }
        self.pendingResponseWrite = nil
        write(
            pendingResponseWrite.frame,
            promise: pendingResponseWrite.promise,
            context: context
        )
    }

    private func write(
        _ frame: GatewayOutboundFrame,
        promise: EventLoopPromise<Void>,
        context: ChannelHandlerContext
    ) {
        let buffer = frame.buffer
        context.writeAndFlush(wrapOutboundOut(buffer), promise: promise)
    }

    private func failPendingResponse(_ error: any Error) {
        let pending = pendingResponseWrite
        pendingResponseWrite = nil
        pending?.promise.fail(error)
    }

    private func scheduleIdleCheck(context: ChannelHandlerContext, after delay: TimeAmount? = nil) {
        let handler = NIOLoopBound(self, eventLoop: context.eventLoop)
        let boundContext = context.loopBound
        idleCheck = context.eventLoop.scheduleTask(in: delay ?? timeouts.idle) {
            handler.value.checkIdle(context: boundContext.value)
        }
    }

    private func scheduleAuthenticationDeadline(context: ChannelHandlerContext) {
        let handler = NIOLoopBound(self, eventLoop: context.eventLoop)
        let boundContext = context.loopBound
        authenticationDeadline = context.eventLoop.scheduleTask(
            in: timeouts.authentication
        ) {
            let handler = handler.value
            guard !handler.closed, handler.authenticationDeadline != nil else { return }
            handler.close(context: boundContext.value, reason: .authenticationTimeout)
        }
    }

    private func checkIdle(context: ChannelHandlerContext) {
        guard !closed, let lastInboundAt else { return }
        let elapsed = now().uptimeNanoseconds - lastInboundAt.uptimeNanoseconds
        let timeout = UInt64(timeouts.idle.nanoseconds)
        if elapsed >= timeout {
            close(context: context, reason: .idleTimeout)
        } else {
            scheduleIdleCheck(context: context, after: .nanoseconds(Int64(timeout - elapsed)))
        }
    }
}

/// 进程级前台写合并器。
///
/// 每个子事件循环各自拥有一条通道：第一个就绪的连接负责调度一次排空，
/// 之后就绪的连接加入同一轮有界处理，而不是各自分配一个 `EventLoop.execute` 闭包。
/// 每轮处理数量设有上限，使实时事件突发时心跳、命令应答与 TLS 处理仍能公平获得事件循环。
final class NIOForegroundWriteScheduler: @unchecked Sendable {
    final class Lane: @unchecked Sendable {
        private struct State {
            var writers = CircularBuffer<NIOGatewayForegroundWriter>(initialCapacity: 64)
            var drainScheduled = false
        }

        private let eventLoop: any EventLoop
        private let maximumWritesPerTurn: Int
        // Only accessed by drain on this lane's EventLoop.
        private var drainBatch: [NIOGatewayForegroundWriter] = []
        private let state = Mutex(State())

        init(eventLoop: any EventLoop, maximumWritesPerTurn: Int) {
            self.eventLoop = eventLoop
            self.maximumWritesPerTurn = maximumWritesPerTurn
        }

        func enqueue(_ writer: NIOGatewayForegroundWriter) {
            let shouldSchedule = state.withLock { state in
                state.writers.append(writer)
                guard !state.drainScheduled else { return false }
                state.drainScheduled = true
                return true
            }
            if shouldSchedule { scheduleDrain() }
        }

        /// 批量入队写者。
        ///
        /// 一次群组发布通常会让同一 EventLoop 上的多个写者同时就绪。
        /// 在单次通道锁内追加整批写者，可避免为每个接收者重复获取跨线程调度器锁，
        /// 同时保持完全相同的写者 FIFO 以及公平、有界的事件循环排空轮次。
        ///
        /// - Parameter writers: 本次要追加的写者列表；为空时直接返回。
        func enqueue(_ writers: [NIOGatewayForegroundWriter]) {
            guard !writers.isEmpty else { return }
            let shouldSchedule = state.withLock { state in
                for writer in writers { state.writers.append(writer) }
                guard !state.drainScheduled else { return false }
                state.drainScheduled = true
                return true
            }
            if shouldSchedule { scheduleDrain() }
        }

        private func scheduleDrain() {
            eventLoop.execute { [self] in drain() }
        }

        private func drain() {
            eventLoop.preconditionInEventLoop()
            precondition(drainBatch.isEmpty)
            drainBatch.reserveCapacity(maximumWritesPerTurn)
            state.withLock { state in
                while drainBatch.count < maximumWritesPerTurn,
                      let writer = state.writers.popFirst() {
                    drainBatch.append(writer)
                }
            }
            for writer in drainBatch { writer.drainOnEventLoop() }
            drainBatch.removeAll(keepingCapacity: true)
            let needsAnotherTurn = state.withLock { state in
                guard state.writers.isEmpty else { return true }
                state.drainScheduled = false
                return false
            }
            if needsAnotherTurn { scheduleDrain() }
        }
    }

    private struct State: Sendable {
        var lanes: [ObjectIdentifier: Lane] = [:]
    }

    private let maximumWritesPerTurn: Int
    private let state = Mutex(State())

    init(maximumWritesPerTurn: Int = 512) {
        precondition(maximumWritesPerTurn > 0)
        self.maximumWritesPerTurn = maximumWritesPerTurn
    }

    func lane(for eventLoop: any EventLoop) -> Lane {
        let identity = ObjectIdentifier(eventLoop)
        return state.withLock { state in
            if let existing = state.lanes[identity] { return existing }
            let created = Lane(
                eventLoop: eventLoop,
                maximumWritesPerTurn: maximumWritesPerTurn
            )
            state.lanes[identity] = created
            return created
        }
    }
}

/// 一个已受生命周期围栏保护、且已完成编码的前台帧，等待被某个连接写者接纳。
///
/// 创建该值本身不会入队任何工作；群组发布方可以收集大量提交，只进入每个 EventLoop 通道一次。
struct NIOGatewayForegroundWriteSubmission: Sendable {
    let writer: NIOGatewayForegroundWriter
    let bytes: ByteBuffer
    let isAuthorizedToWrite: @Sendable () -> Bool
    let enqueueIfCurrent: (@Sendable (@Sendable () -> Void) -> Bool)?

    init(writer: NIOGatewayForegroundWriter, bytes: ByteBuffer,
         isAuthorizedToWrite: @escaping @Sendable () -> Bool = { true },
         enqueueIfCurrent: (@Sendable (@Sendable () -> Void) -> Bool)? = nil) {
        self.writer = writer
        self.bytes = bytes
        self.isAuthorizedToWrite = isAuthorizedToWrite
        self.enqueueIfCurrent = enqueueIfCurrent
    }
}

/// 单个前台连接写者使用的 FIFO。
///
/// 正常运行时它保留每一个有序实时批次。若有界前缀被写满，
/// 则单独保留一个最新的恢复帧：前缀排空后，其更高的水位线会刻意暴露一个游标缺口，
/// 从而驱动持久拉取路径。这样可在不悄悄假设后缀连续的前提下限制内存占用。
struct GatewayForegroundWriteQueue: Sendable {
    struct Entry: Sendable {
        let bytes: ByteBuffer
        let isAuthorizedToWrite: @Sendable () -> Bool
        let enqueueIfCurrent: (@Sendable (@Sendable () -> Void) -> Bool)?
        init(bytes: ByteBuffer, isAuthorizedToWrite: @escaping @Sendable () -> Bool,
             enqueueIfCurrent: (@Sendable (@Sendable () -> Void) -> Bool)? = nil) {
            self.bytes = bytes; self.isAuthorizedToWrite = isAuthorizedToWrite; self.enqueueIfCurrent = enqueueIfCurrent
        }
    }
    enum AppendOutcome: Equatable, Sendable {
        case queued
        case recoveryQueued
        case recoveryReplaced
    }

    struct Drain: Sendable {
        let entries: [Entry]
        let bytes: Int
        var frames: [ByteBuffer] { entries.map(\.bytes) }
    }

    private let maximumQueuedBytes: Int
    private let maximumQueuedFrames: Int
    private var frames: CircularBuffer<Entry>
    private var frameBytes = 0
    private var recoveryFrame: Entry?

    init(maximumQueuedBytes: Int, maximumQueuedFrames: Int) {
        precondition(maximumQueuedBytes > 0 && maximumQueuedFrames > 0)
        self.maximumQueuedBytes = maximumQueuedBytes
        self.maximumQueuedFrames = maximumQueuedFrames
        // Most online connections have no queued foreground frames. Grow on
        // actual demand instead of reserving the maximum prefix on every socket.
        frames = .init(initialCapacity: 1)
    }

    var isEmpty: Bool { frames.isEmpty && recoveryFrame == nil }
    var count: Int { frames.count + (recoveryFrame == nil ? 0 : 1) }
    var queuedBytes: Int { frameBytes + (recoveryFrame?.bytes.readableBytes ?? 0) }

    mutating func append(_ bytes: ByteBuffer,
                         isAuthorizedToWrite: @escaping @Sendable () -> Bool = { true },
                         enqueueIfCurrent: (@Sendable (@Sendable () -> Void) -> Bool)? = nil) -> AppendOutcome {
        let entry = Entry(bytes: bytes, isAuthorizedToWrite: isAuthorizedToWrite, enqueueIfCurrent: enqueueIfCurrent)
        if recoveryFrame != nil {
            recoveryFrame = entry
            return .recoveryReplaced
        }
        if frames.count < maximumQueuedFrames,
           bytes.readableBytes <= maximumQueuedBytes,
           frameBytes <= maximumQueuedBytes - bytes.readableBytes {
            frames.append(entry)
            frameBytes += bytes.readableBytes
            return .queued
        }
        recoveryFrame = entry
        return .recoveryQueued
    }

    mutating func popBatch(
        maximumFrames: Int,
        maximumBytes: Int
    ) -> Drain? {
        precondition(maximumFrames > 0 && maximumBytes > 0)
        guard !isEmpty else { return nil }
        var drained: [Entry] = []
        drained.reserveCapacity(min(maximumFrames, count))
        var drainedBytes = 0
        while drained.count < maximumFrames, let first = frames.first {
            if !drained.isEmpty, drainedBytes + first.bytes.readableBytes > maximumBytes { break }
            _ = frames.removeFirst()
            frameBytes -= first.bytes.readableBytes
            drained.append(first)
            drainedBytes += first.bytes.readableBytes
            if drainedBytes >= maximumBytes { break }
        }
        if frames.isEmpty,
           drained.count < maximumFrames,
           let recoveryFrame,
           drained.isEmpty || drainedBytes + recoveryFrame.bytes.readableBytes <= maximumBytes {
            self.recoveryFrame = nil
            drained.append(recoveryFrame)
            drainedBytes += recoveryFrame.bytes.readableBytes
        }
        guard !drained.isEmpty else { return nil }
        return .init(entries: drained, bytes: drainedBytes)
    }

    mutating func removeAll() {
        frames.removeAll(keepingCapacity: true)
        frameBytes = 0
        recoveryFrame = nil
    }
}

/// 从已认证前台路由到单个 NIO channel 的有界、不挂起桥接。
///
/// 共享的不可变帧在排队期间保持写时复制。一次排空会把若干完整协议帧复制进单个 NIO 缓冲区，
/// 并只执行一次 flush，使解码器可以消费这些合并帧，
/// 同时摊薄事件循环、系统调用与 TLS 记录的开销。
final class NIOGatewayForegroundWriter: @unchecked Sendable {
    var eventLoop: any EventLoop { channel.eventLoop }
    /// Read from the actual EventLoop before optional author bytes are written.
    /// Body drain writes synchronously on that same loop, so an extracted body
    /// batch cannot be overtaken between this check and the optional write.
    var hasPendingFrames: Bool { state.withLock { !$0.queue.isEmpty } }
    private struct LaneBatch {
        let lane: NIOForegroundWriteScheduler.Lane
        var writers: [NIOGatewayForegroundWriter]
    }

    private struct RoomHead: Sendable {
        let permit: GatewayRoomSubscriptionAuthority.Permit
        let encode: @Sendable (UInt64) -> ByteBuffer?
        let enqueueIfCurrent: @Sendable (@Sendable () -> Void) -> Bool
        var pending: UInt64?
    }
    private struct State: Sendable {
        var head: RoomHead?
        var queue: GatewayForegroundWriteQueue
        var scheduled = false
        var waitingForWritability = false
        var finished = false

        init(maximumQueuedBytes: Int, maximumQueuedFrames: Int) {
            queue = .init(
                maximumQueuedBytes: maximumQueuedBytes,
                maximumQueuedFrames: maximumQueuedFrames
            )
        }
    }

    private struct EventLoopDrainScratch {
        var buffer: ByteBuffer?
        var writtenFrames = 0
        var writtenBytes = 0
        var batchBytes = 0
        var lastAppendedIndex = -1

        mutating func append(_ bytes: ByteBuffer, entryIndex: Int, allocator: ByteBufferAllocator) {
            guard lastAppendedIndex != entryIndex else { return }
            lastAppendedIndex = entryIndex
            if writtenFrames == 0 {
                buffer = bytes
            } else {
                if writtenFrames == 1 {
                    var combined = allocator.buffer(capacity: batchBytes)
                    combined.writeImmutableBuffer(buffer!)
                    buffer = combined
                }
                buffer!.writeImmutableBuffer(bytes)
            }
            writtenFrames += 1
            writtenBytes += bytes.readableBytes
        }
    }

    private let state: Mutex<State>
    /// 生产 NIO channel 及其 EventLoop 是线程安全的入口点。
    ///
    /// 所有可变的 channel handler 状态都局限在该 EventLoop 内；
    /// 该引用绝不会被用来就地运行业务工作。
    private let channel: any Channel
    private let schedulerLane: NIOForegroundWriteScheduler.Lane
    private let metrics: (any GatewayTransportMetricsRecorder)?
    private let maximumDrainFrames: Int
    private let maximumDrainBytes: Int
    /// 仅在 `drainOnEventLoop()`（已通过 `preconditionInEventLoop` 校验）内读写。
    private var drainScratch = EventLoopDrainScratch()

    init(
        channel: any Channel,
        scheduler: NIOForegroundWriteScheduler,
        metrics: (any GatewayTransportMetricsRecorder)? = nil,
        maximumQueuedBytes: Int = 256 * 1_024,
        maximumQueuedFrames: Int = 32,
        maximumDrainBytes: Int = 64 * 1_024,
        maximumDrainFrames: Int = 32
    ) {
        precondition(
            maximumQueuedBytes > 0 && maximumQueuedFrames > 0
                && maximumDrainBytes > 0 && maximumDrainFrames > 0
        )
        self.channel = channel
        schedulerLane = scheduler.lane(for: channel.eventLoop)
        self.metrics = metrics
        self.maximumDrainFrames = maximumDrainFrames
        self.maximumDrainBytes = maximumDrainBytes
        state = .init(.init(
            maximumQueuedBytes: maximumQueuedBytes,
            maximumQueuedFrames: maximumQueuedFrames
        ))
    }

    func activateRoomHead(_ permit: GatewayRoomSubscriptionAuthority.Permit,
                          enqueueIfCurrent: @escaping @Sendable (@Sendable () -> Void) -> Bool,
                          encode: @escaping @Sendable (UInt64) -> ByteBuffer?) {
        state.withLock { value in
            guard !value.finished else { return }
            if value.head?.permit != permit { value.head = .init(permit: permit, encode: encode, enqueueIfCurrent: enqueueIfCurrent) }
        }
    }
    /// One coalesced hint for the active foreground scope, separate from the
    /// bounded body FIFO. No encoded bytes or suspended task per head offer.
    func submitRoomHead(_ permit: GatewayRoomSubscriptionAuthority.Permit, highWatermark: UInt64) -> Bool {
        let result = state.withLock { value -> (Bool, Bool) in
            guard !value.finished, value.head?.permit == permit else { return (false, false) }
            value.head!.pending = max(value.head!.pending ?? 0, highWatermark)
            guard !value.scheduled, !value.waitingForWritability else { return (true, false) }
            value.scheduled = true
            return (true, true)
        }
        if result.0 { RoomSubscriptionHeadDeliveryMetrics.shared.record(.headOffered) }
        if result.1 { schedulerLane.enqueue(self) }
        return result.0
    }

    func submit(_ bytes: ByteBuffer) {
        submit(bytes, isAuthorizedToWrite: { true })
    }

    func submit(_ bytes: ByteBuffer,
                isAuthorizedToWrite: @escaping @Sendable () -> Bool,
                enqueueIfCurrent: (@Sendable (@Sendable () -> Void) -> Bool)? = nil) {
        if append(bytes, isAuthorizedToWrite: isAuthorizedToWrite, enqueueIfCurrent: enqueueIfCurrent) { schedulerLane.enqueue(self) }
    }

    /// 接纳一个已准备好的帧，但不立即进入共享通道。
    ///
    /// `submitBatch` 借此把通道锁开销从「每个接收者一次」降为「每个 EventLoop 一次」。
    /// 每连接互斥锁仍然是生命周期、有界队列与 FIFO 的权威。
    ///
    /// - Parameter bytes: 待接纳的已准备帧。
    /// - Returns: 是否需要将本写者加入调度通道。
    private func append(_ bytes: ByteBuffer,
                        isAuthorizedToWrite: @escaping @Sendable () -> Bool,
                        enqueueIfCurrent: (@Sendable (@Sendable () -> Void) -> Bool)? = nil) -> Bool {
        guard isAuthorizedToWrite() else { return false }
        let submission = state.withLock { state -> (
            shouldEnqueue: Bool,
            outcome: GatewayForegroundWriteQueue.AppendOutcome,
            queuedBytes: Int
        )? in
            guard !state.finished else { return nil }
            let outcome = state.queue.append(bytes, isAuthorizedToWrite: isAuthorizedToWrite, enqueueIfCurrent: enqueueIfCurrent)
            guard !state.scheduled, !state.waitingForWritability else {
                return (false, outcome, state.queue.queuedBytes)
            }
            state.scheduled = true
            return (true, outcome, state.queue.queuedBytes)
        }
        guard let submission else { return false }
        metrics?.foregroundFrameSubmitted(
            bytes: bytes.readableBytes,
            recoveryQueued: submission.outcome == .recoveryQueued,
            recoveryReplaced: submission.outcome == .recoveryReplaced,
            queuedBytes: submission.queuedBytes
        )
        return submission.shouldEnqueue
    }

    /// 真实群组广播路径使用的批量对应实现。
    ///
    /// 所有队列接纳都发生在调度之前，因此即使本次调用不再把某写者加入通道，
    /// 一个已被并发调度的写者也能安全地排空已接纳的帧。
    /// 通过对象标识按预先注册的 EventLoop 通道对写者分组，
    /// 无需对进程级调度器做哈希或加锁。
    ///
    /// - Parameter submissions: 本批待提交的写者与帧。
    static func submitBatch(_ submissions: [NIOGatewayForegroundWriteSubmission]) {
        guard !submissions.isEmpty else { return }
        var batches: [ObjectIdentifier: LaneBatch] = [:]
        batches.reserveCapacity(min(submissions.count, 8))
        for submission in submissions {
            let writer = submission.writer
            guard writer.append(submission.bytes,
                                isAuthorizedToWrite: submission.isAuthorizedToWrite,
                                enqueueIfCurrent: submission.enqueueIfCurrent) else { continue }
            let identity = ObjectIdentifier(writer.schedulerLane)
            if batches[identity] == nil {
                batches[identity] = .init(lane: writer.schedulerLane, writers: [])
            }
            batches[identity]!.writers.append(writer)
        }
        for batch in batches.values { batch.lane.enqueue(batch.writers) }
    }

    func finish() {
        state.withLock {
            $0.finished = true
            $0.queue.removeAll()
            $0.head = nil
            $0.scheduled = false
            $0.waitingForWritability = false
        }
    }

    func resumeAfterWritabilityChange() {
        let shouldEnqueue = state.withLock { state in
            guard !state.finished, !state.queue.isEmpty || state.head?.pending != nil else {
                state.waitingForWritability = false
                return false
            }
            state.waitingForWritability = false
            guard !state.scheduled else { return false }
            state.scheduled = true
            return true
        }
        if shouldEnqueue { schedulerLane.enqueue(self) }
    }

    fileprivate func drainOnEventLoop() {
        channel.eventLoop.preconditionInEventLoop()
        guard channel.isActive else {
            finish()
            return
        }
        guard channel.isWritable else {
            state.withLock { state in
                state.scheduled = false
                if !state.finished, !state.queue.isEmpty || state.head?.pending != nil {
                    state.waitingForWritability = true
                }
            }
            metrics?.foregroundWriteDeferredForWritability()
            return
        }
        let result = state.withLock { state -> (GatewayForegroundWriteQueue.Drain?, RoomHead?, Bool) in
            state.scheduled = false
            guard !state.finished else { state.queue.removeAll(); state.head = nil; return (nil, nil, false) }
            let batch = state.queue.popBatch(maximumFrames: maximumDrainFrames, maximumBytes: maximumDrainBytes)
            let reschedule = !state.queue.isEmpty
            if reschedule { state.scheduled = true }
            let head = reschedule ? nil : state.head
            if !reschedule { state.head?.pending = nil }
            return (batch, head, reschedule)
        }
        var writtenFrames = 0
        var writtenBytes = 0
        if let batch = result.0 {
            // Preserve the shared-buffer fast path for a single accepted frame while
            // coalescing multiple accepted frames (including room-fenced broadcasts)
            // into one contiguous NIO write / TLS record.
            drainScratch = .init(batchBytes: batch.bytes)
            for index in batch.entries.indices {
                let entry = batch.entries[index]
                guard entry.isAuthorizedToWrite() else { continue }
                if let permit = entry.enqueueIfCurrent {
                    _ = permit {
                        self.channel.eventLoop.preconditionInEventLoop()
                        self.drainScratch.append(entry.bytes, entryIndex: index, allocator: self.channel.allocator)
                    }
                } else {
                    drainScratch.append(entry.bytes, entryIndex: index, allocator: channel.allocator)
                }
            }
            let finishedScratch = drainScratch
            drainScratch = .init()
            writtenFrames = finishedScratch.writtenFrames
            writtenBytes = finishedScratch.writtenBytes
            if let buffer = finishedScratch.buffer { channel.write(buffer, promise: nil) }
        }
        let wroteHead = result.1.map { drainRoomHead($0) } ?? false
        if writtenFrames > 0 || wroteHead { channel.flush() }
        if writtenFrames > 0 { metrics?.foregroundWriteBatch(frames: writtenFrames, bytes: writtenBytes) }
        if result.2 { schedulerLane.enqueue(self) }
    }

    private func drainRoomHead(_ head: RoomHead) -> Bool {
        guard let highWatermark = head.pending, let gate = head.permit.socketGate else { return false }
        let metrics = RoomSubscriptionHeadDeliveryMetrics.shared
        // A single EventLoop turn covers the check and the actual write. The
        // connection fence is still held around admission, as for body frames.
        if gate.hasSubmittedHead(head.permit, highWatermark: highWatermark) {
            metrics.record(.headAlreadySubmitted)
            return false
        }
        guard let bytes = head.encode(highWatermark) else {
            channel.close(promise: nil)
            return false
        }
        let accepted = head.enqueueIfCurrent {
            self.channel.write(bytes, promise: nil)
            gate.recordSubmittedHead(head.permit, highWatermark: highWatermark)
        }
        metrics.record(accepted ? .headEnqueueAccepted : .headEnqueueRefused)
        metrics.record(accepted ? .socketEnqueued : .socketPermitRejected)
        return accepted
    }
}

/// 局限于事件循环的二维接纳队列。
///
/// `CircularBuffer` 让追加/弹出保持摊还 O(1)，
/// 因此排空一个写满的碎片化连接时，
/// 绝不会在共享事件循环上搬移成千上万个保留的 `Data` 值。
struct GatewayInboundQueue {
    struct Chunk {
        var bytes: ByteBuffer
        let observedAt: UInt64
        let sendPathReceivedAt: ContinuousClock.Instant?
        let blockingCommands: [UInt16]
    }
    private let maximumBytes: Int
    private let maximumChunks: Int
    private var chunks: CircularBuffer<Chunk>
    private(set) var queuedBytes = 0

    init(maximumBytes: Int, maximumChunks: Int) {
        precondition(maximumBytes > 0 && maximumChunks > 0)
        self.maximumBytes = maximumBytes
        self.maximumChunks = maximumChunks
        // Authentication/heartbeats normally drain one chunk at a time. The
        // byte/chunk admission limits remain independent of storage capacity.
        self.chunks = .init(initialCapacity: 1)
    }

    var isEmpty: Bool { chunks.isEmpty }
    var count: Int { chunks.count }

    mutating func append(_ bytes: ByteBuffer, observedAt: UInt64 = 0,
                         sendPathReceivedAt: ContinuousClock.Instant? = nil,
                         blockingCommands: [UInt16] = []) -> Bool {
        guard chunks.count < maximumChunks,
              bytes.readableBytes <= maximumBytes,
              queuedBytes <= maximumBytes - bytes.readableBytes
        else { return false }
        var bytes = bytes
        if bytes.storageCapacity > max(16_384, bytes.readableBytes * 4) {
            var owned = ByteBufferAllocator().buffer(capacity: bytes.readableBytes)
            owned.writeBuffer(&bytes)
            bytes = owned
        }
        chunks.append(.init(bytes: bytes, observedAt: observedAt, sendPathReceivedAt: sendPathReceivedAt,
            blockingCommands: blockingCommands))
        queuedBytes += bytes.readableBytes
        return true
    }

    mutating func popFirst() -> ByteBuffer? {
        popFirstObserved()?.bytes
    }

    mutating func popFirstObserved() -> Chunk? {
        guard let chunk = chunks.popFirst() else { return nil }
        queuedBytes -= chunk.bytes.readableBytes
        return chunk
    }

    mutating func removeAll() {
        chunks.removeAll(keepingCapacity: false)
        queuedBytes = 0
    }
}

/// 只能在所属事件循环上通过 NIOLoopBound 访问。
private final class RequiredNotificationCompletion {
    private var continuation: CheckedContinuation<Bool, Never>?
    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
    func finish(_ result: Bool) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(returning: result)
        return true
    }
}

private enum GatewayTransportWriteError: Error {
    case channelClosed
    case responseAlreadyPending
}

private enum GatewayProcessingOutcome: Sendable {
    case success(authenticated: Bool)
    case failure(reason: GatewayConnectionClosure)
}

func gatewayClosureReason(for error: Error) -> GatewayConnectionClosure {
    if error is GatewayControlQueueError { return .inboundQueueLimit }
    if let frameError = error as? FrameCodecError {
        switch frameError {
        case .declaredPayloadTooLarge, .payloadTooLarge, .tooManyFramesInBatch:
            return .frameLimitViolation
        default:
            break
        }
    }
    return .requestFailure
}

/// Only fixed enum cases, the error's compile-time type and a numeric POSIX
/// errno are exported. Never interpolate Error.description or network addresses.
func gatewayTransportFailureMetadata(_ error: any Error) -> Logger.Metadata {
    var metadata = SafeLogMetadata.failure(error, stage: "gateway_transport")
    if let coordination = error as? GatewayRoomSubscriptionCoordinationError {
        let code: String
        switch coordination {
        case .closed: code = "closed"
        case .overloaded: code = "overloaded"
        case .superseded: code = "superseded"
        case .invalidGrant: code = "invalid_grant"
        case .deadlineExpired: code = "deadline_expired"
        case .refused(let reason):
            code = "owner_refused"
            metadata["room_subscription_refusal"] = "\(reason.rawValue)"
        }
        metadata["room_coordination_error_code"] = "\(code)"
    }
    if let session = error as? GatewaySessionError {
        let code: String
        switch session {
        case .invalidClientHello: code = "invalid_client_hello"
        case .invalidAuthenticatePayload: code = "invalid_authenticate_payload"
        case .unsupportedCapabilityProfile: code = "unsupported_capability_profile"
        case .unsupportedCommand: code = "unsupported_command"
        case .sessionExpired: code = "session_expired"
        case .authenticatedConnectionLimit: code = "authenticated_connection_limit"
        case .invalidServerClock: code = "invalid_server_clock"
        }
        metadata["session_error_code"] = "\(code)"
    }
    // IOError.errnoCode traps for Windows-native domains. Do not inspect an
    // unverified domain there merely to improve diagnostics.
    #if !os(Windows)
    if let io = error as? IOError { metadata["errno"] = "\(io.errnoCode)" }
    #endif
    return metadata
}
