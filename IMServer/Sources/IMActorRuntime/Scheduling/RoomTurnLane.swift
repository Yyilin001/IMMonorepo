import Foundation
import Synchronization
import IMActorContracts

/// 相邻发送或相邻资料可见性读取各自可以共享轮次；两类不能混合。
/// 其余能力和预留都是屏障。处理器 await 期间不放入第二个轮次。
public enum RoomTurnSchedulingClass: Equatable, Sendable {
    case send
    case sendOperation
    case profileVisibility(targetCount: Int)
    case barrier
}

public extension RoomRequest {
    var turnSchedulingClass: RoomTurnSchedulingClass {
        if case .messaging(.sendOperation(_)) = self { return .sendOperation }
        if let count = profileVisibilityTargetCount { return .profileVisibility(targetCount: count) }
        return .barrier
    }
}

/// 由本地运行时创建的执行权限，绝不从 RPC 解码得来。
public struct RoomTurnContext: Sendable {
    public let token: RoomActivationToken
    public let turnID: UUID
    /// 共享数据库批处理器使用此预算的剩余部分，不能再启动独立的批处理等待。
    public let batchDeadline: ContinuousClock.Instant
    /// Exact Host-confirmed authority, capped by local service qualification.
    /// Filled at dispatch by the Host, never decoded from a remote request.
    public let activationValidUntil: ContinuousClock.Instant?
    public let queueWaitDuration: Duration

    public init(token: RoomActivationToken, turnID: UUID, batchDeadline: ContinuousClock.Instant,
                activationValidUntil: ContinuousClock.Instant? = nil, queueWaitDuration: Duration = .zero) {
        self.token = token; self.turnID = turnID; self.batchDeadline = batchDeadline
        self.activationValidUntil = activationValidUntil
        self.queueWaitDuration = queueWaitDuration
    }
}

public struct RoomTurnItem<Request: Sendable>: Sendable {
    public let ordinal: UInt64
    public let request: Request
    public let deadline: ContinuousClock.Instant
}

public struct RoomTurn<Request: Sendable>: Sendable {
    public let context: RoomTurnContext
    public let items: [RoomTurnItem<Request>]
}

public struct RoomTurnLaneSnapshot: Sendable {
    public let phase: RoomActivationPhase
    public let queuedCount: Int
    public let executingCount: Int
    public let unresolvedCount: Int
    public let hasReservation: Bool
    public let lastActivity: ContinuousClock.Instant
    public var isIdle: Bool { queuedCount == 0 && executingCount == 0 && unresolvedCount == 0 && !hasReservation }
}

