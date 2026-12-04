import Dispatch
import IMV2ServerContracts
import NIOCore
import NIOPosix
import Synchronization

fileprivate struct SendAmount: Sendable {
    var count = 0
    var bytes = 0
    var nonzero: Bool { count != 0 || bytes != 0 }
    func limited(to other: Self) -> Self {
        .init(count: min(count, other.count), bytes: min(bytes, other.bytes))
    }
    static func += (lhs: inout Self, rhs: Self) { lhs.count += rhs.count; lhs.bytes += rhs.bytes }
    static func -= (lhs: inout Self, rhs: Self) { lhs.count -= rhs.count; lhs.bytes -= rhs.bytes }
}

/// Only registration, metrics scrapes and block transfers touch the registry.
/// A channel keeps the same lane for its lifetime. Normal admission and settlement
/// run on that lane's EventLoop and never touch the shared pool.
public final class V2GatewaySendCapacity: Sendable {
    private struct Registry: Sendable {
        var free: SendAmount
        var lanes: [ObjectIdentifier: V2GatewaySendLane] = [:]
        var observedPeak = SendAmount()
        var retiredRejections: [V2GatewayMessageSendRejectionReason: UInt64] = [:]
    }

    fileprivate let maximum: SendAmount
    private let base: SendAmount
    private let registry: Mutex<Registry>
    private let transfers = DispatchQueue(label: "im.gateway.send-capacity")
    // Non-NIO callers such as embedded transports share the same accounting implementation.
    static let directLoop: any EventLoop = MultiThreadedEventLoopGroup.singleton.next()

    public init(maximumBytes: Int, maximumRequests: Int = 1_024, workers: Int = 1) {
        precondition(maximumBytes > 0 && maximumRequests > 0 && workers > 0)
        maximum = .init(count: maximumRequests, bytes: maximumBytes)
        base = workers == 1 ? maximum : .init(count: maximumRequests / workers / 2,
                                             bytes: maximumBytes / workers / 2)
        registry = Mutex(.init(free: maximum))
    }

    func lane(on loop: any EventLoop) -> V2GatewaySendLane {
        registry.withLock { value in
            let key = ObjectIdentifier(loop)
            if let lane = value.lanes[key] { return lane }
            let initial = base.limited(to: value.free)
            value.free -= initial
            let lane = V2GatewaySendLane(loop: loop, pool: self, initial: initial, base: base)
            value.lanes[key] = lane
            return lane
        }
    }

    fileprivate func request(_ desired: SendAmount, for lane: V2GatewaySendLane) {
        transfers.async { [self] in
            let (grant, donors) = registry.withLock { value in
                let grant = desired.limited(to: value.free)
                value.free -= grant
                let short = grant.count < desired.count || grant.bytes < desired.bytes
                return (grant, short ? value.lanes.values.filter { $0 !== lane } : [])
            }
            lane.loop.execute { lane.received(grant) }
            for donor in donors { donor.loop.execute { donor.yieldUnused(for: desired, excluding: grant) } }
        }
    }

    fileprivate func giveBack(_ amount: SendAmount) {
        guard amount.nonzero else { return }
        transfers.async { [self] in registry.withLock { $0.free += amount } }
    }

    private func flushTransfers() async {
        await withCheckedContinuation { continuation in transfers.async { continuation.resume() } }
    }

