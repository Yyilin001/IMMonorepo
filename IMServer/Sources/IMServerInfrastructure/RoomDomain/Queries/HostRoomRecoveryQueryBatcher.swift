import IMServerApplication
import IMServerContracts
import Foundation
import Synchronization
import IMActorContracts
import IMCore

/// 每个实例只对应一个物理所有者数据库。它只合并宿主已批准的轮次，
/// 因此持有第一个房间的 SQL 围栏时，不会等待第二个房间的准入。
public actor HostRoomRecoveryQueryBatcher {
    public struct Configuration: Sendable, Equatable {
        public static let defaultMaximumInFlightBatches = 4
        public let maximumItems: Int
        public let maximumBytes: Int
        public let maximumResponseBytes: Int
        public let maximumPendingItems: Int
        public let maximumInFlightBatches: Int

        public init(maximumItems: Int = 100, maximumBytes: Int = 64 * 1024,
                    maximumResponseBytes: Int = 256 * 1024,
                    maximumPendingItems: Int = 400, maximumInFlightBatches: Int = Self.defaultMaximumInFlightBatches) throws {
            guard (1...100).contains(maximumItems), (256...1_048_576).contains(maximumBytes),
                  (1_024...4_194_304).contains(maximumResponseBytes),
                  maximumPendingItems > maximumItems, maximumPendingItems <= 10_000,
                  (1...64).contains(maximumInFlightBatches) else {
                throw ActorContractError.invalidConfiguration("room recovery query batcher")
            }
            self.maximumItems = maximumItems
            self.maximumBytes = maximumBytes
            self.maximumResponseBytes = maximumResponseBytes
            self.maximumPendingItems = maximumPendingItems
            self.maximumInFlightBatches = maximumInFlightBatches
        }
    }

    private enum Origin: Equatable, Sendable { case ordinary, authenticatedRecoveryCohort }
    private enum Kind: Hashable, Sendable { case state, latestVisible, pull, statesCohort }
    private enum Request: Sendable {
        case scalar(GrantedRoomReadTurn, Kind)
        case states([GrantedRoomReadTurn])
        case pull(GrantedRoomLogPull)
        var kind: Kind {
            switch self { case .scalar(_, let kind): kind; case .states: .statesCohort; case .pull: .pull }
        }
        var turns: [GrantedRoomReadTurn] {
            switch self { case .scalar(let turn, _): [turn]; case .states(let turns): turns; case .pull: [] }
        }
        var coalescingToken: RoomActivationToken? {
            switch self {
            case .pull(let item): item.token
            case .scalar(let turn, _): turn.token
            case .states: nil
            }
        }
        var latestVisibleViewer: UserID? {
            if case .scalar(let turn, .latestVisible) = self { return turn.actorUserID }
            return nil
        }
        var deadline: ContinuousClock.Instant {
            switch self { case .pull(let item): item.callDeadline; default: turns.map(\.callDeadline).min()! }
        }
        var due: ContinuousClock.Instant {
            switch self { case .states, .pull: .now; case .scalar(let turn, _): min(turn.batchDeadline, turn.callDeadline) }
        }
        var items: Int { if case .states(let turns) = self { return turns.count }; return 1 }
    }
    private enum Value: Sendable {
        case state(RoomStateReadResult)
        case latestVisible(RoomLatestVisibleResult)
        case states([RoomStateReadKey: Result<RoomStateReadResult, any Error>])
        case pull(RoomLogQueryResult)
    }
    private struct Pending: Sendable {
        let id: UUID
        let request: Request
        let origin: Origin
        let byteCount: Int
        let due: ContinuousClock.Instant
        let enqueued: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let admissionDeadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Value, any Error>
    }
    private struct Actual: Sendable {
        var items: [UUID: Pending]
        let started: ContinuousClock.Instant
        let observation: UUID
    }
    private struct ScheduledWake {
        let deadline: ContinuousClock.Instant
        let generation: UUID
        let task: Task<Void, Never>
    }
    public struct CollectorSnapshot: Sendable {
        public let pendingItems: Int
        public let retainedItems: Int
        public let retainedBytes: Int
        public let ordinaryRetainedItems: Int
        public let actualBatches: Int
        public let oldestQueuedMilliseconds: Double
        public let oldestActualMilliseconds: Double
        public let batchesStarted: UInt64
        public let itemsSelected: UInt64
        public let itemsSettled: UInt64
    }
    private let execute: @Sendable (RoomRecoveryQuery, [RoomActivationToken]) async throws -> RoomRecoveryResult
    private let executeStates: @Sendable ([GrantedRoomReadTurn]) async throws -> [RoomStateReadKey: Result<RoomStateReadResult, any Error>]
    private let executePulls: @Sendable ([GrantedRoomLogPull], Int, @escaping @Sendable ([UUID: Result<RoomLogQueryResult, any Error>]) async -> Void) async throws -> Void
    private let configuration: Configuration
    private let databaseWorkAdmission: DatabaseWorkAdmissionController?
    private let sqlContinuationMetrics: SendOperationBatchMetrics?
    private var pending: [Pending] = []
    private var actual: [UUID: Actual] = [:]
    private var cancelledActual: Set<UUID> = []
    private var nextOrigin: Origin = .authenticatedRecoveryCohort
    private var wake: ScheduledWake?
    private var closed = false
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var retainedItems = 0
    private var retainedBytes = 0
    private var ordinaryRetainedItems = 0
    private var ordinaryRetainedBytes = 0
    private var batchesStarted: UInt64 = 0
    private var itemsSelected: UInt64 = 0
    private var itemsSettled: UInt64 = 0
    internal var scheduledKeyCount: Int { wake == nil ? 0 : 1 }
    internal var pendingCount: Int { pending.reduce(0) { $0 + $1.request.items } }
    private nonisolated let observation = Mutex(BatchObservation())

    public func collectorSnapshot() -> CollectorSnapshot {
        let now = ContinuousClock.now
        return .init(pendingItems: pendingCount, retainedItems: retainedItems,
            retainedBytes: retainedBytes, ordinaryRetainedItems: ordinaryRetainedItems,
            actualBatches: actual.count,
            oldestQueuedMilliseconds: pending.map { Self.milliseconds($0.enqueued.duration(to: now)) }.max() ?? 0,
            oldestActualMilliseconds: actual.values.map { Self.milliseconds($0.started.duration(to: now)) }.max() ?? 0,
            batchesStarted: batchesStarted, itemsSelected: itemsSelected, itemsSettled: itemsSettled)
    }

    public nonisolated func pressureSnapshot() -> RoomRecoveryBatchPressureSnapshot {
        let now = ContinuousClock.now
        return observation.withLock { state in
            var result = state.completed
            result.oldestQueuedMilliseconds = state.oldestQueuedAt.map { Self.milliseconds($0.duration(to: now)) } ?? 0
            result.oldestActualMilliseconds = state.oldestActualAt.map { Self.milliseconds($0.duration(to: now)) } ?? 0
            for active in state.active.values {
                var item = result.purposes[active.purpose, default: .init()]
                item.inFlight += 1; item.items += active.items
                item.oldestMilliseconds = max(item.oldestMilliseconds, Self.milliseconds(active.started.duration(to: now)))
                result.purposes[active.purpose] = item
            }
            return result
        }
    }

    private func beginObservation(_ purpose: RoomRecoveryBatchPurpose, items: Int) -> UUID {
        let id = UUID(), now = ContinuousClock.now
        observation.withLock { state in
            state.active[id] = .init(purpose: purpose, items: items, started: now)
            var item = state.completed.purposes[purpose, default: .init()]
            item.started = Self.increment(item.started)
            state.completed.purposes[purpose] = item
        }
        return id
    }

    private func finishObservation(_ id: UUID) {
        let now = ContinuousClock.now
        observation.withLock { state in
            guard let active = state.active.removeValue(forKey: id) else { return }
            var item = state.completed.purposes[active.purpose, default: .init()]
            let duration = Self.milliseconds(active.started.duration(to: now))
            item.completed = Self.increment(item.completed)
            item.durationMillisecondsSum += duration
            item.durationMillisecondsMax = max(item.durationMillisecondsMax, duration)
            state.completed.purposes[active.purpose] = item
        }
    }

    private func recordBusy(_ purpose: RoomRecoveryBatchPurpose) {
        observation.withLock { state in
            var item = state.completed.purposes[purpose, default: .init()]
            item.busyBeforeAcquire = Self.increment(item.busyBeforeAcquire)
            state.completed.purposes[purpose] = item
        }
    }

    private nonisolated static func increment(_ value: UInt64) -> UInt64 { value == .max ? value : value + 1 }
    private nonisolated static func milliseconds(_ value: Duration) -> Double {
        let parts = value.components
        return max(0, Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1_000_000_000_000_000)
    }
    private struct BatchObservation: Sendable {
        struct Active: Sendable {
            let purpose: RoomRecoveryBatchPurpose
            var items: Int
            let started: ContinuousClock.Instant
        }
        var active: [UUID: Active] = [:]
        var completed = RoomRecoveryBatchPressureSnapshot()
        var oldestQueuedAt: ContinuousClock.Instant?
        var oldestActualAt: ContinuousClock.Instant?
    }

    // Mirror only bounded scalar accounting into the existing synchronous
    // physical-owner snapshot. No scrape awaits the collector actor, and age is
    // computed at scrape time from the immutable earliest owned start.
    private func synchronizeCollectorObservation() {
        var queued = 0
        var oldestQueued: ContinuousClock.Instant?
        for item in pending {
            queued += item.request.items
            oldestQueued = min(oldestQueued ?? item.enqueued, item.enqueued)
        }
        let oldestActual = actual.values.lazy.map(\.started).min()
        let retained = retainedItems, bytes = retainedBytes, ordinary = ordinaryRetainedItems
        let batches = actual.count, started = batchesStarted, selected = itemsSelected, settled = itemsSettled
        observation.withLock { state in
            state.completed.pendingItems = queued
            state.completed.retainedItems = retained
            state.completed.retainedBytes = bytes
            state.completed.ordinaryRetainedItems = ordinary
            state.completed.actualBatches = batches
            state.completed.batchesStarted = started
            state.completed.itemsSelected = selected
            state.completed.itemsSettled = settled
            state.oldestQueuedAt = oldestQueued; state.oldestActualAt = oldestActual
        }
    }

    public init(executor: ActorRoomQueryExecutor, configuration: Configuration,
                databaseWorkAdmission: DatabaseWorkAdmissionController? = nil,
                sqlContinuationMetrics: SendOperationBatchMetrics? = nil) {
        self.execute = { query, tokens in try await executor.recovery(query, tokens: tokens) }
        self.executeStates = { turns in try await executor.recoveryStates(turns) }
        self.executePulls = { items, bytes, settled in
            try await executor.pullSnapshots(items, maximumResponseBytes: bytes, onSettled: settled)
        }
        self.configuration = configuration
        self.databaseWorkAdmission = databaseWorkAdmission
        self.sqlContinuationMetrics = sqlContinuationMetrics
    }

    // 为准入和容量测试提供确定性的阶段屏障；
    // 生产构造始终提供上方受激活围栏保护的执行器。
    init(configuration: Configuration,
         databaseWorkAdmission: DatabaseWorkAdmissionController? = nil,
         sqlContinuationMetrics: SendOperationBatchMetrics? = nil,
         executeStates: @escaping @Sendable ([GrantedRoomReadTurn]) async throws -> [RoomStateReadKey: Result<RoomStateReadResult, any Error>],
         executePulls: @escaping @Sendable ([GrantedRoomLogPull], Int, @escaping @Sendable ([UUID: Result<RoomLogQueryResult, any Error>]) async -> Void) async throws -> Void = { _, _, _ in
             throw HostRoomRecoveryBatchError.corruptResult
         },
         execute: @escaping @Sendable (RoomRecoveryQuery, [RoomActivationToken]) async throws -> RoomRecoveryResult) {
        self.executeStates = executeStates
        self.executePulls = executePulls
        self.execute = execute
        self.configuration = configuration
        self.databaseWorkAdmission = databaseWorkAdmission
        self.sqlContinuationMetrics = sqlContinuationMetrics
    }

    // Existing single-viewer test fixtures keep their one-execution seam.
    // Production always supplies the true multi-viewer executor above.
    init(configuration: Configuration,
         databaseWorkAdmission: DatabaseWorkAdmissionController? = nil,
         sqlContinuationMetrics: SendOperationBatchMetrics? = nil,
         execute: @escaping @Sendable (RoomRecoveryQuery, [RoomActivationToken]) async throws -> RoomRecoveryResult) {
        self.init(configuration: configuration, databaseWorkAdmission: databaseWorkAdmission,
            sqlContinuationMetrics: sqlContinuationMetrics, executeStates: { turns in
                guard let viewer = turns.first?.actorUserID, turns.allSatisfy({ $0.actorUserID == viewer }) else {
                    throw HostRoomRecoveryBatchError.corruptResult
                }
                let rooms = Array(Set(turns.map { $0.token.roomID }))
                let tokens = rooms.map { room in turns.first(where: { $0.token.roomID == room })!.token }
                let wire = try ActorRoomRecoveryBatchQueryWire(roomIDs: rooms, actorUserID: viewer)
                let result = try await execute(.states(wire), tokens)
                guard case .states(let states) = result else {
                    if case .failure(let error) = result { throw error.domainValue() }
                    throw HostRoomRecoveryBatchError.corruptResult
                }
                let values = try states.domainValue(expectedRoomIDs: rooms)
                return Dictionary(uniqueKeysWithValues: values.map {
                    (RoomStateReadKey(roomID: $0.key, viewerUserID: viewer), .success($0.value))
                })
            }, execute: execute)
    }

    public func state(_ turn: GrantedRoomReadTurn) async throws -> RoomStateReadResult {
        guard case .state(let value) = try await accept(.scalar(turn, .state), origin: .ordinary) else {
            throw HostRoomRecoveryBatchError.corruptResult
        }
        return value
    }
    public func latestVisible(_ turn: GrantedRoomReadTurn) async throws -> RoomLatestVisibleResult {
        guard case .latestVisible(let value) = try await accept(.scalar(turn, .latestVisible), origin: .ordinary) else {
            throw HostRoomRecoveryBatchError.corruptResult
        }
        return value
    }
    /// Dedicated callback of the signed service recovery-batch Host admission.
    /// Ordinary user state requests enter `state`, never infer purpose from kind.
    package func states(_ turns: [GrantedRoomReadTurn]) async throws
        -> [RoomStateReadKey: Result<RoomStateReadResult, any Error>] {
        guard !turns.isEmpty, turns.count <= configuration.maximumItems,
              Set(turns.map { RoomStateReadKey(roomID: $0.token.roomID, viewerUserID: $0.actorUserID) }).count == turns.count else {
            throw HostRoomRecoveryBatchError.corruptResult
        }
        guard case .states(let value) = try await accept(.states(turns), origin: .authenticatedRecoveryCohort) else {
            throw HostRoomRecoveryBatchError.corruptResult
        }
        return value
    }
    package func pull(_ item: GrantedRoomLogPull) async throws -> RoomLogQueryResult {
        guard item.token.roomID == item.query.roomID else { throw HostRoomRecoveryBatchError.corruptResult }
        guard case .pull(let value) = try await accept(.pull(item), origin: .ordinary, id: item.id) else {
            throw HostRoomRecoveryBatchError.corruptResult
        }
        return value
    }

    // Each request owns one array header. Keep the existing per-entry and
    // identifier wrapper charges while reusing the typed token and pull costs.
    private static func turnInputBytes(_ turn: GrantedRoomReadTurn) -> Int {
        // Identifier stores either a UUID or an opaque String. Formatting a
        // UUID would charge a temporary string that the queue never retains.
        let valueBytes = turn.actorUserID.uuidValue == nil
            ? ActorPayloadBudget.textBytes(turn.actorUserID.rawValue) : 32
        return ActorPayloadBudget.sum(128, turn.token.actorRetainedBytes, valueBytes)
    }

    private func inputBytes(_ request: Request) -> Int {
        switch request {
        case .pull(let item):
            ActorPayloadBudget.sum(96, item.token.actorRetainedBytes, item.query.actorRetainedBytes)
        case .states(let turns):
            turns.reduce(32) { ActorPayloadBudget.sum($0, Self.turnInputBytes($1)) }
        case .scalar(let turn, _):
            ActorPayloadBudget.sum(32, Self.turnInputBytes(turn))
        }
    }

    private func accept(_ request: Request, origin: Origin, id: UUID = UUID()) async throws -> Value {
        let bytes = inputBytes(request), enqueued = ContinuousClock.now
        let due = request.due
        let deadline = RoomSQLDeadline.current.map { min($0, request.deadline) } ?? request.deadline
        let admissionDeadline = databaseWorkAdmission.map { min(deadline, enqueued + $0.maximumQueueWait) } ?? deadline
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(.init(id: id, request: request, origin: origin, byteCount: bytes,
                    due: min(due, admissionDeadline), enqueued: enqueued, deadline: deadline,
                    admissionDeadline: admissionDeadline, continuation: continuation))
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func purpose(_ request: Request) -> RoomRecoveryBatchPurpose {
        switch request { case .states: .statesCohort; case .pull: .purePull; case .scalar: .scalar }
    }
    private var maximumRetainedBytes: Int { configuration.maximumPendingItems * configuration.maximumBytes }
    private func enqueue(_ item: Pending) {
        guard !closed, !Task.isCancelled else { item.continuation.resume(throwing: CancellationError()); return }
        guard item.admissionDeadline > .now else {
            item.continuation.resume(throwing: queuedExpiry(item)); return
        }
        guard item.byteCount <= configuration.maximumBytes else {
            item.continuation.resume(throwing: HostRoomRecoveryBatchError.oversized); return
        }
        let ordinary = item.origin == .ordinary
        guard item.request.items <= configuration.maximumPendingItems - retainedItems,
              item.byteCount <= maximumRetainedBytes - retainedBytes,
              !ordinary || (item.request.items <= configuration.maximumPendingItems - configuration.maximumItems - ordinaryRetainedItems
                && item.byteCount <= maximumRetainedBytes - configuration.maximumBytes - ordinaryRetainedBytes) else {
            recordBusy(purpose(item.request)); item.continuation.resume(throwing: HostRoomRecoveryBatchError.busy); return
        }
        guard !pending.contains(where: { $0.id == item.id }), !actual.values.contains(where: { $0.items[item.id] != nil }) else {
            item.continuation.resume(throwing: HostRoomRecoveryBatchError.corruptResult); return
        }
        retainedItems += item.request.items; retainedBytes += item.byteCount
        if ordinary { ordinaryRetainedItems += item.request.items; ordinaryRetainedBytes += item.byteCount }
        pending.append(item)
        pump()
    }
    private func release(_ item: Pending) {
        retainedItems -= item.request.items; retainedBytes -= item.byteCount
        if item.origin == .ordinary { ordinaryRetainedItems -= item.request.items; ordinaryRetainedBytes -= item.byteCount }
    }
    private nonisolated static func add(_ value: UInt64, _ count: Int) -> UInt64 {
        let (sum, overflow) = value.addingReportingOverflow(UInt64(count)); return overflow ? .max : sum
    }
    private func queuedExpiry(_ item: Pending) -> any Error {
        if item.deadline <= .now { return HostRoomRecoveryBatchError.deadlineExceeded }
        return RoomCallFailure.notAccepted(.overloaded)
    }
    private func prune() {
        let now = ContinuousClock.now
        var expired: [Pending] = []
        pending.removeAll { item in
            guard item.admissionDeadline <= now else { return false }
            expired.append(item)
            return true
        }
        for item in expired {
            release(item)
            item.continuation.resume(throwing: queuedExpiry(item))
        }
    }

    private func selectedIndices(origin: Origin) -> [Int] {
        guard let head = pending.firstIndex(where: { $0.origin == origin }) else { return [] }
        let first = pending[head]
        // A signed coverage cohort already represents a complete batch.
        guard let firstToken = first.request.coalescingToken else { return [head] }
        let kind = first.request.kind, viewer = first.request.latestVisibleViewer
        var tokensByRoom = [firstToken.roomID: firstToken]
        var selected = [head], count = first.request.items, bytes = first.byteCount
        for index in (head + 1)..<pending.endIndex where pending[index].origin == origin {
            let next = pending[index]
            guard count + next.request.items <= configuration.maximumItems,
                  next.byteCount - 32 <= configuration.maximumBytes - bytes,
                  next.request.kind == kind,
                  next.request.latestVisibleViewer == viewer,
                  let token = next.request.coalescingToken,
                  tokensByRoom[token.roomID, default: token] == token else { break }
            tokensByRoom[token.roomID] = token
            selected.append(index)
            count += next.request.items
            bytes += next.byteCount - 32
        }
        return selected
    }
    private func isDue(_ indices: [Int], now: ContinuousClock.Instant) -> Bool {
        guard let head = indices.first else { return false }
        return pending[head].due <= now
            || indices.reduce(0) { $0 + pending[$1].request.items } >= configuration.maximumItems
    }
    private func pump() {
        defer { synchronizeCollectorObservation() }
        prune()
        guard !closed else { return }
        while actual.count < configuration.maximumInFlightBatches {
            let now = ContinuousClock.now
            let ordinary = selectedIndices(origin: .ordinary), coverage = selectedIndices(origin: .authenticatedRecoveryCohort)
            let ordinaryDue = isDue(ordinary, now: now), coverageDue = isDue(coverage, now: now)
            guard ordinaryDue || coverageDue else { break }
            let origin: Origin = ordinaryDue && coverageDue ? nextOrigin : (coverageDue ? .authenticatedRecoveryCohort : .ordinary)
            let indices = origin == .ordinary ? ordinary : coverage
            let selected = indices.map { pending[$0] }
            for index in indices.reversed() { pending.remove(at: index) }
            start(selected)
            nextOrigin = origin == .ordinary ? .authenticatedRecoveryCohort : .ordinary
        }
        scheduleWake()
    }
    private func scheduleWake() {
        guard !closed, var deadline = pending.lazy.map(\.admissionDeadline).min() else {
            wake?.task.cancel()
            wake = nil
            return
        }
        if actual.count < configuration.maximumInFlightBatches {
            for origin: Origin in [.ordinary, .authenticatedRecoveryCohort] {
                if let head = pending.first(where: { $0.origin == origin }) { deadline = min(deadline, head.due) }
            }
        }
        guard wake?.deadline != deadline else { return }
        wake?.task.cancel()
        let generation = UUID()
        let task = Task { [weak self, deadline] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            await self?.wakeIfCurrent(generation)
        }
        wake = .init(deadline: deadline, generation: generation, task: task)
    }
    private func wakeIfCurrent(_ generation: UUID) {
        guard wake?.generation == generation else { return }
        wake = nil
        pump()
    }
    private func start(_ items: [Pending]) {
        let id = UUID(), observed = beginObservation(purpose(items[0].request), items: items.reduce(0) { $0 + $1.request.items })
        actual[id] = .init(items: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }), started: .now, observation: observed)
        batchesStarted = Self.increment(batchesStarted)
        itemsSelected = Self.add(itemsSelected, items.reduce(0) { $0 + $1.request.items })
        let deadline = items.map { $0.deadline }.min()!
        synchronizeCollectorObservation()
        let metrics = sqlContinuationMetrics
        let admissionDeadline = items.map { $0.admissionDeadline }.min()!
        // A shared batch must not inherit a first caller's cancellation/TaskLocal
        // deadline. The selected original absolute budget is explicitly restored.
        Task.detached {
            await RoomSQLContinuationObservation.$metrics.withValue(metrics) {
                await RoomSQLDeadline.withSelectedDeadline(deadline) {
                    await self.run(items, batchID: id, admissionDeadline: admissionDeadline)
                }
            }
        }
    }
    private func settle(_ id: UUID, batchID: UUID, result: Result<Value, any Error>) {
        guard let item = actual[batchID]?.items.removeValue(forKey: id) else { return }
        itemsSettled = Self.add(itemsSettled, item.request.items)
        release(item)
        if let observed = actual[batchID]?.observation {
            observation.withLock { state in
                if var active = state.active[observed] {
                    active.items -= item.request.items; state.active[observed] = active
                }
            }
        }
        let cancelled = cancelledActual.remove(id) != nil
        switch result {
        case .failure(let error): item.continuation.resume(throwing: error)
        case .success(let value):
            if cancelled { item.continuation.resume(throwing: CancellationError()) }
            else if item.deadline <= .now { item.continuation.resume(throwing: HostRoomRecoveryBatchError.deadlineExceeded) }
            else { item.continuation.resume(returning: value) }
        }
    }
    private func settlePulls(_ outcomes: [UUID: Result<RoomLogQueryResult, any Error>], batchID: UUID) {
        for (id, result) in outcomes {
            guard let item = actual[batchID]?.items[id], case .pull(let grant) = item.request else { continue }
            switch result {
            case .success(.page(let page)) where page.roomID != grant.query.roomID:
                settle(id, batchID: batchID, result: .failure(HostRoomRecoveryBatchError.corruptResult))
            case .success(.subscription):
                settle(id, batchID: batchID, result: .failure(HostRoomRecoveryBatchError.corruptResult))
            default: settle(id, batchID: batchID, result: result.map(Value.pull))
            }
        }
        synchronizeCollectorObservation()
    }
    private func run(_ items: [Pending], batchID: UUID, admissionDeadline: ContinuousClock.Instant) async {
        let readPurpose: InteractiveReadAdmissionPurpose = items[0].origin == .authenticatedRecoveryCohort ? .coverageAuthorization : .ordinary
        do {
            try await withAdmittedRoomDatabaseWork(databaseWorkAdmission, workClass: .interactiveRead,
                callerDeadline: admissionDeadline, interactiveReadPurpose: readPurpose) {
                try await self.executeSelected(items, batchID: batchID)
            }
        } catch {
            for item in items { settle(item.id, batchID: batchID, result: .failure(error)) }
        }
        // Missing/duplicate executor outcomes never invent a success. Actual
        // callbacks remain owned through the executor's final return/throw.
        if let remaining = actual[batchID]?.items {
            for item in remaining.values { settle(item.id, batchID: batchID, result: .failure(HostRoomRecoveryBatchError.corruptResult)) }
        }
        if let finished = actual.removeValue(forKey: batchID) { finishObservation(finished.observation) }
        pump()
        if closed && actual.isEmpty {
            let waiters = drainWaiters; drainWaiters.removeAll(); for waiter in waiters { waiter.resume() }
        }
    }
    private func executeSelected(_ items: [Pending], batchID: UUID) async throws {
        switch items[0].request.kind {
        case .pull:
            let grants = items.compactMap { if case .pull(let grant) = $0.request { return grant }; return nil }
            guard grants.count == items.count else { throw HostRoomRecoveryBatchError.corruptResult }
            try await executePulls(grants, configuration.maximumResponseBytes) { outcomes in
                await self.settlePulls(outcomes, batchID: batchID)
            }
        case .state, .statesCohort:
            let turns = items.flatMap { $0.request.turns }
            let values = try await executeStates(turns)
            let keys = Set(turns.map { RoomStateReadKey(roomID: $0.token.roomID, viewerUserID: $0.actorUserID) })
            guard Set(values.keys) == keys else { throw HostRoomRecoveryBatchError.corruptResult }
            let largestFailure = try Self.maximumEncodedWireFailure()
            let replies = try turns.map { turn -> StateReplyBudgetEnvelope in
                let key = RoomStateReadKey(roomID: turn.token.roomID, viewerUserID: turn.actorUserID)
                switch values[key]! {
                case .success(let state):
                    if case .state(let value) = state, value.roomID != key.roomID { throw HostRoomRecoveryBatchError.corruptResult }
                    return .init(key: key, outcome: .response(.recovery(.state(.init(state)))))
                case .failure: return .init(key: key, outcome: .failure(largestFailure))
                }
            }
            guard ActorPayloadBudget.retainedBytes(of: replies) <= configuration.maximumResponseBytes else { throw HostRoomRecoveryBatchError.oversized }
            for item in items {
                if case .states(let original) = item.request {
                    var outcomes = values
                    for turn in original where turn.callDeadline <= .now {
                        let key = RoomStateReadKey(roomID: turn.token.roomID, viewerUserID: turn.actorUserID)
                        if case .success? = outcomes[key] { outcomes[key] = .failure(HostRoomRecoveryBatchError.deadlineExceeded) }
                    }
                    settle(item.id, batchID: batchID, result: .success(.states(outcomes)))
                } else if let turn = item.request.turns.first {
                    let key = RoomStateReadKey(roomID: turn.token.roomID, viewerUserID: turn.actorUserID)
                    settle(item.id, batchID: batchID, result: values[key]!.map(Value.state))
                }
            }
        case .latestVisible:
            let turns = items.flatMap { $0.request.turns }, rooms = Array(Set(items.flatMap { $0.request.turns.map { $0.token.roomID } }))
            let tokens = rooms.map { room in turns.first { $0.token.roomID == room }!.token }
            let query = try ActorRoomRecoveryBatchQueryWire(roomIDs: rooms, actorUserID: turns[0].actorUserID)
            let result = try await execute(.latestVisible(query), tokens)
            guard ActorPayloadBudget.retainedBytes(of: result) <= configuration.maximumResponseBytes else { throw HostRoomRecoveryBatchError.oversized }
            switch result {
            case .latestVisible(let batch):
                let values = try batch.domainValue(expectedRoomIDs: rooms)
                for item in items {
                    guard let value = values[item.request.turns[0].token.roomID] else { throw HostRoomRecoveryBatchError.corruptResult }
                    settle(item.id, batchID: batchID, result: .success(.latestVisible(value)))
                }
            case .failure(let error): throw error.domainValue()
            default: throw HostRoomRecoveryBatchError.corruptResult
            }
        }
    }
    private func cancel(_ id: UUID) {
        if let index = pending.firstIndex(where: { $0.id == id }) {
            let item = pending.remove(at: index); release(item)
            item.continuation.resume(throwing: CancellationError()); pump()
        } else if actual.values.contains(where: { $0.items[id] != nil }) { cancelledActual.insert(id) }
    }
    public func shutdown() async {
        closed = true
        wake?.task.cancel()
        wake = nil
        let queued = pending; pending.removeAll()
        for item in queued { release(item); item.continuation.resume(throwing: CancellationError()) }
        synchronizeCollectorObservation()
        guard !actual.isEmpty else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    private struct StateReplyBudgetEnvelope: Encodable {
        let key: RoomStateReadKey
        let outcome: Outcome
        enum Outcome: Encodable {
            case response(RoomResponse)
            case failure(RoomCallFailure)
        }
    }

    /// Complete currently closed wire failure vocabulary. Encoding the actual
    /// envelope avoids an assumed byte bound for arbitrary Error values.
    private static func maximumEncodedWireFailure() throws -> RoomCallFailure {
        let reasons: [RoomFailureReason] = [.staleActivation, .notReady, .retired, .authorityLost,
            .unavailable, .overloaded, .deadlineExceeded, .cancelled, .notFound,
            .forbidden, .invalidRequest, .unsupportedVersion, .idempotencyConflict]
        let failures: [RoomCallFailure] = [.outcomeUnknown] + reasons.flatMap {
            [.notAccepted($0), .rolledBack($0)]
        }
        var largest = RoomCallFailure.outcomeUnknown
        var maximum = 0
        for failure in failures {
            let bytes = ActorPayloadBudget.retainedBytes(of: StateReplyBudgetEnvelope.Outcome.failure(failure))
            if bytes > maximum { maximum = bytes; largest = failure }
        }
        return largest
    }

}
