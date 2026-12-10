import Foundation
import IMCore
import Synchronization

/// Late-bound in-memory wake sink for post-commit `SyncAvailable` hints.
/// Composition roots bind the cluster `ActorRealtimePublisher` once ready;
/// writers notify non-blockingly after durable SQL commit through a bounded
/// coalescing async queue with capped concurrency and bounded retry backoff.
public final class UserSyncWakeBroadcaster: UserSyncWakePublishing, Sendable {
    public static let shared = UserSyncWakeBroadcaster()

    public static let defaultMaxPendingUsers = 65_536
    public static let defaultMaxConcurrentPublishes = 4
    public static let defaultMaxRetryAttempts = 3
    public static let defaultBaseRetryDelay: Duration = .milliseconds(25)

    public struct MetricsSnapshot: Equatable, Sendable {
        public let pendingUsers: Int
        public let inFlightPublishes: Int
        public let scheduledRetries: Int
        public let evictedCount: UInt64
        public let retriedCount: UInt64
        public let droppedCount: UInt64
    }

    private struct PendingEntry {
        var highWatermark: UInt64
        var retryAttempt: Int
        var orderToken: UInt64
    }

    private struct QueueNode {
        let userID: String
        let orderToken: UInt64
    }

    private struct State {
        var publisher: (any UserSyncWakePublishing)?
        var pending: [String: PendingEntry] = [:]
        var readyQueue: [QueueNode] = []
        var queueHead: Int = 0
        var nextOrderToken: UInt64 = 0
        var inFlightCount: Int = 0
        var scheduledRetryCount: Int = 0
        var evictedCount: UInt64 = 0
        var retriedCount: UInt64 = 0
        var droppedCount: UInt64 = 0
        var drainWaiters: [CheckedContinuation<Void, Never>] = []

        mutating func compactQueueIfNeeded() {
            if queueHead >= readyQueue.count {
                readyQueue.removeAll(keepingCapacity: true)
                queueHead = 0
            } else if queueHead >= 256, queueHead * 2 >= readyQueue.count {
                readyQueue.removeFirst(queueHead)
                queueHead = 0
            }
        }

        mutating func popNextReady() -> (String, PendingEntry)? {
            while queueHead < readyQueue.count {
                let node = readyQueue[queueHead]
                queueHead += 1
                if let entry = pending[node.userID], entry.orderToken == node.orderToken {
                    pending.removeValue(forKey: node.userID)
                    compactQueueIfNeeded()
                    return (node.userID, entry)
                }
            }
            compactQueueIfNeeded()
            return nil
        }

        mutating func enqueue(
            userID: String,
            highWatermark: UInt64,
            retryAttempt: Int,
            isFreshCommit: Bool,
            maxPendingUsers: Int
        ) {
            if var existing = pending[userID] {
                if highWatermark > existing.highWatermark {
                    existing.highWatermark = highWatermark
                }
                if isFreshCommit {
                    existing.retryAttempt = 0
                } else {
                    existing.retryAttempt = min(existing.retryAttempt, retryAttempt)
                }
                pending[userID] = existing
                return
            }

            if pending.count >= maxPendingUsers {
                if popNextReady() != nil {
                    evictedCount &+= 1
                } else if let fallbackKey = pending.keys.first {
                    pending.removeValue(forKey: fallbackKey)
                    evictedCount &+= 1
                }
            }

            nextOrderToken &+= 1
            let token = nextOrderToken
            pending[userID] = PendingEntry(
                highWatermark: highWatermark,
                retryAttempt: retryAttempt,
                orderToken: token
            )
            readyQueue.append(QueueNode(userID: userID, orderToken: token))
        }

        var isDrained: Bool {
            pending.isEmpty && inFlightCount == 0 && scheduledRetryCount == 0
        }

        mutating func takeDrainWaitersIfDrained() -> [CheckedContinuation<Void, Never>] {
            guard isDrained, !drainWaiters.isEmpty else { return [] }
            let waiters = drainWaiters
            drainWaiters.removeAll()
            return waiters
        }
    }

    private let storage: Mutex<State>
    private let maxPendingUsers: Int
    private let maxConcurrentPublishes: Int
    private let maxRetryAttempts: Int
    private let baseRetryDelay: Duration

