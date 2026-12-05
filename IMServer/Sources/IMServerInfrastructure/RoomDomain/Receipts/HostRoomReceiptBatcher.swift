import IMServerApplication
import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

/// 一个已获准的房间轮次。此值只携带调度上下文，
/// 不提供超出宿主授予的精确激活令牌的权限。
package struct GrantedRoomReceiptTurn: Sendable {
    let command: RoomReceiptCommand
    let token: RoomActivationToken
    let batchDeadline: ContinuousClock.Instant
    let callDeadline: ContinuousClock.Instant
    let ingressAt: Date

    package init(command: RoomReceiptCommand, token: RoomActivationToken,
                 batchDeadline: ContinuousClock.Instant, callDeadline: ContinuousClock.Instant,
                 ingressAt: Date) {
        self.command = command
        self.token = token
        self.batchDeadline = batchDeadline
        self.callDeadline = callDeadline
        self.ingressAt = ingressAt
    }
}

/// 每个批处理器只属于一个物理所有者。它合并分别获准的轮次，
/// 持有 SQL 事务时不会再获取第二个 RoomRef。
public actor HostRoomReceiptBatcher: ReadReceiptBatchMetricsReading {
    private struct OperationKey: Hashable, Sendable {
        let actorUserID: UserID
        let operationID: ReadReceiptOperationID
    }

    private struct Pending: Sendable {
        let id: UUID
        let turn: GrantedRoomReceiptTurn
        let queuedAt: ContinuousClock.Instant
        let continuation: CheckedContinuation<RoomReceiptResult, any Error>
    }

    private struct InFlight {
        let work: Task<Void, Never>
        let deadlineTimer: Task<Void, Never>
    }

    private let configuration: RoomReceiptBatchConfiguration
    private let databaseWorkAdmission: DatabaseWorkAdmissionController?
    private let execute: @Sendable (ActorReadReceiptRecordBatchWire, RoomActivationWriteScope, [Date]) async throws -> ActorReadReceiptRecordBatchResultWire
    private var queue: [UUID] = []
    private var pending: [UUID: Pending] = [:]
    private var flushTask: Task<Void, Never>?
    private var flushGeneration: UInt64 = 0
    private var inFlight: [UUID: InFlight] = [:]
    private var completedBatches: UInt64 = 0
    private var completedRequests: UInt64 = 0
    private var maximumObservedBatchSize = 0
    private var queueFullRejections: UInt64 = 0
    private var cancelledPendingRequests: UInt64 = 0

    var pendingCount: Int { pending.count }
    var inFlightBatchCount: Int { inFlight.count }

    public func snapshot() -> ReadReceiptBatchMetricsSnapshot {
        .init(pendingRequests: pending.count, inFlightBatches: inFlight.count,
              completedBatches: completedBatches, completedRequests: completedRequests,
              maximumObservedBatchSize: maximumObservedBatchSize,
              queueFullRejections: queueFullRejections,
              cancelledPendingRequests: cancelledPendingRequests)
    }

    public init(executor: ActorRoomReceiptExecutor,
                configuration: RoomReceiptBatchConfiguration,
                databaseWorkAdmission: DatabaseWorkAdmissionController? = nil) {
        self.configuration = configuration
        self.databaseWorkAdmission = databaseWorkAdmission
        self.execute = { batch, scope, ingressTimes in
            try await executor.recordBatch(batch, scope: scope, ingressTimes: ingressTimes)
        }
    }

    // 确定性的执行器接入点允许测试队列、准入和取消，
    // 同时不削弱生产环境受激活围栏保护的初始化器。
    init(configuration: RoomReceiptBatchConfiguration,
         databaseWorkAdmission: DatabaseWorkAdmissionController? = nil,
         execute: @escaping @Sendable (ActorReadReceiptRecordBatchWire, RoomActivationWriteScope, [Date]) async throws -> ActorReadReceiptRecordBatchResultWire) {
        self.configuration = configuration
        self.databaseWorkAdmission = databaseWorkAdmission
        self.execute = execute
    }

    package func record(_ turn: GrantedRoomReceiptTurn) async throws -> RoomReceiptResult {
        guard turn.token.roomID == turn.command.roomID else {
            throw RoomActorStateError.activationChanged
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(.init(id: id, turn: turn, queuedAt: .now, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelPending(id) }
        }
    }

    private func enqueue(_ item: Pending) {
        guard !Task.isCancelled else {
            item.continuation.resume(throwing: RoomCallFailure.notAccepted(.cancelled))
            return
        }
        guard item.turn.callDeadline > .now else {
            item.continuation.resume(throwing: RoomCallFailure.notAccepted(.deadlineExceeded))
            return
        }
        guard pending.count < configuration.maximumPendingRequests else {
            queueFullRejections = Self.saturatingIncrement(queueFullRejections)
            item.continuation.resume(throwing: RoomCallFailure.notAccepted(.overloaded))
            return
        }
        pending[item.id] = item
        queue.append(item.id)
        dispatchAvailable(forceUnderfilled: false)
        scheduleFlush()
    }

    private func cancelPending(_ id: UUID) {
        guard let item = pending.removeValue(forKey: id) else {
            // 已分发批次持有数据库工作，直到结果结算。
            // 取消的调用方仍会收到已知结果或结果不明状态。
            return
        }
        cancelledPendingRequests = Self.saturatingIncrement(cancelledPendingRequests)
        item.continuation.resume(throwing: RoomCallFailure.notAccepted(.cancelled))
        compactQueue()
        scheduleFlush()
    }

    private func scheduleFlush() {
        flushTask?.cancel()
        flushTask = nil
        flushGeneration &+= 1
        guard !pending.isEmpty else { return }
        let generation = flushGeneration
        let deadline: ContinuousClock.Instant
        if inFlight.count == configuration.maximumInFlightBatches {
            deadline = pending.values.map(\.turn.callDeadline).min()!
        } else {
            deadline = pending.values.map {
                min($0.turn.batchDeadline, $0.turn.callDeadline,
                    $0.queuedAt + configuration.maximumDelay)
            }.min()!
        }
        flushTask = Task {
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            flush(generation: generation)
        }
    }

    private func flush(generation: UInt64) {
        guard generation == flushGeneration else { return }
        flushTask = nil
        dispatchAvailable(forceUnderfilled: true)
        scheduleFlush()
    }

    private func dispatchAvailable(forceUnderfilled: Bool) {
        expirePending()
        var allowUnderfilled = forceUnderfilled
        while inFlight.count < configuration.maximumInFlightBatches {
            guard pending.count >= configuration.maximumBatchSize ||
                  (allowUnderfilled && !pending.isEmpty) else { break }
            allowUnderfilled = false
            let selected = takeBatch()
            guard !selected.isEmpty else { break }
            maximumObservedBatchSize = max(maximumObservedBatchSize, selected.count)
            flushTask?.cancel()
            flushTask = nil
            flushGeneration &+= 1
            let batchID = UUID()
            let deadline = selected.map(\.turn.callDeadline).min()!
            let work = Task {
                let result: Result<[RoomReceiptResult], any Error>
                do {
                    let values = try await RoomSQLDeadline.withSelectedDeadline(deadline) {
                        try await perform(selected, deadline: deadline)
                    }
                    result = .success(values)
                } catch {
                    result = .failure(error)
                }
                complete(batchID: batchID, selected: selected, result: result)
            }
            let deadlineTimer = Task {
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                cancelInFlight(batchID)
            }
            inFlight[batchID] = .init(work: work, deadlineTimer: deadlineTimer)
        }
    }

    private func cancelInFlight(_ batchID: UUID) {
        // 取消会唤醒数据库准入，或关闭借用的 PostgreSQL 连接。
        // 工作结算前，工作器仍保持追踪状态。
        inFlight[batchID]?.work.cancel()
    }

    private func expirePending() {
        let expired = pending.values.filter { $0.turn.callDeadline <= .now }
        for item in expired {
            pending.removeValue(forKey: item.id)
            item.continuation.resume(throwing: RoomCallFailure.notAccepted(.deadlineExceeded))
        }
        if !expired.isEmpty { compactQueue() }
    }

    private func takeBatch() -> [Pending] {
        var selected: [Pending] = []
        var operations: Set<OperationKey> = []
        var tokens: [RoomID: RoomActivationToken] = [:]
        var remaining: [UUID] = []
        for id in queue {
            guard let item = pending[id] else { continue }
            let operation = OperationKey(actorUserID: item.turn.command.actorUserID,
                                         operationID: item.turn.command.operationID)
            let room = item.turn.command.roomID
            if selected.count < configuration.maximumBatchSize,
               !operations.contains(operation),
               tokens[room].map({ $0 == item.turn.token }) ?? true {
                selected.append(item)
                operations.insert(operation)
                tokens[room] = item.turn.token
                pending.removeValue(forKey: id)
            } else {
                remaining.append(id)
            }
        }
        queue = remaining
        return selected
    }

    private func perform(_ selected: [Pending], deadline: ContinuousClock.Instant) async throws -> [RoomReceiptResult] {
        guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        if let databaseWorkAdmission {
            switch await databaseWorkAdmission.acquire(.foregroundWrite, callerDeadline: deadline) {
            case .admitted: break
            case .rejected(.queueFull): throw RoomCallFailure.notAccepted(.overloaded)
            case .rejected(.timeout):
                throw RoomCallFailure.notAccepted(deadline <= .now ? .deadlineExceeded : .overloaded)
            case .cancelled:
                throw RoomCallFailure.notAccepted(deadline <= .now ? .deadlineExceeded : .cancelled)
            }
        }
        do {
            guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            let wires = selected.map { item -> ActorRecordReadReceiptWire in
                switch item.turn.command { case .record(let wire): return wire }
            }
            let batch = try ActorReadReceiptRecordBatchWire(requests: wires)
            var tokens: [RoomID: RoomActivationToken] = [:]
            for item in selected { tokens[item.turn.token.roomID] = item.turn.token }
            let scope = try RoomActivationWriteScope(tokens: Array(tokens.values))
            // 既有存储先在一个 SQL 事务中处理群组记录，
            // 再用后续事务处理私聊房间记录。若抛错，较早的记录可能已持久化；
            // 只有完整的结果序列才能证明本次选取中各项的结果。
            let results: ActorReadReceiptRecordBatchResultWire
            do { results = try await execute(batch, scope, selected.map(\.turn.ingressAt)) }
            catch { throw RoomCallFailure.outcomeUnknown }
            guard results.results.count == selected.count else {
                throw RoomCallFailure.outcomeUnknown
            }
            let values = results.results.map { value -> RoomReceiptResult in
                switch value {
                case .success(let outcome): return .record(outcome)
                case .failure(let error): return .recordFailure(.store(error))
                }
            }
            if let databaseWorkAdmission { await databaseWorkAdmission.release(.foregroundWrite) }
            return values
        } catch {
            if let databaseWorkAdmission { await databaseWorkAdmission.release(.foregroundWrite) }
            throw error
        }
    }

    private func complete(batchID: UUID, selected: [Pending],
                          result: Result<[RoomReceiptResult], any Error>) {
        inFlight.removeValue(forKey: batchID)?.deadlineTimer.cancel()
        completedBatches = Self.saturatingIncrement(completedBatches)
        completedRequests = Self.saturatingAdd(completedRequests, UInt64(selected.count))
        switch result {
        case .success(let values) where values.count == selected.count:
            for (item, value) in zip(selected, values) {
                if value == .recordFailure(.store(.ownerChanged)) {
                    item.continuation.resume(throwing: RoomActorStateError.activationChanged)
                } else {
                    item.continuation.resume(returning: value)
                }
            }
        case .success:
            for item in selected { item.continuation.resume(throwing: ActorRoomReceiptWireError.invalidResult) }
        case .failure(let error):
            for item in selected { item.continuation.resume(throwing: error) }
        }
        dispatchAvailable(forceUnderfilled: false)
        scheduleFlush()
    }

    private func compactQueue() {
        guard queue.count > pending.count * 2 + 64 else { return }
        queue.removeAll { pending[$0] == nil }
    }

    private static func saturatingIncrement(_ value: UInt64) -> UInt64 {
        value == .max ? .max : value + 1
    }

    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let sum = lhs.addingReportingOverflow(rhs)
        return sum.overflow ? .max : sum.partialValue
    }
}
