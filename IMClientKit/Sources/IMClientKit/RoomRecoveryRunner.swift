import Foundation
import IMCore

/// Owns a connection's notification consumer and recovery driver. The runtime
/// must close the transport when this loop fails and before reusing the engine.
public actor RoomRecoveryRunner {
    private let engine: RoomRecoveryEngine
    private let source: any AccountRoomChangeSource
    private let personalSync: any SyncDriving
    private let now: @Sendable () -> Date
    private let retrySleep: @Sendable (TimeInterval) async throws -> Void
    private let integrityInterval: @Sendable () -> TimeInterval
    private let readDiffusionRefreshInterval: Duration
    private var running = false
    private var consumerFailure: (any Error)?
    private var wake: AsyncThrowingStream<Void, Error>.Continuation?

    public init(engine: RoomRecoveryEngine, source: any AccountRoomChangeSource,
                personalSync: any SyncDriving,
                now: @escaping @Sendable () -> Date = Date.init,
                integrityInterval: @escaping @Sendable () -> TimeInterval = { .random(in: 600...900) },
                readDiffusionRefreshInterval: Duration = .seconds(30),
                retrySleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.engine = engine
        self.source = source
        self.personalSync = personalSync
        self.now = now
        self.integrityInterval = integrityInterval
        self.readDiffusionRefreshInterval = readDiffusionRefreshInterval
        self.retrySleep = retrySleep
    }

    /// Personal projection changes can make durable recovery work eligible again.
    public func requestCatchUp() { wake?.yield(()) }

    public func retainOnlineRoomHead(roomID: RoomID, highWatermark: UInt64, userID: UserID) async throws {
        try await engine.retainOnlineRoomHead(roomID: roomID, highWatermark: highWatermark, userID: userID)
        wake?.yield(())
    }

    public func requestLatestVisible(roomIDs: [RoomID]) async throws {
        try await engine.requestLatestVisible(roomIDs: roomIDs)
        wake?.yield(())
    }

    /// 提升可见/高活跃房间的后台恢复优先级并唤醒调度循环。
    public func prioritizeRooms(_ roomIDs: [RoomID]) async throws {
        try await engine.prioritizeRooms(roomIDs)
        wake?.yield(())
    }

    /// A background connection consumes notifications while spending a finite
    /// directory/content budget. It never performs an unbounded final personal
    /// catch-up or claims full coverage completion; the next run resumes work.
    public func runBounded(userID: UserID, maximumPages: Int) async throws -> IncrementalSyncResult {
        guard (1...10_000).contains(maximumPages) else { throw RoomRecoveryEngineError.invalidBudget }
        guard !running else { throw RoomRecoveryEngineError.concurrentRun }
        running = true
        defer { running = false; consumerFailure = nil }
        let (_, continuation) = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { continuation.finish() }
        do {
            try await engine.prepare(userID: userID)
            _ = try await engine.scheduleReadDiffusionStateRefresh(priority: 1)
            let result = try await withThrowingTaskGroup(of: IncrementalSyncResult.self) { group in
                group.addTask {
                    try await self.consume(continuation)
                    throw RealtimeTransportError.unexpectedResponse
                }
                group.addTask { try await self.spendBoundedBudget(userID: userID, maximumPages: maximumPages) }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            await engine.stop()
            return result
        } catch {
            await engine.stop()
            throw error
        }
    }

    private func spendBoundedBudget(userID: UserID, maximumPages: Int) async throws -> IncrementalSyncResult {
        var remaining = maximumPages
        var processed = 0
        var inserted = false
        while remaining > 0 {
            try Task.checkCancellation()
            if let consumerFailure { throw consumerFailure }
            let progress = try await engine.progress()
            let directory = !progress.directoryComplete && (remaining > 1 || progress.pendingRoomCount == 0) ? 1 : 0
            let result = try await engine.runBudget(userID: userID, maximumDirectoryPages: directory,
                maximumRooms: min(20, remaining - directory))
            let spent = result.directoryPages + result.processedRooms
            processed += spent
            inserted = inserted || result.appliedEventCount > 0 || result.updatedSummaryCount > 0
            remaining -= spent
            if spent == 0 { break }
        }
        return .init(processedPageCount: processed, didCommitNewRecords: inserted, stopReason: .pageLimit)
    }

    public func run(userID: UserID) async throws {
        guard !running else { throw RoomRecoveryEngineError.concurrentRun }
        running = true
        defer { running = false; wake = nil; consumerFailure = nil }
        while true {
            try Task.checkCancellation()
            consumerFailure = nil
            let (events, continuation) = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
            wake = continuation
            do {
                while true {
                    do { try await engine.prepare(userID: userID); break }
                    catch RealtimeTransportError.server(code: _, retryable: true, retryAfterSeconds: let seconds, currentRevision: _) {
                        try await retrySleep(TimeInterval(max(1, seconds)))
                        try Task.checkCancellation()
                    }
                }
                try Task.checkCancellation()
                try await runPrepared(userID: userID, events: events, continuation: continuation)
                continuation.finish()
                await engine.stop()
                return
            } catch RoomRecoveryEngineError.coverageLost {
                // The task group has drained the old consumer and driver. Only
                // rebuild account coverage; transport failures still escape.
                continuation.finish()
                wake = nil
                await engine.stop()
            } catch {
                continuation.finish()
                await engine.stop()
                throw error
            }
        }
    }

    private func runPrepared(userID: UserID, events: AsyncThrowingStream<Void, Error>,
                             continuation: AsyncThrowingStream<Void, Error>.Continuation) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.consume(continuation) }
            group.addTask { try await self.drive(userID: userID, events: events, continuation: continuation) }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func consume(_ continuation: AsyncThrowingStream<Void, Error>.Continuation) async throws {
        do {
            while true {
                try Task.checkCancellation()
                let change = try await source.nextAccountRoomChange()
                try Task.checkCancellation()
                try await engine.accept(change)
                continuation.yield(())
            }
        } catch {
            consumerFailure = error
            continuation.finish(throwing: error)
            throw error
        }
    }

    private func drive(userID: UserID, events: AsyncThrowingStream<Void, Error>,
                       continuation: AsyncThrowingStream<Void, Error>.Continuation) async throws {
        var iterator = events.makeAsyncIterator()
        var nextIntegrityCheck = now().addingTimeInterval(max(1, integrityInterval()))
        let refreshInterval = max(Duration.milliseconds(10), readDiffusionRefreshInterval)
        var hadReadDiffusionRooms = false
        var nextReadDiffusionRefreshAt = ContinuousClock.now.advanced(by: refreshInterval)
        while true {
            try Task.checkCancellation()
            if let consumerFailure { throw consumerFailure }
            do {
                let before = try await engine.progress()
                let wasLive = await engine.phase == .live
                var didPeriodicReadDiffusionRefresh = false
                // Directory exhaustion alone is not recovery completion. A large
                // account can still be downloading bodies or proving personal
                // coverage when the timer expires; do not enqueue its rooms again.
                if before.directoryComplete && before.pendingRoomCount == 0, wasLive {
                    if now() >= nextIntegrityCheck {
                        try await engine.restartDirectory(userID: userID)
                        nextIntegrityCheck = now().addingTimeInterval(max(1, integrityInterval()))
                        nextReadDiffusionRefreshAt = ContinuousClock.now.advanced(by: refreshInterval)
                    } else if hadReadDiffusionRooms, ContinuousClock.now >= nextReadDiffusionRefreshAt {
                        _ = try await engine.scheduleReadDiffusionStateRefresh(priority: 1)
                        didPeriodicReadDiffusionRefresh = true
                        nextReadDiffusionRefreshAt = ContinuousClock.now.advanced(by: refreshInterval)
                    }
                }
                let budget: RoomRecoveryBudgetResult
                do {
                    budget = try await engine.runBudget(userID: userID)
                } catch ClientSyncError.resetPending {
                    _ = try await personalSync.synchronizeIncludingResets()
                    try Task.checkCancellation()
                    try await engine.restartDirectory(userID: userID)
                    continue
                }
                let progress = try await engine.progress()
                if !progress.directoryComplete || progress.pendingRoomCount > 0 {
                    // Back off rounds that made no visible progress; notifications
                    // can interrupt this delay. Persistent retry deadlines survive exit.
                    let delay = max(0, progress.nextAttemptAt?.timeIntervalSince(now()) ?? 0)
                    if delay == 0 && (budget.directoryPages > 0 || budget.processedRooms > 0) {
                        await Task.yield()
                        continue
                    }
                    let waitSeconds = progress.directoryComplete
                        ? min(max(1, delay), max(1, nextIntegrityCheck.timeIntervalSince(now())))
                        : max(1, delay)
                    try await wait(&iterator, continuation: continuation, delay: .seconds(waitSeconds))
                } else {
                    let isAlreadyLive = await engine.phase == .live
                    let complete: Bool
                    if wasLive && isAlreadyLive && didPeriodicReadDiffusionRefresh && budget.appliedEventCount == 0 {
                        complete = true
                    } else {
                        complete = try await engine.completeIfCaughtUp(using: personalSync)
                    }
                    if complete {
                        let hasReadDiffusionRooms = try await engine.hasAuthorizedReadDiffusionRooms()
                        if (!wasLive || !hadReadDiffusionRooms) && hasReadDiffusionRooms && ContinuousClock.now >= nextReadDiffusionRefreshAt {
                            nextReadDiffusionRefreshAt = ContinuousClock.now.advanced(by: refreshInterval)
                        }
                        hadReadDiffusionRooms = hasReadDiffusionRooms
                        let integrityDelay = Duration.seconds(max(1, nextIntegrityCheck.timeIntervalSince(now())))
                        let idleDelay: Duration
                        if hasReadDiffusionRooms {
                            let remaining = ContinuousClock.now.duration(to: nextReadDiffusionRefreshAt)
                            let readDiffusionDelay = max(Duration.milliseconds(1), remaining)
                            idleDelay = min(integrityDelay, readDiffusionDelay)
                        } else {
                            idleDelay = integrityDelay
                        }
                        try await wait(&iterator, continuation: continuation, delay: idleDelay)
                    } else {
                        try await wait(&iterator, continuation: continuation, delay: .seconds(1))
                    }
                }
            } catch RealtimeTransportError.server(code: _, retryable: true, retryAfterSeconds: let seconds, currentRevision: _) {
                // The listener stays installed and durable progress is retained.
                // Notifications must not shorten a server-requested cooldown.
                try await retrySleep(TimeInterval(max(1, seconds)))
                try Task.checkCancellation()
            }
        }
    }

    private nonisolated func wait(_ iterator: inout AsyncThrowingStream<Void, Error>.Iterator,
                      continuation: AsyncThrowingStream<Void, Error>.Continuation,
                      delay: Duration?) async throws {
        let timer: Task<Void, Never>? = delay.map { duration in
            Task {
                do {
                    try await Task.sleep(for: duration)
                    try Task.checkCancellation()
                    continuation.yield(())
                } catch { }
            }
        }
        do {
            guard try await iterator.next() != nil else { throw CancellationError() }
            timer?.cancel()
            await timer?.value
            try Task.checkCancellation()
        } catch {
            timer?.cancel()
            await timer?.value
            throw error
        }
    }
}