    public init(
        _ initial: (any UserSyncWakePublishing)? = nil,
        maxPendingUsers: Int = UserSyncWakeBroadcaster.defaultMaxPendingUsers,
        maxConcurrentPublishes: Int = UserSyncWakeBroadcaster.defaultMaxConcurrentPublishes,
        maxRetryAttempts: Int = UserSyncWakeBroadcaster.defaultMaxRetryAttempts,
        baseRetryDelay: Duration = UserSyncWakeBroadcaster.defaultBaseRetryDelay
    ) {
        self.maxPendingUsers = max(1, maxPendingUsers)
        self.maxConcurrentPublishes = min(Self.defaultMaxConcurrentPublishes, max(1, maxConcurrentPublishes))
        self.maxRetryAttempts = max(0, maxRetryAttempts)
        self.baseRetryDelay = baseRetryDelay
        var initialState = State()
        initialState.publisher = initial
        self.storage = Mutex(initialState)
    }

    public func bind(_ publisher: (any UserSyncWakePublishing)?) {
        let waiters: [CheckedContinuation<Void, Never>] = storage.withLock { state in
            state.publisher = publisher
            if publisher == nil {
                state.pending.removeAll()
                state.readyQueue.removeAll()
                state.queueHead = 0
                return state.takeDrainWaitersIfDrained()
            }
            return []
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    public func publish(_ wake: UserSyncWake) async throws {
        guard let current = storage.withLock({ $0.publisher }) else { return }
        try await current.publish(wake)
    }

    /// Non-blocking post-commit wake enqueue. Coalesces by canonical `userID`
    /// retaining `max(highWatermark)` and drains asynchronously under the concurrency cap.
    public func notifyCommitted(userID: UserID, highWatermark: UInt64) async {
        guard highWatermark > 0 else { return }
        let canonical = userID.uuidValue?.uuidString.lowercased()
            ?? userID.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !canonical.isEmpty else { return }
        enqueueBatch([(canonical, highWatermark)])
    }

    /// Non-blocking batch post-commit wake enqueue. Coalesces by canonical `userID`
    /// retaining `max(highWatermark)` and drains asynchronously under the concurrency cap.
    public func notifyCommitted(_ wakes: [UserSyncWake]) async {
        guard !wakes.isEmpty else { return }
        var normalized: [(String, UInt64)] = []
        normalized.reserveCapacity(wakes.count)
        for wake in wakes where wake.highWatermark > 0 {
            let trimmed = wake.userID.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = UUID(uuidString: trimmed)?.uuidString.lowercased() ?? trimmed
            guard !key.isEmpty else { continue }
            normalized.append((key, wake.highWatermark))
        }
        guard !normalized.isEmpty else { return }
        enqueueBatch(normalized)
    }

    /// Waits until all currently queued, retrying, and in-flight wakes have settled.
    public func flush() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyDrained = storage.withLock { state -> Bool in
                if state.isDrained {
                    return true
                }
                state.drainWaiters.append(continuation)
                return false
            }
            if alreadyDrained {
                continuation.resume()
            }
        }
    }

    /// Deterministic test helper alias for `flush()`.
    public func drainForTesting() async {
        await flush()
    }

    public func metricsSnapshot() -> MetricsSnapshot {
        storage.withLock { state in
            MetricsSnapshot(
                pendingUsers: state.pending.count,
                inFlightPublishes: state.inFlightCount,
                scheduledRetries: state.scheduledRetryCount,
                evictedCount: state.evictedCount,
                retriedCount: state.retriedCount,
                droppedCount: state.droppedCount
            )
        }
    }

    private func enqueueBatch(_ wakes: [(String, UInt64)]) {
        let workersToSpawn = storage.withLock { state -> Int in
            guard state.publisher != nil else { return 0 }
            for (userID, highWatermark) in wakes {
                state.enqueue(
                    userID: userID,
                    highWatermark: highWatermark,
                    retryAttempt: 0,
                    isFreshCommit: true,
                    maxPendingUsers: maxPendingUsers
                )
            }
            let availableSlots = max(0, maxConcurrentPublishes - state.inFlightCount)
            let spawnCount = min(state.pending.count, availableSlots)
            state.inFlightCount += spawnCount
            return spawnCount
        }
        spawnWorkers(workersToSpawn)
    }

    private func spawnWorkers(_ count: Int) {
        guard count > 0 else { return }
        for _ in 0..<count {
            Task {
                await self.runWorkerLoop()
            }
        }
    }