    func retireWorkers(on group: any EventLoopGroup, deadline: ContinuousClock.Instant) async throws {
        let loops = Set(group.makeIterator().map { ObjectIdentifier($0) })
        let retiring = registry.withLock { $0.lanes.filter { loops.contains($0.key) }.map(\.value) }
        // No new child is admitted after the listener and streams drain.
        for lane in retiring { try await lane.loop.submit { lane.retire() }.get() }
        await flushTransfers()
        for lane in retiring {
            while !(try await lane.loop.submit { lane.drained }.get()) {
                guard ContinuousClock.now < deadline else { throw V2TLSGatewayServerError.drainTimedOut }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        await flushTransfers()
        registry.withLock { value in
            for lane in retiring {
                value.observedPeak.count = max(value.observedPeak.count, lane.peakCount.load(ordering: .relaxed))
                value.observedPeak.bytes = max(value.observedPeak.bytes, lane.peakBytes.load(ordering: .relaxed))
                for reason in V2GatewayMessageSendRejectionReason.allCases {
                    value.retiredRejections[reason, default: 0] &+= lane.rejections(reason)
                }
                value.lanes.removeValue(forKey: ObjectIdentifier(lane.loop))
            }
        }
    }

    public func metricsSnapshot() -> V2GatewayMessageSendMetricsSnapshot {
        registry.withLock { value in
            var count = 0, bytes = 0, ownedCount = 0, ownedBytes = 0
            var rejects = value.retiredRejections
            for lane in value.lanes.values {
                ownedCount += lane.ownedCount.load(ordering: .relaxed)
                ownedBytes += lane.ownedBytes.load(ordering: .relaxed)
                count += lane.publishedCount.load(ordering: .relaxed)
                bytes += lane.publishedBytes.load(ordering: .relaxed)
                value.observedPeak.count = max(value.observedPeak.count, lane.peakCount.load(ordering: .relaxed))
                value.observedPeak.bytes = max(value.observedPeak.bytes, lane.peakBytes.load(ordering: .relaxed))
                for reason in V2GatewayMessageSendRejectionReason.allCases {
                    rejects[reason, default: 0] &+= lane.rejections(reason)
                }
            }
            // Aggregate sampled peak. Distinct workers' lifetime peaks need not coincide.
            value.observedPeak.count = max(value.observedPeak.count, count)
            value.observedPeak.bytes = max(value.observedPeak.bytes, bytes)
            return .init(inFlightRequests: count, reservedBytes: bytes, peakInFlightRequests: value.observedPeak.count,
                         peakReservedBytes: value.observedPeak.bytes, rejections: rejects, maximumInFlightRequests: maximum.count,
                         capacity: ["maximum_bytes": maximum.bytes,
                             "pool_free_requests": value.free.count, "pool_free_bytes": value.free.bytes,
                             "worker_free_requests": max(0, ownedCount - count), "worker_free_bytes": max(0, ownedBytes - bytes),
                             "transferring_requests": max(0, maximum.count - ownedCount - value.free.count),
                             "transferring_bytes": max(0, maximum.bytes - ownedBytes - value.free.bytes)])
        }
    }
}

/// All mutable state except the read-only metric exports is confined to loop.
final class V2GatewaySendLane: @unchecked Sendable {
    let loop: any EventLoop
    private weak var pool: V2GatewaySendCapacity?
    private var free: SendAmount
    private var used = SendAmount()
    private let base: SendAmount
    private let block: SendAmount
    private var pending = false
    private var retiring = false
    fileprivate var drained: Bool { loop.preconditionInEventLoop(); return retiring && !pending && !used.nonzero }
    private var nextBorrow = NIODeadline.uptimeNanoseconds(0)
    private var idleReturn: Scheduled<Void>?
    fileprivate let ownedCount: Atomic<Int>, ownedBytes: Atomic<Int>
    private func publishOwned() {
        ownedCount.store(free.count + used.count, ordering: .relaxed)
        ownedBytes.store(free.bytes + used.bytes, ordering: .relaxed)
    }

    fileprivate let publishedCount = Atomic<Int>(0), publishedBytes = Atomic<Int>(0)
    fileprivate let peakCount = Atomic<Int>(0), peakBytes = Atomic<Int>(0)
    private let connCount = Atomic<UInt64>(0), connBytes = Atomic<UInt64>(0)
    private let procCount = Atomic<UInt64>(0), procBytes = Atomic<UInt64>(0)

    fileprivate init(loop: any EventLoop, pool: V2GatewaySendCapacity, initial: SendAmount, base: SendAmount) {
        self.loop = loop
        self.pool = pool
        ownedCount = .init(initial.count)
        ownedBytes = .init(initial.bytes)
        self.free = initial
        self.base = base
        block = .init(count: max(1, base.count / 2), bytes: max(1, base.bytes / 2))
    }

    fileprivate func record(_ reason: V2GatewayMessageSendRejectionReason) {
        loop.preconditionInEventLoop()
        switch reason {
        case .connectionCount: connCount.wrappingAdd(1, ordering: .relaxed)
        case .connectionBytes: connBytes.wrappingAdd(1, ordering: .relaxed)
        case .processCount: procCount.wrappingAdd(1, ordering: .relaxed)
        case .processBytes: procBytes.wrappingAdd(1, ordering: .relaxed)
        }
    }

    fileprivate func rejections(_ reason: V2GatewayMessageSendRejectionReason) -> UInt64 {
        switch reason {
        case .connectionCount: connCount.load(ordering: .relaxed)
        case .connectionBytes: connBytes.load(ordering: .relaxed)
        case .processCount: procCount.load(ordering: .relaxed)
        case .processBytes: procBytes.load(ordering: .relaxed)
        }
    }

    fileprivate func take(_ bytes: Int) -> Bool {
        loop.preconditionInEventLoop()
        guard !retiring, bytes > 0, let pool, bytes <= pool.maximum.bytes else { record(.processBytes); return false }
        guard free.count > 0, free.bytes >= bytes else {
            record(free.count == 0 ? .processCount : .processBytes)
            borrow(bytes: bytes)
            return false
        }
        free -= .init(count: 1, bytes: bytes)
        used += .init(count: 1, bytes: bytes)
        publishedCount.store(used.count, ordering: .relaxed)
        publishedBytes.store(used.bytes, ordering: .relaxed)
        if used.count > peakCount.load(ordering: .relaxed) { peakCount.store(used.count, ordering: .relaxed) }
        if used.bytes > peakBytes.load(ordering: .relaxed) { peakBytes.store(used.bytes, ordering: .relaxed) }
        if free.count < block.count / 2 || free.bytes < block.bytes / 2 { borrow(bytes: bytes) }
        return true
    }

    private func borrow(bytes: Int) {
        guard !pending, let pool else { return }
        let countMissing = min(block.count, pool.maximum.count - used.count - free.count)
        let bytesMissing = min(max(block.bytes, bytes - free.bytes), pool.maximum.bytes - used.bytes - free.bytes)
        let ask = SendAmount(count: free.count <= block.count ? countMissing : 0,
                             bytes: free.bytes <= block.bytes || bytes > free.bytes ? bytesMissing : 0)
        guard ask.nonzero, NIODeadline.now() >= nextBorrow else { return }
        pending = true
        pool.request(ask, for: self)
    }

    fileprivate func received(_ grant: SendAmount) {
        loop.preconditionInEventLoop()
        pending = false
        if retiring { pool?.giveBack(grant); return }
        free += grant
        publishOwned()
        nextBorrow = grant.nonzero ? .uptimeNanoseconds(0) : .now() + .milliseconds(2)
        scheduleIdleReturnIfNeeded()
    }

    fileprivate func yieldUnused(for ask: SendAmount, excluding grant: SendAmount) {
        loop.preconditionInEventLoop()
        let amount = SendAmount(count: ask.count - grant.count, bytes: ask.bytes - grant.bytes).limited(to: free)
        free -= amount
        publishOwned()
        pool?.giveBack(amount)
    }

    fileprivate func release(count: Int, bytes: Int) {
        loop.preconditionInEventLoop()
        let amount = SendAmount(count: count, bytes: bytes)
        precondition(count <= used.count && bytes <= used.bytes)
        used -= amount
        free += amount
        publishedCount.store(used.count, ordering: .relaxed)
        publishedBytes.store(used.bytes, ordering: .relaxed)
        if retiring { returnFree() } else { scheduleIdleReturnIfNeeded() }
    }

    fileprivate func retire() {
        loop.preconditionInEventLoop()
        retiring = true
        idleReturn?.cancel()
        idleReturn = nil
        returnFree()
    }

    private func returnFree() {
        let amount = free
        free = .init()
        publishOwned()
        pool?.giveBack(amount)
    }

    private func scheduleIdleReturnIfNeeded() {
        guard idleReturn == nil, free.count > base.count || free.bytes > base.bytes else { return }
        idleReturn = loop.scheduleTask(in: .milliseconds(50)) { [weak self] in
            guard let self else { return }
            self.idleReturn = nil
            let surplus = SendAmount(count: max(0, self.free.count - self.base.count),
                                     bytes: max(0, self.free.bytes - self.base.bytes))
            self.free -= surplus
            self.publishOwned()
            self.pool?.giveBack(surplus)
        }
    }
}

enum V2GatewaySendAdmission: Sendable { case busy, admitted(V2GatewaySendTicket) }

final class V2GatewaySendAccount: @unchecked Sendable {
    fileprivate let lane: V2GatewaySendLane
    private let maximumExecuting: Int, maximumBytes: Int
    private var executing = 0, retained = 0, reservedBytes = 0

    init(lane: V2GatewaySendLane, maximumExecuting: Int, maximumBytes: Int) {
        self.lane = lane
        self.maximumExecuting = maximumExecuting
        self.maximumBytes = maximumBytes
    }

    func admit(bytes: Int) -> V2GatewaySendAdmission {
        lane.loop.preconditionInEventLoop()
        if executing >= maximumExecuting || retained >= maximumExecuting * 2 {
            lane.record(.connectionCount)
            return .busy
        }
        guard bytes <= maximumBytes - reservedBytes else { lane.record(.connectionBytes); return .busy }
        guard lane.take(bytes) else { return .busy }
        executing += 1
        retained += 1
        reservedBytes += bytes
        return .admitted(.init(account: self, bytes: bytes))
    }

    fileprivate func endExecution() { executing -= 1 }
    fileprivate func release(_ bytes: Int) {
        retained -= 1
        reservedBytes -= bytes
        lane.release(count: 1, bytes: bytes)
    }
    fileprivate func shrink(by bytes: Int) {
        reservedBytes -= bytes
        lane.release(count: 0, bytes: bytes)
    }
}

/// A frame may be dropped before dispatch. Its last owner still settles on the
/// channel loop. Normal successful writes settle directly in the NIO callback.
final class V2GatewaySendTicket: Sendable {
    private final class State: @unchecked Sendable {
        let account: V2GatewaySendAccount
        var bytes: Int
        var executing = true
        init(account: V2GatewaySendAccount, bytes: Int) { self.account = account; self.bytes = bytes }
        func resultReady() {
            account.lane.loop.preconditionInEventLoop()
            if executing { executing = false; account.endExecution() }
        }
        func finish() {
            resultReady()
            account.release(bytes)
        }
    }
    private let state: State
    private let done = Atomic(false)
    fileprivate init(account: V2GatewaySendAccount, bytes: Int) { state = .init(account: account, bytes: bytes) }

    func readyOnLoop() { state.resultReady() }

    func resized(to bytes: Int) {
        let state = state
        state.account.lane.loop.execute {
            guard !self.done.load(ordering: .acquiring), bytes > 0, bytes < state.bytes else { return }
            state.account.shrink(by: state.bytes - bytes)
            state.bytes = bytes
        }
    }

    func ready() async {
        let state = state
        _ = try? await state.account.lane.loop.submit { state.resultReady() }.get()
    }

    func finishOnLoop() {
        if !done.exchange(true, ordering: .acquiringAndReleasing) { state.finish() }
    }

    func finish() async {
        guard !done.load(ordering: .acquiring) else { return }
        let loop = state.account.lane.loop
        _ = try? await loop.submit { self.finishOnLoop() }.get()
    }

    deinit {
        if !done.load(ordering: .acquiring) {
            let state = state
            let loop = state.account.lane.loop
            if loop.inEventLoop { state.finish() } else { loop.execute { state.finish() } }
        }
    }
}
