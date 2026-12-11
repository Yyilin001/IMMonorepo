import Foundation
import IMActorContracts
import IMCore
import IMServerApplication
import IMServerContracts
import Synchronization

/// One bounded, fair room buffer per physical message-write pool. Fixed workers
/// hold real connections and execute independent room turns on those connections'
/// EventLoops. No per-turn connection request or settlement task is created.
package final class PhysicalSendDispatcher: Sendable {
    private typealias MessageResult = Result<[RoomMessagingResult], any Error>
    private enum Reply: Sendable {
        case settled(MessageResult)
        case finishRoom(MessageResult, @Sendable () async -> Void)
        case finishCommittedRoom(ScheduledSendOutcome)
    }
    private struct Pending: Sendable {
        let id: UUID
        let roomID: RoomID
        let prepared: PreparedMessageSendBatch
        let items: Int
        let bytes: Int
        let deadline: ContinuousClock.Instant
        let enqueuedAt: ContinuousClock.Instant
        let trace: SendPathTrace?
        let continuation: CheckedContinuation<Reply, any Error>
    }
    private struct Selection: Sendable {
        let pending: Pending
        let idleSince: ContinuousClock.Instant?
        let readySince: ContinuousClock.Instant?
        let claimedAt: ContinuousClock.Instant
    }
    private enum Work: Sendable {
        case single(Selection)
        case group([Selection], ScheduledGroupExecution)
    }
    private enum Read: Sendable { case work(Work), wait, closed }
    private enum WorkerPhase { case acquiring, idle, executing }
    private final class Worker {
        let root = SendDispatchRoot()
        var phase: WorkerPhase = .acquiring
        var connectionClosed = false
        var idleSince: ContinuousClock.Instant?
        var readySince: ContinuousClock.Instant?
        var readers: [UUID: CheckedContinuation<Work?, Never>] = [:]
        var executingTurns = 0
        var busySince: ContinuousClock.Instant?
    }
    private let state: Mutex<State>
    private let preparationStore: PostgresMessageSendOperationStore
    init(store: PostgresMessageSendOperationStore,
        configuration: SendOperationSchedulingConfiguration,
        maximumRetainedBytes: Int, capacity: Int,
        borrow: @escaping ScheduledSendConnection,
        executeGroup: ScheduledGroupExecution? = nil,
        execute: @escaping ScheduledSendExecution) {
        preparationStore = store
        state = Mutex(State(configuration: configuration,
            maximumRetainedBytes: maximumRetainedBytes, capacity: capacity,
            borrow: borrow, executeGroup: executeGroup, execute: execute))
        state.withLock { $0.owner = self }
    }
    private func update<R: Sendable>(trace: SendPathTrace? = nil, _ body: (State) throws -> R) rethrows -> R {
        let lockRequestedAt = trace.map { _ in ContinuousClock.now }
        var lockAcquiredAt: ContinuousClock.Instant?
        defer {
            if let lockRequestedAt, let lockAcquiredAt {
                trace?.record("owner_dispatcher_enqueue_lock_wait", from: lockRequestedAt, to: lockAcquiredAt)
            }
        }
        let (result, effects) = try state.withLock { value in
            if lockRequestedAt != nil { lockAcquiredAt = .now }
            let result = try body(value)
            let effects = value.effects
            // Transfer the buffer to the caller. Keeping its capacity here
            // would allocate a replacement while the copied buffer is retained.
            value.effects = []
            return (result, effects)
        }
        for effect in effects { effect() }
        return result
    }
    func execute(_ prepared: PreparedMessageSendBatch) async throws -> [RoomMessagingResult] {
        try Task.checkCancellation()
        let prepared = try preparationStore.preparingScheduledCommandPlan(prepared)
        let replay = Result { try preparationStore.replayedPreparedBatch(prepared) }
        let id = UUID(), trace = SendPathTrace.current
        let deadline = min(RoomSQLDeadline.current ?? prepared.originalDeadline, prepared.originalDeadline)
        return try await withTaskCancellationHandler {
            let reply: Reply = try await withCheckedThrowingContinuation { continuation in
                do {
                    try update(trace: trace) { try $0.enqueue(prepared, replay: replay, id: id, deadline: deadline,
                        trace: trace, continuation: continuation) }
                } catch { continuation.resume(throwing: error) }
            }
            switch reply {
            case .settled(let result):
                return try result.get()
            case .finishRoom(let result, let finish):
                let started = ContinuousClock.now
                await finish()
                trace?.record("post_commit_finalization", from: started)
                update { $0.roomCompleted(id) }
                return try result.get()
            case .finishCommittedRoom(let outcome):
                let started = ContinuousClock.now
                outcome.finalize()
                trace?.record("post_commit_finalization", from: started)
                update { $0.roomCompleted(id) }
                return try outcome.result.get()
            }
        } onCancel: { self.update { $0.cancelQueued(id: id, roomID: prepared.activationToken.roomID) } }
    }
    private static func checked(_ result: MessageResult, items: Int) -> MessageResult {
        if case .success(let values) = result, values.count != items { return .failure(RoomCallFailure.outcomeUnknown) }
        return result
    }
    func shutdown() async {
        await withCheckedContinuation { continuation in update { $0.close(continuation) } }
    }
    func requestShutdown() { update { $0.close(nil) } }
    func metrics() -> SendOperationOwnerMetricsSnapshot { update { $0.snapshot() } }
    func pressureSnapshot() -> (retainedItems: Int, retainedBytes: Int, queuedTurns: Int,
        inFlightBatches: Int, occupiedRooms: Int, closed: Bool, drainingWaiters: Int) {
        update { ($0.retainedItems, $0.retainedBytes, $0.queuedTurns,
            $0.active.count, $0.occupiedRooms.count, $0.closed, $0.drainWaiters.count) }
    }
    private func flushIfCurrent(_ generation: UUID) { update { $0.flushIfCurrent(generation) } }
    private func nextWork(workerID: UUID, laneID: UUID) async -> Work? {
        // Accumulated work stays on the connection task's running stack. A
        // continuation is needed only when there is no executable room.
        switch update({ $0.take(workerID) }) {
        case .work(let work): return work
        case .closed: return nil
        case .wait:
            return await withCheckedContinuation { continuation in
                update { value in
                    switch value.take(workerID) {
                    case .work(let work): value.effects.append { continuation.resume(returning: work) }
                    case .closed: value.effects.append { continuation.resume(returning: nil) }
                    case .wait: value.workers[workerID]!.readers[laneID] = continuation
                    }
                }
            }
        }
    }
    private func runLane(workerID: UUID, laneID: UUID, executor: OwnerConnectionExecutor,
        execute: @escaping ScheduledSendExecution) async -> Bool {
        while let work = await nextWork(workerID: workerID, laneID: laneID) {
            var reusable: Bool
            switch work {
            case .group(let group, let executeGroup):
                let selectedAt = ContinuousClock.now
                let timelines = group.map { timeline(for: $0) }
                let outcomes: [ScheduledSendOutcome]?
                do {
                    let deadline = group.map { $0.pending.deadline }.min()!
                    outcomes = try await RoomSQLDeadline.withDeadline(deadline) {
                        guard executor.isUsable() else { throw RoomCallFailure.notAccepted(.unavailable) }
                        return try await OwnerConnectionTimeline.$current.withValue(timelines[0]) {
                            try await executeGroup(executor.makeTurn(), group.map { $0.pending.prepared })
                        }
                    }
                } catch {
                    outcomes = group.map { _ in .init(result: .failure(error), finalize: {}) }
                }
                if let outcomes {
                    reusable = executor.independentlySettledTurns ? executor.isUsable() : await executor.confirmIdle()
                    precondition(outcomes.count == group.count)
                    if let first = outcomes.first, case .success = first.result {
                        let committed = ContinuousClock.now
                        timelines[0].record(.ownerCrossRoomHeadToCommit, from: group[0].pending.enqueuedAt, to: committed)
                        timelines[0].record(.ownerCrossRoomExecute, from: selectedAt, to: committed)
                    }
                    update { state in
                        for (index, selection) in group.enumerated() {
                            let pending = selection.pending
                            let outcome = outcomes[index]
                            let reply = ScheduledSendOutcome(
                                result: Self.checked(outcome.result, items: pending.items),
                                finalize: outcome.finalize)
                            state.finishedWrite(workerID: workerID, id: pending.id, timeline: timelines[index])
                            // The room remains occupied until its own committed state is published.
                            state.effects.append { pending.continuation.resume(returning: .finishCommittedRoom(reply)) }
                        }
                    }
                } else {
                    // Only ineligible work or a proven rollback can return here.
                    reusable = true
                    for (item, timeline) in zip(group, timelines) {
                        reusable = await runSingle(item, timeline: timeline, workerID: workerID, executor: executor, execute: execute) && reusable
                    }
                }
            case .single(let selection):
                reusable = await runSingle(selection, timeline: timeline(for: selection), workerID: workerID, executor: executor, execute: execute)
            }
            if !reusable {
                self.update { value in
                    guard let worker = value.workers[workerID] else { return }
                    worker.connectionClosed = true
                    let readers = Array(worker.readers.values)
                    worker.readers.removeAll()
                    for reader in readers { value.effects.append { reader.resume(returning: nil) } }
                }
                return false
            }
        }
        return true
    }
    private func timeline(for selection: Selection) -> OwnerConnectionTimeline {
        let pending = selection.pending
        let timeline = OwnerConnectionTimeline()
        timeline.configure(self.preparationStore.scheduledSendMetrics)
        let selectedAt = ContinuousClock.now
        if let idle = selection.idleSince { timeline.record(.ownerWorkerIdle, from: idle, to: selectedAt) }
        if let ready = selection.readySince { timeline.record(.ownerWorkerDispatchGap, from: ready, to: selectedAt) }
        timeline.mark("driver_entered", at: selectedAt)
        timeline.record(.ownerReadyWait, from: pending.enqueuedAt, to: selectedAt)
        timeline.attach(trace: pending.trace, enqueuedAt: pending.enqueuedAt)
        pending.trace?.record("owner_dispatcher_queue_to_claim", from: pending.enqueuedAt, to: selection.claimedAt)
        pending.trace?.record("owner_dispatcher_claim_to_worker", from: selection.claimedAt, to: selectedAt)
        return timeline
    }
    private func runSingle(_ selection: Selection, timeline: OwnerConnectionTimeline, workerID: UUID,
        executor: OwnerConnectionExecutor, execute: @escaping ScheduledSendExecution) async -> Bool {
        let pending = selection.pending
        let turn = executor.makeTurn()
        let result: Result<[RoomMessagingResult], any Error>
        do {
            result = .success(try await SendPathTrace.$current.withValue(pending.trace) {
                try await OwnerConnectionTimeline.$current.withValue(timeline) {
                    try await RoomSQLDeadline.withDeadline(pending.deadline) {
                        guard executor.isUsable() else { throw RoomCallFailure.notAccepted(.unavailable) }
                        return try await execute(turn, pending.prepared)
                    }
                }
            })
        } catch { result = .failure(error) }
        let reusable = executor.independentlySettledTurns ? executor.isUsable() : await executor.confirmIdle()
        self.update { value in
            value.finishedWrite(workerID: workerID, id: pending.id, timeline: timeline)
            let checked = Self.checked(result, items: pending.items)
            value.effects.append { pending.continuation.resume(returning: .finishRoom(checked, turn.finalize)) }
        }
        return reusable
    }
    private func runWorker(_ id: UUID) async {
        let (borrow, execute) = update { ($0.borrow, $0.execute) }
        while update({ !$0.closed }) && !Task.isCancelled {
            update { $0.workers[id]?.phase = .acquiring }
            let entered = Mutex(false)
            do {
                // Startup/replace only. Actual pool acquisition still has its
                // bounded timeout; no message supplies a worker lifetime budget.
                try await borrow(.now + .seconds(30)) { executor in
                    entered.withLock { $0 = true }
                    self.update { value in
                        guard let worker = value.workers[id] else { return }
                        worker.phase = .idle
                        worker.connectionClosed = false
                        worker.idleSince = .now
                        if !value.readyRooms.isEmpty { worker.readySince = .now }
                        value.connectionsOpened = State.add(value.connectionsOpened, 1)
                    }
                    let disarm = executor.observeClose {
                        self.update { value in
                            guard let worker = value.workers[id] else { return }
                            worker.connectionClosed = true
                            let readers = Array(worker.readers.values)
                            worker.readers.removeAll()
                            for reader in readers { value.effects.append { reader.resume(returning: nil) } }
                        }
                    }
                    defer { disarm() }
                    let depth = executor.independentlySettledTurns ? self.update { $0.configuration.pipelineDepth } : 1
                    let healthy: Bool
                    if depth == 1 {
                        healthy = await self.runLane(workerID: id, laneID: UUID(), executor: executor, execute: execute)
                    } else {
                        healthy = await withTaskGroup(of: Bool.self) { group in
                            for _ in 0..<depth {
                                group.addTask(executorPreference: executor.taskExecutor) {
                                    await self.runLane(workerID: id, laneID: UUID(), executor: executor, execute: execute)
                                }
                            }
                            var allHealthy = true
                            for await result in group { allHealthy = result && allHealthy }
                            return allHealthy
                        }
                    }
                    if !healthy { throw RoomCallFailure.notAccepted(.unavailable) }
                    if !self.update({ $0.closed }) && !executor.isUsable() {
                        throw RoomCallFailure.notAccepted(.unavailable)
                    }
                }
            } catch {
                update { value in
                    value.workers[id]?.phase = .acquiring
                    value.connectionsLost = State.add(value.connectionsLost, 1)
                    if !entered.withLock({ $0 }) { value.rejectOneForAcquisition(error) }
                }
                if !update({ $0.closed }) && !Task.isCancelled {
                    // Prevent failed connection establishment from spinning.
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
                }
            }
        }
        update { value in
            for reader in value.workers[id]?.readers.values ?? [:].values { value.effects.append { reader.resume(returning: nil) } }
            value.workers[id] = nil
            value.finishDrainIfSettled()
        }
    }
    private final class State {
        weak var owner: PhysicalSendDispatcher?
        var effects: [@Sendable () -> Void] = []
        let configuration: SendOperationSchedulingConfiguration
        let maximumRetainedBytes: Int
        let capacity: Int
        let borrow: ScheduledSendConnection
        let executeGroup: ScheduledGroupExecution?
        let execute: ScheduledSendExecution
        var workers: [UUID: Worker] = [:]
        var workersStarted = false
        var connectionsOpened: UInt64 = 0
        var connectionsLost: UInt64 = 0
        var queues: [RoomID: IndexedFIFO<UUID, Pending>] = [:]
        var readyRooms = IndexedFIFO<RoomID, RoomID>()
        var occupiedRooms: Set<RoomID> = []
        var active: [UUID: Pending] = [:]
        var finalizing: Set<UUID> = []
        var deficits: [RoomID: Int] = [:]
        var nextQueuedDeadline: ContinuousClock.Instant?
        var batchesStarted: UInt64 = 0
        var batchesCompleted: UInt64 = 0
        var commandsSubmitted: UInt64 = 0
        var largestBatch = 0
        var largestRoomGroup = 0
        var retainedTurns = 0
        var queuedTurns: Int { retainedTurns - active.count }
        var retainedItems = 0
        var retainedBytes = 0
        var roomUsage: [RoomID: (items: Int, bytes: Int)] = [:]
        var flushTask: SendDispatchRoot?
        var flushGeneration: UUID?
        var flushWake: ContinuousClock.Instant?
        var lingerDeadline: ContinuousClock.Instant?
        var queueExpirations: UInt64 = 0
        var closed = false
        var drainWaiters: [CheckedContinuation<Void, Never>] = []
        init(configuration: SendOperationSchedulingConfiguration,
            maximumRetainedBytes: Int, capacity: Int,
            borrow: @escaping ScheduledSendConnection, executeGroup: ScheduledGroupExecution?,
            execute: @escaping ScheduledSendExecution) {
            self.configuration = configuration
            self.maximumRetainedBytes = maximumRetainedBytes
            self.capacity = max(1, min(configuration.maximumPendingRequests, capacity))
            self.borrow = borrow; self.execute = execute
            self.executeGroup = configuration.maximumCrossRoomMessages > 1 ? executeGroup : nil
        }
        func enqueue(_ prepared: PreparedMessageSendBatch, replay: Result<[RoomMessagingResult]?, any Error>, id: UUID,
            deadline: ContinuousClock.Instant, trace: SendPathTrace?,
            continuation: CheckedContinuation<Reply, any Error>) throws {
            guard !Task.isCancelled else { throw RoomCallFailure.notAccepted(.cancelled) }
            guard !closed else { throw RoomCallFailure.notAccepted(.retired) }
            guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            if let replay = try replay.get() {
                effects.append { continuation.resume(returning: .settled(.success(replay))) }
                return
            }
            let items = prepared.commandPayload.count, bytes = prepared.retainedByteBudget
            let roomID = prepared.activationToken.roomID, usage = roomUsage[roomID] ?? (0, 0)
            guard items > 0, items <= 256 else { throw RoomCallFailure.notAccepted(.invalidRequest) }
            guard items <= configuration.maximumPendingRequests - retainedItems,
                bytes <= maximumRetainedBytes - retainedBytes,
                items <= max(256, configuration.maximumPendingRequests / 4) - usage.items,
                bytes <= max(1, max(maximumRetainedBytes / 4,
                    maximumRetainedBytes / configuration.maximumPendingRequests)) - usage.bytes
            else { throw RoomCallFailure.notAccepted(.overloaded) }
            let empty = queues[roomID, default: .init()].isEmpty
            queues[roomID, default: .init()].append(.init(id: id, roomID: roomID, prepared: prepared,
                items: items, bytes: bytes, deadline: deadline, enqueuedAt: .now,
                trace: trace, continuation: continuation), key: id)
            retainedTurns += 1
            retainedItems += items; retainedBytes += bytes
            roomUsage[roomID] = (usage.items + items, usage.bytes + bytes)
            nextQueuedDeadline = min(nextQueuedDeadline ?? deadline, deadline)
            if empty && !occupiedRooms.contains(roomID) { readyRooms.append(roomID, key: roomID) }
            if !workersStarted {
                workersStarted = true
                for _ in 0..<capacity {
                    let id = UUID(), worker = Worker(), dispatcher = owner!
                    workers[id] = worker
                    let root = worker.root
                    effects.append { root.start { await dispatcher.runWorker(id) } }
                }
            }
            schedule()
        }
        private func shouldHoldForLinger(now: ContinuousClock.Instant) -> Bool {
            let lingerMs = configuration.crossRoomLingerMilliseconds
            guard lingerMs > 0, executeGroup != nil, !readyRooms.isEmpty else {
                lingerDeadline = nil
                return false
            }
            if readyRooms.count >= configuration.maximumCrossRoomMessages {
                lingerDeadline = nil
                return false
            }
            let deadline = lingerDeadline ?? (now + .milliseconds(lingerMs))
            lingerDeadline = deadline
            if let nextQueuedDeadline, nextQueuedDeadline <= now + .milliseconds(10) {
                lingerDeadline = nil
                return false
            }
            if now >= deadline {
                lingerDeadline = nil
                return false
            }
            return true
        }
        func take(_ id: UUID, prune: Bool = true) -> Read {
            guard !closed, let worker = workers[id], !worker.connectionClosed else { return .closed }
            if prune {
                let now = ContinuousClock.now
                _ = pruneExpiredQueued(now: now)
                if shouldHoldForLinger(now: now) {
                    armTimer(now: now)
                    return .wait
                }
            }
            guard let room = nextReadyRoom(), let selection = claim(room, worker: worker) else { return .wait }
            // Claim the ready batch before waking the connection lane. Other
            // lanes cannot take its eligible rooms between these claims.
            if let executeGroup, selection.pending.prepared.canCombineRoomTurn,
               let group = selectGroup(starting: selection, worker: worker) {
                return .work(.group(group, executeGroup))
            }
            return .work(.single(selection))
        }

        private func claim(_ room: RoomID, worker: Worker) -> Selection? {
            guard var queue = queues.removeValue(forKey: room),
                  let pending = queue.removeFirst() else { return nil }
            let claimedAt = ContinuousClock.now
            worker.phase = .executing
            worker.executingTurns += 1
            if worker.busySince == nil { worker.busySince = .now }
            queues[room] = queue.isEmpty ? nil : queue
            occupiedRooms.insert(room)
            active[pending.id] = pending
            batchesStarted = Self.add(batchesStarted, 1)
            commandsSubmitted = Self.add(commandsSubmitted, UInt64(pending.items))
            largestBatch = max(largestBatch, pending.items)
            // Claim timing with the turn so another pipeline lane cannot take
            // this worker's observation before the selected lane resumes.
            let selection = Selection(pending: pending, idleSince: worker.idleSince, readySince: worker.readySince,
                claimedAt: claimedAt)
            worker.idleSince = nil; worker.readySince = nil
            return selection
        }
        private func selectGroup(starting first: Selection, worker: Worker) -> [Selection]? {
            let limit = configuration.maximumCrossRoomMessages
            let byteLimit = SendOperationSchedulingConfiguration.maximumCrossRoomBytes
            let cutoff = ContinuousClock.now + .milliseconds(5)
            var items = first.pending.items
            var bytes = first.pending.bytes
            guard items < limit, bytes < byteLimit, first.pending.deadline > cutoff else { return nil }
            var group = [first]
            // Bounded lookahead leaves skipped rooms in FIFO order and keeps work under the lock bounded.
            var candidate = readyRooms.first
            for _ in 0..<limit {
                guard let room = candidate, items < limit, bytes < byteLimit else { break }
                candidate = readyRooms.next(after: room)
                guard let head = queues[room]?.first,
                      head.items <= limit - items, head.bytes <= byteLimit - bytes,
                      head.deadline > cutoff, head.prepared.canCombineRoomTurn,
                      head.prepared.activationToken.owner.shardID == first.pending.prepared.activationToken.owner.shardID
                else { continue }
                guard let next = claim(room, worker: worker) else { break }
                readyRooms.remove(room)
                deficits[room] = max(0, min(512, (deficits[room] ?? 0) + 32)
                    - min(256, head.items + min(256, head.bytes / 4096)))
                group.append(next)
                items += next.pending.items
                bytes += next.pending.bytes
            }
            largestRoomGroup = max(largestRoomGroup, group.count)
            return group.count > 1 ? group : nil
        }
        private func wakeReaders() {
            let now = ContinuousClock.now
            if !readyRooms.isEmpty {
                for worker in workers.values where worker.phase == .idle && worker.readySince == nil {
                    worker.readySince = now
                }
            }
            // Fill idle connections before adding a second protocol cycle to
            // an executing connection. Otherwise dictionary iteration can pin
            // a room behind another SQL while a physical connection sits idle.
            dispatch: while !readyRooms.isEmpty {
                var selected: (id: UUID, worker: Worker, lane: UUID, reader: CheckedContinuation<Work?, Never>)?
                for (id, worker) in workers {
                    guard let (lane, reader) = worker.readers.first else { continue }
                    if selected == nil || worker.executingTurns < selected!.worker.executingTurns {
                        selected = (id, worker, lane, reader)
                    }
                }
                guard let selected else { break }
                let reader = selected.reader
                switch take(selected.id, prune: false) {
                case .work(let work):
                    selected.worker.readers[selected.lane] = nil
                    effects.append { reader.resume(returning: work) }
                case .closed:
                    selected.worker.readers[selected.lane] = nil
                    effects.append { reader.resume(returning: nil) }
                case .wait: break dispatch
                }
            }
            if readyRooms.isEmpty {
                for worker in workers.values where worker.phase == .idle { worker.readySince = nil }
            }
        }
        func finishedWrite(workerID: UUID, id: UUID, timeline: OwnerConnectionTimeline) {
            finalizing.insert(id)
            if let worker = workers[workerID] {
                worker.executingTurns -= 1
                if worker.executingTurns == 0 {
                    let ended = ContinuousClock.now
                    if let start = worker.busySince { effects.append { timeline.record(.ownerWorkerBusy, from: start, to: ended) } }
                    worker.busySince = nil
                    worker.phase = .idle; worker.idleSince = ended
                    worker.readySince = readyRooms.isEmpty ? nil : ended
                }
            }
        }
        func roomCompleted(_ id: UUID) {
            guard let pending = active.removeValue(forKey: id) else { return }
            finalizing.remove(id)
            occupiedRooms.remove(pending.roomID)
            release(pending)
            batchesCompleted = Self.add(batchesCompleted, 1)
            if !closed && queues[pending.roomID]?.isEmpty == false {
                readyRooms.append(pending.roomID, key: pending.roomID)
                schedule()
            }
            finishDrainIfSettled()
        }
        func rejectOneForAcquisition(_ error: any Error) {
            guard !closed else { return }
            _ = pruneExpiredQueued(now: .now)
            guard let room = nextReadyRoom(), var queue = queues.removeValue(forKey: room),
                let pending = queue.removeFirst() else { return }
            queues[room] = queue.isEmpty ? nil : queue
            release(pending)
            let failure: any Error
            if let loan = error as? PhysicalDatabaseLoanFailure {
                switch loan {
                case .queueFull, .timedOut: failure = RoomCallFailure.notAccepted(.overloaded)
                case .cancelled: failure = RoomCallFailure.notAccepted(.cancelled)
                case .closed: failure = RoomCallFailure.notAccepted(.unavailable)
                case .invalidPolicy: failure = loan
                }
            } else { failure = error }
            effects.append { pending.continuation.resume(throwing: failure) }
            if !queue.isEmpty { readyRooms.append(room, key: room) }
            schedule()
        }
        func cancelQueued(id: UUID, roomID: RoomID) {
            guard var queue = queues.removeValue(forKey: roomID) else { return }
            guard let pending = queue.remove(id) else { queues[roomID] = queue; return }
            queues[roomID] = queue.isEmpty ? nil : queue
            if queue.isEmpty { readyRooms.remove(roomID) }
            release(pending)
            effects.append { pending.continuation.resume(throwing: RoomCallFailure.notAccepted(.cancelled)) }
            schedule()
        }
        private func cancelTimer() { if let timer = flushTask { effects.append { timer.cancel() } } }
        private func armTimer(now: ContinuousClock.Instant) {
            let expiryWake = pruneExpiredQueued(now: now)
            let activeLinger = readyRooms.isEmpty ? nil : lingerDeadline
            if readyRooms.isEmpty { lingerDeadline = nil }
            let wake: ContinuousClock.Instant?
            switch (expiryWake, activeLinger) {
            case (.some(let a), .some(let b)): wake = min(a, b)
            case (.some(let a), .none): wake = a
            case (.none, .some(let b)): wake = b
            case (.none, .none): wake = nil
            }
            guard let wake else {
                cancelTimer(); flushTask = nil; flushGeneration = nil; flushWake = nil
                return
            }
            if flushTask != nil, let flushWake, flushWake <= wake { return }
            cancelTimer()
            let generation = UUID(), dispatcher = owner!, timer = SendDispatchRoot()
            flushGeneration = generation; flushWake = wake; flushTask = timer
            effects.append {
                timer.start {
                    do { try await Task.sleep(until: wake, clock: .continuous) } catch { return }
                    dispatcher.flushIfCurrent(generation)
                }
            }
        }
        private func schedule() {
            guard !closed else { return }
            let now = ContinuousClock.now
            _ = pruneExpiredQueued(now: now)
            if !shouldHoldForLinger(now: now) {
                wakeReaders()
            }
            // A parked worker may have taken all queued turns synchronously.
            // Only remaining queued work or an active linger window needs a timer.
            armTimer(now: .now)
        }
        func flushIfCurrent(_ generation: UUID) {
            guard flushGeneration == generation else { return }
            flushTask = nil; flushGeneration = nil; flushWake = nil
            schedule()
        }
        func pruneExpiredQueued(now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
            if queues.isEmpty {
                nextQueuedDeadline = nil
                return nil
            }
            if let nextQueuedDeadline, nextQueuedDeadline > now { return nextQueuedDeadline }
            var earliest: ContinuousClock.Instant?
            // Expiry traverses once per deadline wake, not on every enqueue.
            for roomID in Array(queues.keys) {
                guard var queue = queues.removeValue(forKey: roomID) else { continue }
                queue.removeAll(where: { pending in
                    if pending.deadline > now {
                        earliest = earliest.map { min($0, pending.deadline) } ?? pending.deadline
                        return false
                    }
                    return true
                }, onRemove: { pending in
                    release(pending)
                    queueExpirations = Self.add(queueExpirations, 1)
                    effects.append {
                        pending.continuation.resume(
                            throwing: RoomCallFailure.notAccepted(.deadlineExceeded))
                    }
                })
                queues[roomID] = queue.isEmpty ? nil : queue
                if queue.isEmpty { readyRooms.remove(roomID) }
            }
            nextQueuedDeadline = earliest
            return earliest
        }

        func nextReadyRoom() -> RoomID? {
            while let roomID = readyRooms.removeFirst() {
                guard let head = queues[roomID]?.first else {
                    deficits[roomID] = nil
                    continue
                }
                let cost = min(256, head.items + min(256, head.bytes / 4096))
                let credit = min(512, (deficits[roomID] ?? 0) + 32)
                if cost <= credit || readyRooms.isEmpty {
                    deficits[roomID] = max(0, credit - cost)
                    return roomID
                }
                deficits[roomID] = credit
                readyRooms.append(roomID, key: roomID)
            }
            return nil
        }

        func release(_ pending: Pending) {
            retainedTurns -= 1
            retainedItems -= pending.items
            retainedBytes -= pending.bytes
            let usage = roomUsage[pending.roomID]!
            let items = usage.items - pending.items
            let bytes = usage.bytes - pending.bytes
            precondition(items >= 0 && bytes >= 0)
            roomUsage[pending.roomID] = items == 0 ? nil : (items, bytes)
            if items == 0 { deficits[pending.roomID] = nil }
            precondition(retainedItems >= 0 && retainedBytes >= 0)
        }

        func finishDrainIfSettled() {
            guard closed, workers.isEmpty, active.isEmpty else { return }
            let waiters = drainWaiters; drainWaiters.removeAll()
            for waiter in waiters { effects.append { waiter.resume() } }
        }
        static func add(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
            let value = lhs.addingReportingOverflow(rhs)
            return value.overflow ? .max : value.partialValue
        }
        func snapshot() -> SendOperationOwnerMetricsSnapshot {
            var result = SendOperationOwnerMetricsSnapshot()
            result.retainedItems = retainedItems; result.retainedBytes = retainedBytes
            result.queuedTurns = queuedTurns
            result.inFlightBatches = active.count
            result.stages = [.executing: active.count - finalizing.count,
                .finalizing: finalizing.count]
            result.batchesStarted = batchesStarted; result.batchesCompleted = batchesCompleted
            result.commandsSubmitted = commandsSubmitted; result.largestBatch = largestBatch
            result.largestRoomCount = batchesStarted == 0 ? 0 : max(1, largestRoomGroup)
            result.connectionWorkers = workers.count
            result.acquiringConnectionWorkers = workers.values.filter { $0.phase == .acquiring }.count
            result.idleConnectionWorkers = workers.values.filter { $0.phase == .idle }.count
            result.executingConnectionWorkers = workers.values.filter { $0.phase == .executing }.count
            result.workerConnectionsOpened = connectionsOpened
            result.workerConnectionFailures = connectionsLost
            return result
        }
        func close(_ continuation: CheckedContinuation<Void, Never>?) {
            closed = true
            cancelTimer(); flushTask = nil; flushGeneration = nil; flushWake = nil
            for queue in queues.values {
                queue.forEach { borrowed in
                    let pending = copy borrowed
                    release(pending)
                    effects.append { pending.continuation.resume(throwing: RoomCallFailure.notAccepted(.retired)) }
                }
            }
            queues.removeAll(); readyRooms.removeAll()
            for worker in workers.values {
                let readers = Array(worker.readers.values)
                worker.readers.removeAll()
                for reader in readers { effects.append { reader.resume(returning: nil) } }
                // Connected work drains. Cancelling only an acquisition cannot
                // interrupt a transaction whose durable outcome is being settled.
                if worker.phase == .acquiring { let root = worker.root; effects.append { root.cancel() } }
            }
            if let continuation { drainWaiters.append(continuation) }
            finishDrainIfSettled()
        }
    }
}

/// Registers ownership before launching outside the dispatcher lock. Cancellation
/// before launch is remembered and applied to the actual root once installed.
private final class SendDispatchRoot: Sendable {
    private struct State {
        var task: Task<Void, Never>?
        var cancelled = false
    }
    private let state = Mutex(State())
    func start(_ operation: @escaping @Sendable () async -> Void) {
        let task = Task.detached {
            if self.state.withLock({ $0.cancelled }) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            await operation()
        }
        let cancelled = state.withLock { value in
            precondition(value.task == nil)
            value.task = task
            return value.cancelled
        }
        if cancelled { task.cancel() }
    }
    func cancel() {
        let task = state.withLock { value in
            value.cancelled = true
            return value.task
        }
        task?.cancel()
    }
}