    private func runWorkerLoop() async {
        while true {
            enum NextStep {
                case work(publisher: any UserSyncWakePublishing, wake: UserSyncWake, attempt: Int)
                case done([CheckedContinuation<Void, Never>])
            }

            let step = storage.withLock { state -> NextStep in
                guard let publisher = state.publisher else {
                    state.pending.removeAll()
                    state.readyQueue.removeAll()
                    state.queueHead = 0
                    state.inFlightCount -= 1
                    return .done(state.takeDrainWaitersIfDrained())
                }
                guard let (userID, entry) = state.popNextReady() else {
                    state.inFlightCount -= 1
                    return .done(state.takeDrainWaitersIfDrained())
                }
                return .work(
                    publisher: publisher,
                    wake: UserSyncWake(userID: userID, highWatermark: entry.highWatermark),
                    attempt: entry.retryAttempt
                )
            }

            switch step {
            case .done(let waiters):
                for waiter in waiters {
                    waiter.resume()
                }
                return
            case .work(let publisher, let wake, let attempt):
                do {
                    try await publisher.publish(wake)
                } catch is CancellationError {
                    storage.withLock { state in
                        state.droppedCount &+= 1
                    }
                } catch {
                    if attempt < maxRetryAttempts {
                        let shouldSchedule = storage.withLock { state -> Bool in
                            guard state.publisher != nil else { return false }
                            state.scheduledRetryCount += 1
                            state.retriedCount &+= 1
                            return true
                        }
                        if shouldSchedule {
                            let shift = min(attempt, 10)
                            let delay = baseRetryDelay * (1 << shift)
                            Task {
                                try? await Task.sleep(for: delay)
                                self.requeueAfterRetry(
                                    userID: wake.userID,
                                    highWatermark: wake.highWatermark,
                                    nextAttempt: attempt + 1
                                )
                            }
                        }
                    } else {
                        storage.withLock { state in
                            state.droppedCount &+= 1
                        }
                    }
                }
            }
        }
    }

    private func requeueAfterRetry(userID: String, highWatermark: UInt64, nextAttempt: Int) {
        let (workersToSpawn, waiters): (Int, [CheckedContinuation<Void, Never>]) = storage.withLock { state in
            state.scheduledRetryCount -= 1
            guard state.publisher != nil else {
                return (0, state.takeDrainWaitersIfDrained())
            }
            state.enqueue(
                userID: userID,
                highWatermark: highWatermark,
                retryAttempt: nextAttempt,
                isFreshCommit: false,
                maxPendingUsers: maxPendingUsers
            )
            let availableSlots = max(0, maxConcurrentPublishes - state.inFlightCount)
            let spawnCount = min(state.pending.count, availableSlots)
            state.inFlightCount += spawnCount
            return (spawnCount, state.takeDrainWaitersIfDrained())
        }
        for waiter in waiters {
            waiter.resume()
        }
        spawnWorkers(workersToSpawn)
    }
}

public extension UserSyncWakePublishing {
    private static var commitNotifyConcurrencyLimit: Int { 4 }

    /// Best-effort online wake after durable transaction commit. Never throws
    /// or rolls back an already-committed business write.
    func notifyCommitted(userID: UserID, highWatermark: UInt64) async {
        guard highWatermark > 0 else { return }
        let canonical = userID.uuidValue?.uuidString.lowercased()
            ?? userID.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !canonical.isEmpty else { return }
        try? await publish(UserSyncWake(userID: canonical, highWatermark: highWatermark))
    }

    /// Deduplicates wakes by canonical `userID` taking `max(highWatermark)` and
    /// publishes best-effort after durable transaction commit.
    func notifyCommitted(_ wakes: [UserSyncWake]) async {
        guard !wakes.isEmpty else { return }
        var coalesced: [String: UInt64] = [:]
        coalesced.reserveCapacity(wakes.count)
        var order: [String] = []
        order.reserveCapacity(wakes.count)
        for wake in wakes where wake.highWatermark > 0 {
            let trimmed = wake.userID.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = UUID(uuidString: trimmed)?.uuidString.lowercased() ?? trimmed
            guard !key.isEmpty else { continue }
            if let existing = coalesced[key] {
                if wake.highWatermark > existing {
                    coalesced[key] = wake.highWatermark
                }
            } else {
                coalesced[key] = wake.highWatermark
                order.append(key)
            }
        }
        guard !order.isEmpty else { return }
        if order.count == 1, let key = order.first, let watermark = coalesced[key] {
            try? await publish(UserSyncWake(userID: key, highWatermark: watermark))
            return
        }
        let snapshot = coalesced
        let initialWindow = min(Self.commitNotifyConcurrencyLimit, order.count)
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            while nextIndex < initialWindow {
                let key = order[nextIndex]
                let watermark = snapshot[key]!
                nextIndex += 1
                group.addTask {
                    try? await self.publish(UserSyncWake(userID: key, highWatermark: watermark))
                }
            }
            while await group.next() != nil {
                if nextIndex < order.count {
                    let key = order[nextIndex]
                    let watermark = snapshot[key]!
                    nextIndex += 1
                    group.addTask {
                        try? await self.publish(UserSyncWake(userID: key, highWatermark: watermark))
                    }
                }
            }
        }
    }
}