/// 此调度器面向封闭且有类型的请求集合，不按方法名分发，
/// 也不接受任意载荷集合。解码始终使用已计入宿主准入预算的确切不可变字节。
public actor RoomTurnLane<Request: Sendable, Response: Sendable> {
    public typealias Execute = @Sendable (RoomTurn<Request>) async -> RoomTransactionCompletion<[Response]>

    public let token: RoomActivationToken
    private let configuration: RoomRuntimeConfiguration
    private let budget: RoomCommandBudget
    private let classify: @Sendable (Request) -> RoomTurnSchedulingClass
    private let execute: Execute
    private let onUncertain: @Sendable (RoomActivationToken) async -> Void
    private let clock = ContinuousClock()
    private var phase: RoomActivationPhase = .ready
    private var nextOrdinal: UInt64 = 0
    private var queue = EntryQueue()
    private var executing: [Entry] = []
    private var unresolved: [RoomCommandPermit] = []
    private var reservation: HeldReservation?
    private var consumer: Task<Void, Never>?
    private var consumerRequestedAt: ContinuousClock.Instant?
    private var consumerStartedAt: ContinuousClock.Instant?
    // One timestamp, written only at the existing actual activity boundaries.
    // The Host can cheaply rule out a not-yet-idle lane without an actor hop;
    // retirement still uses this lane's atomic admission/ownership check.
    private let activity: Mutex<ContinuousClock.Instant>
    private var lastActivity: ContinuousClock.Instant {
        get { activity.withLock { $0 } }
        set { activity.withLock { $0 = newValue } }
    }
    private var pendingAdmissions = 0
    private var deadlines = RoomTurnDeadlines()
    private var deadlineWake: Task<Void, Never>?
    private var deadlineWakeID: UUID?
    private var deadlineWakeAt: ContinuousClock.Instant?
    private var processingDeadlines = false

    public init(
        token: RoomActivationToken,
        configuration: RoomRuntimeConfiguration,
        budget: RoomCommandBudget,
        classify: @escaping @Sendable (Request) -> RoomTurnSchedulingClass,
        execute: @escaping Execute,
        onUncertain: @escaping @Sendable (RoomActivationToken) async -> Void
    ) {
        self.token = token
        self.configuration = configuration
        self.budget = budget
        self.classify = classify
        self.execute = execute
        self.onUncertain = onUncertain
        self.activity = Mutex(ContinuousClock.now)
    }

    /// A scheduling hint only. Activity can advance after this read;
    /// beginIdleDrain must still validate admission and ownership atomically.
    nonisolated func idleDeadline(timeout: Duration) -> ContinuousClock.Instant {
        activity.withLock { $0 } + timeout
    }

    public func submit(request: Request, deadline: ContinuousClock.Instant) async throws -> Response {
        try await submit(decodedInvocation: RoomInvocation(request), deadline: deadline)
    }
    func submit(decodedInvocation: RoomInvocation<Request>,
                deadline: ContinuousClock.Instant, joinDispatchedWork: Bool = false) async throws -> Response {
        SendPathTrace.current?.mark("lane_submit_enter")
        let requestID = FastLaneUUID.shared.next()
        return try await withTaskCancellationHandler {
            guard phase == .ready else { throw rejection() }
            guard !Task.isCancelled else { throw RoomCallFailure.notAccepted(.cancelled) }
            guard clock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            pendingAdmissions += 1
            defer { pendingAdmissions -= 1 }
            let permit = try budget.acquire(roomID: token.roomID, byteCount: decodedInvocation.byteCount)
            // Synchronous admission still consumes time; recheck cancellation and deadline.
            guard phase == .ready, !Task.isCancelled, clock.now < deadline else {
                let failure = phase != .ready ? rejection() : RoomCallFailure.notAccepted(
                    Task.isCancelled ? .cancelled : .deadlineExceeded
                )
                budget.release(permit)
                throw failure
            }
            let request = decodedInvocation.request
            if case .profileVisibility = classify(request), permit.byteCount > 64 * 1_024 {
                budget.release(permit)
                throw RoomCallFailure.notAccepted(.invalidRequest)
            }
            guard nextOrdinal < UInt64.max else {
                budget.release(permit)
                throw RoomCallFailure.notAccepted(.overloaded)
            }
            nextOrdinal += 1
            let ordinal = nextOrdinal
            let admittedAt = clock.now
            SendPathTrace.current?.mark("lane_admitted")
            return try await withCheckedThrowingContinuation { continuation in
                queue.append(Entry(
                    id: requestID, permit: permit, request: request, ordinal: ordinal,
                    admittedAt: admittedAt, deadline: deadline, continuation: continuation,
                    reservationGrant: nil, reservationContinuation: nil, joinDispatchedWork: joinDispatchedWork
                ))
                trackDeadline(queueEntryID: requestID, deadline: deadline)
                lastActivity = admittedAt
                startConsumerIfNeeded()
            }
        } onCancel: {
            Task { await self.withdraw(requestID, reason: .cancelled) }
        }
    }

    /// 原子地关闭准入。已接受的请求保留位置和租约直至完成；
    /// 排空截止时间由宿主生命周期负责。
    public func beginDrain() {
        if phase == .ready { phase = .draining }
    }

    /// The activity check and admission cutoff share the Lane's isolation.
    /// A Host snapshot from before a suspended/newly completed turn cannot
    /// retire this lane; an admission in progress also prevents it.
    public func beginIdleDrain(ifLastActivityAtOrBefore cutoff: ContinuousClock.Instant) -> Bool {
        guard phase == .ready, pendingAdmissions == 0,
              queue.isEmpty, executing.isEmpty, unresolved.isEmpty, reservation == nil,
              lastActivity <= cutoff else { return false }
        phase = .draining
        return true
    }

    /// 将普通轮次之外的协调器屏障入队。截止时间覆盖等待和持有阶段；
    /// 已获准的屏障到期时，不会悄然解锁同一激活供后续命令使用。
    public func reserve(requestID: UUID, deadline: ContinuousClock.Instant) async throws -> RoomReservation {
        let grant = RoomReservation(token: token, requestID: requestID, reservationID: UUID())
        return try await withTaskCancellationHandler {
            guard phase == .ready else { throw rejection() }
            guard !Task.isCancelled else { throw RoomCallFailure.notAccepted(.cancelled) }
            let boundedDeadline = min(deadline, clock.now + configuration.reservationTimeout.duration)
            guard clock.now < boundedDeadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            pendingAdmissions += 1
            defer { pendingAdmissions -= 1 }
            let permit = try budget.acquireReservation(roomID: token.roomID, byteCount: ActorPayloadBudget.retainedBytes(of: grant))
            guard phase == .ready, !Task.isCancelled, clock.now < boundedDeadline, nextOrdinal < UInt64.max else {
                let failure = phase != .ready ? rejection() : RoomCallFailure.notAccepted(
                    Task.isCancelled ? .cancelled : .deadlineExceeded
                )
                budget.release(permit)
                throw failure
            }
            nextOrdinal += 1
            let admittedAt = clock.now
            return try await withCheckedThrowingContinuation { continuation in
                queue.append(Entry(
                    id: grant.reservationID, permit: permit, request: nil, ordinal: nextOrdinal,
                    admittedAt: admittedAt, deadline: boundedDeadline, continuation: nil,
                    reservationGrant: grant, reservationContinuation: continuation
                ))
                trackDeadline(queueEntryID: grant.reservationID, deadline: boundedDeadline)
                lastActivity = admittedAt
                startConsumerIfNeeded()
            }
        } onCancel: {
            Task { await self.withdraw(grant.reservationID, reason: .cancelled) }
        }
    }

    /// 分发前必须确认。迟到或伪造的授权会失败；
    /// 预留过期或退役后，调用方不能启动 SQL。
    public func markReservationDispatched(_ grant: RoomReservation) throws {
        guard phase == .ready || phase == .draining,
              reservation?.entry.reservationGrant == grant,
              let held = reservation, held.entry.deadline > clock.now,
              !held.dispatched
        else { throw RoomCallFailure.notAccepted(.staleActivation) }
        reservation?.dispatched = true
    }

    /// 协调器只能在分发前安全地放弃授权。一旦确认，
    /// 必须报告持久化完成结果，或将两个房间都退役。
    @discardableResult
    public func abortReservation(_ grant: RoomReservation) async -> Bool {
        guard let held = reservation, held.entry.reservationGrant == grant,
              !held.dispatched, phase == .ready || phase == .draining
        else { return false }
        reservation = nil
        forgetDeadline(held.entry.id)
        lastActivity = clock.now
        budget.release(held.entry.permit)
        startConsumerIfNeeded()
        return true
    }

    /// 宿主在仍持有屏障时先更新或失效化执行器状态，然后完成屏障。
    /// 外部调用方不能跳过此步骤。
    @discardableResult
    func finishReservation(_ grant: RoomReservation, completion: RoomReservationCompletion) async -> Bool {
        guard let held = reservation, held.entry.reservationGrant == grant,
              held.dispatched, phase == .ready || phase == .draining
        else { return false }
        forgetDeadline(held.entry.id)
        reservation = nil
        lastActivity = clock.now
        if completion == .outcomeUnknown {
            phase = .uncertain
            unresolved.append(held.entry.permit)
            await rejectQueued(reason: .authorityLost)
            await onUncertain(token)
        } else {
            budget.release(held.entry.permit)
            startConsumerIfNeeded()
        }
        return true
    }

    public func snapshot() -> RoomTurnLaneSnapshot {
        .init(
            phase: phase, queuedCount: queue.count, executingCount: executing.count,
            unresolvedCount: unresolved.count, hasReservation: reservation != nil,
            lastActivity: lastActivity
        )
    }

    /// 租约丢失会独立于业务消费方关闭准入。已分发的事务仍保有完成结果和已扣的许可。
    public func loseExecutionAuthority() async {
        guard phase != .stopped, phase != .uncertain else { return }
        phase = .uncertain
        quarantineReservation()
        await rejectQueued(reason: .authorityLost)
        await onUncertain(token)
    }

    /// 仅宿主可在旧令牌被数据库围栏排除且其执行器停止后调用。
    /// 绝不释放仍在执行的事务。
    func completeRetirement() async -> Bool {
        guard executing.isEmpty else { return false }
        phase = .stopped
        consumer?.cancel()
        quarantineReservation()
        await rejectQueued(reason: .retired)
        let permits = unresolved
        unresolved.removeAll()
        for permit in permits { budget.release(permit) }
        return true
    }

    func deadlineTrackingSnapshot() -> (entries: Int, hasWake: Bool) {
        (deadlines.count, deadlineWake != nil)
    }

    private func trackDeadline(queueEntryID: UUID, deadline: ContinuousClock.Instant) {
        deadlines.insert(id: queueEntryID, deadline: deadline)
        scheduleDeadlineWake()
    }

    private func forgetDeadline(_ id: UUID) {
        deadlines.remove(id)
        scheduleDeadlineWake()
    }

    private func scheduleDeadlineWake() {
        guard !processingDeadlines else { return }
        guard let next = deadlines.first else {
            deadlineWake?.cancel(); deadlineWake = nil
            deadlineWakeID = nil; deadlineWakeAt = nil
            return
        }
        // An earlier wake remains safe after its entry is withdrawn. It will
        // inspect the current index, without firing a stale request callback.
        if deadlineWake != nil, let deadlineWakeAt, deadlineWakeAt <= next.deadline { return }
        deadlineWake?.cancel()
        let id = FastLaneUUID.shared.next(), wake = next.deadline
        deadlineWakeID = id; deadlineWakeAt = wake
        deadlineWake = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: wake) }
            catch { return }
            await self?.deadlineWakeFired(id)
        }
    }

    private func deadlineWakeFired(_ id: UUID) async {
        guard deadlineWakeID == id else { return }
        deadlineWake = nil; deadlineWakeID = nil; deadlineWakeAt = nil
        processingDeadlines = true
        defer { processingDeadlines = false; scheduleDeadlineWake() }
        while let next = deadlines.first, next.deadline <= clock.now {
            deadlines.remove(next.id)
            await withdraw(next.id, reason: .deadlineExceeded)
        }
    }

    private func rejection() -> RoomCallFailure {
        .notAccepted(phase == .uncertain ? .authorityLost : .retired)
    }

    private func startConsumerIfNeeded() {
        guard consumer == nil, reservation == nil, !queue.isEmpty,
              phase == .ready || phase == .draining else { return }
        consumerRequestedAt = clock.now
        consumerStartedAt = nil
        consumer = Task { await self.consume() }
    }

    private func consume() async {
        consumerStartedAt = clock.now
        while phase == .ready || phase == .draining {
            guard !queue.isEmpty else { break }
            // This is the only room sequencer. Durable sends normally collect
            // compatible work already queued, without waiting for new arrivals.
            guard phase == .ready || phase == .draining else { break }
            // 计时器回调可能尚未运行。不能只因执行器赢得调度竞争，
            // 就分发已过期的请求。
            while let entry = queue.first, entry.deadline <= clock.now {
                await withdraw(entry.id, reason: .deadlineExceeded)
            }
            guard let head = queue.first else { continue }
            if schedulingClass(head) == .sendOperation && configuration.durableSendCollectionWindowEnabled {
                let collectionDeadline = min(head.admittedAt + configuration.batchWait.duration, head.deadline)
                if clock.now < collectionDeadline {
                    do { try await clock.sleep(until: collectionDeadline) }
                    catch { break }
                    // Cancellation, retirement and deadlines may change the head
                    // while collection suspends. Re-evaluate before dispatching.
                    guard phase == .ready || phase == .draining else { break }
                    if queue.first?.id != head.id || head.deadline <= clock.now { continue }
                }
            }
            if let grant = head.reservationGrant {
                guard var entry = queue.removeFirst() else { continue }
                let continuation = entry.reservationContinuation
                entry.reservationContinuation = nil
                reservation = HeldReservation(entry: entry, dispatched: false)
                continuation?.resume(returning: grant)
                break
            }
            let headClass = schedulingClass(head)
            var count = 1
            var bytes = head.permit.byteCount
            if headClass == .send || headClass == .sendOperation {
                for entry in queue.prefix(configuration.maximumCommandsPerTurn).dropFirst() {
                    guard schedulingClass(entry) == headClass,
                          entry.deadline > clock.now,
                          count < configuration.maximumCommandsPerTurn,
                          entry.permit.byteCount <= configuration.maximumBytesPerTurn - bytes
                    else { break }
                    count += 1
                    bytes += entry.permit.byteCount
                }
            } else if case .profileVisibility(let headTargets) = headClass,
                      (1...100).contains(headTargets) {
                var targets = headTargets
                let byteLimit = min(configuration.maximumBytesPerTurn, 64 * 1_024)
                for entry in queue.prefix(configuration.maximumCommandsPerTurn).dropFirst() {
                    guard case .profileVisibility(let nextTargets) = schedulingClass(entry),
                          (1...100).contains(nextTargets), nextTargets <= 100 - targets,
                          entry.deadline > clock.now,
                          count < configuration.maximumCommandsPerTurn,
                          bytes <= byteLimit, entry.permit.byteCount <= byteLimit - bytes
                    else { break }
                    count += 1
                    bytes += entry.permit.byteCount
                    targets += nextTargets
                }
            }
            executing = []
            for _ in 0..<count {
                if let entry = queue.removeFirst() { executing.append(entry) }
            }
            let turn = RoomTurn(
                context: RoomTurnContext(
                    token: token, turnID: FastLaneUUID.shared.next(),
                    batchDeadline: min(head.admittedAt + configuration.batchWait.duration, head.deadline),
                    queueWaitDuration: head.admittedAt.duration(to: .now)
                ),
                items: executing.compactMap { entry in
                    entry.request.map { .init(ordinal: entry.ordinal, request: $0, deadline: entry.deadline) }
                }
            )
            let trace: SendPathTrace?
            if SendPathTrace.enabled {
                let operationIDs = executing.compactMap { entry -> String? in
                    guard let request = entry.request as? RoomRequest,
                          case .messaging(.sendOperation(let command)) = request else { return nil }
                    return try? command.identity.operation.rawOperationID
                }
                trace = SendPathTrace.shouldCollect(operations: operationIDs) && !operationIDs.isEmpty
                    ? SendPathTrace(operations: operationIDs, segment: "room_actor") : nil
            } else {
                trace = nil
            }
            if let trace {
                let dispatchedAt = clock.now
                trace.record("room_queue_wait", from: head.admittedAt, to: dispatchedAt)
                // Split only the actual startup overlap. The remainder includes
                // preceding turns, barriers and optional collection; it is not
                // assumed to be actor scheduling delay.
                let startupEnd = min(dispatchedAt, max(head.admittedAt, consumerStartedAt ?? head.admittedAt))
                let startupBegin = min(startupEnd, max(head.admittedAt, consumerRequestedAt ?? head.admittedAt))
                trace.record("room_consumer_start_wait", from: startupBegin, to: startupEnd)
                trace.record("room_queue_before_consumer_request", from: head.admittedAt, to: startupBegin)
                trace.record("room_queue_after_consumer_start", from: startupEnd, to: dispatchedAt)
                trace.mark("turn_execute_dispatch")
            }
            let completion: RoomTransactionCompletion<[Response]>
            if let trace {
                completion = await RoomTurnScope.$roomID.withValue(token.roomID) {
                    await SendPathTrace.$current.withValue(trace) { await execute(turn) }
                }
            } else {
                completion = await RoomTurnScope.$roomID.withValue(token.roomID) {
                    await execute(turn)
                }
            }
            trace?.mark("turn_execute_return")
            let finishStartedAt = trace == nil ? nil : ContinuousClock.now
            await finish(completion)
            if let finishStartedAt { trace?.record("lane_finish", from: finishStartedAt) }
            trace?.finish()
        }
        consumer = nil
        consumerRequestedAt = nil
        consumerStartedAt = nil
    }

    private func finish(_ completion: RoomTransactionCompletion<[Response]>) async {
        let entries = executing
        executing.removeAll()
        lastActivity = clock.now
        var uncertain = false
        switch completion {
        case .committed(let values) where values.count == entries.count:
            for (entry, value) in zip(entries, values) {
                forgetDeadline(entry.id)
                entry.continuation?.resume(returning: value)
            }
        case .rolledBack(let reason):
            for entry in entries {
                forgetDeadline(entry.id)
                entry.continuation?.resume(throwing: RoomCallFailure.rolledBack(reason))
            }
            if reason == .authorityLost || reason == .staleActivation { uncertain = true }
        case .outcomeUnknown, .committed:
            // 格式错误的执行器结果无法安全地与调用方逐一对应。
            uncertain = true
            for entry in entries {
                forgetDeadline(entry.id)
                entry.continuation?.resume(throwing: RoomCallFailure.outcomeUnknown)
            }
        }
        if uncertain {
            phase = .uncertain
            unresolved.append(contentsOf: entries.map(\.permit))
            await rejectQueued(reason: .authorityLost)
            await onUncertain(token)
        } else {
            for entry in entries { budget.release(entry.permit) }
        }
    }

    private func withdraw(_ id: UUID, reason: RoomFailureReason) async {
        if let entry = queue.remove(id) {
            forgetDeadline(entry.id)
            entry.continuation?.resume(throwing: RoomCallFailure.notAccepted(reason))
            entry.reservationContinuation?.resume(throwing: RoomCallFailure.notAccepted(reason))
            budget.release(entry.permit)
        } else if let index = executing.firstIndex(where: { $0.id == id }) {
            // 只让调用方退出，不中断 SQL。保留许可和独占轮次，
            // 直到执行器报告实际事务结果。
            if executing[index].joinDispatchedWork {
                // The outer RPC may already have timed out. Its Core window
                // still belongs to the actual room turn through completion.
                forgetDeadline(id)
                return
            }
            let continuation = executing[index].continuation
            executing[index].continuation = nil
            forgetDeadline(id)
            continuation?.resume(throwing: RoomCallFailure.outcomeUnknown)
        } else if reservation?.entry.id == id {
            // 授权返回后若协调器失联，须采取保守处理：
            // 即使分发确认丢失，也要退役此纪元。
            phase = .uncertain
            quarantineReservation()
            await rejectQueued(reason: .authorityLost)
            await onUncertain(token)
        }
    }

    private func rejectQueued(reason: RoomFailureReason) async {
        let rejected = queue.prefix(queue.count)
        queue.removeAll()
        for entry in rejected {
            forgetDeadline(entry.id)
            entry.continuation?.resume(throwing: RoomCallFailure.notAccepted(reason))
            entry.reservationContinuation?.resume(throwing: RoomCallFailure.notAccepted(reason))
            budget.release(entry.permit)
        }
    }

    private func schedulingClass(_ entry: Entry) -> RoomTurnSchedulingClass {
        entry.request.map(classify) ?? .barrier
    }

    private func quarantineReservation() {
        guard let held = reservation else { return }
        reservation = nil
        forgetDeadline(held.entry.id)
        unresolved.append(held.entry.permit)
    }

    /// Room-local FIFO. Taking the head and withdrawing a queued request do
    /// not scan or move the remaining commands. Batch inspection visits only
    /// the existing turn limit; execution and reservation ownership stay in
    /// the Lane, outside this waiting queue.
    private struct EntryQueue: Sendable {
        private struct Node: Sendable {
            let entry: Entry
            var previous: UUID?
            var next: UUID?
        }
        private var nodes: [UUID: Node] = [:]
        private var head: UUID?
        private var tail: UUID?
        var count: Int { nodes.count }
        var isEmpty: Bool { nodes.isEmpty }
        var first: Entry? { head.flatMap { nodes[$0]?.entry } }

        mutating func append(_ entry: Entry) {
            precondition(nodes[entry.id] == nil)
            nodes[entry.id] = .init(entry: entry, previous: tail, next: nil)
            if let tail { nodes[tail]?.next = entry.id } else { head = entry.id }
            tail = entry.id
        }

        mutating func remove(_ id: UUID) -> Entry? {
            guard let node = nodes.removeValue(forKey: id) else { return nil }
            if let previous = node.previous { nodes[previous]?.next = node.next }
            else { head = node.next }
            if let next = node.next { nodes[next]?.previous = node.previous }
            else { tail = node.previous }
            return node.entry
        }

        mutating func removeFirst() -> Entry? {
            guard let head else { return nil }
            return remove(head)
        }

        func prefix(_ limit: Int) -> [Entry] {
            var result: [Entry] = []
            var current = head
            while result.count < limit, let id = current, let node = nodes[id] {
                result.append(node.entry)
                current = node.next
            }
            return result
        }

        mutating func removeAll() {
            nodes.removeAll(); head = nil; tail = nil
        }
    }

    private struct HeldReservation: Sendable {
        let entry: Entry
        var dispatched: Bool
    }

    private struct Entry: Sendable {
        let id: UUID
        let permit: RoomCommandPermit
        let request: Request?
        let ordinal: UInt64
        let admittedAt: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        var continuation: CheckedContinuation<Response, any Error>?
        let reservationGrant: RoomReservation?
        var reservationContinuation: CheckedContinuation<RoomReservation, any Error>?
        var joinDispatchedWork = false
    }
}

/// 房间调度轮次与请求用的无系统调用原子 UUID 生成器。
private final class FastLaneUUID: Sendable {
    static let shared = FastLaneUUID()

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
