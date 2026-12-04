import Foundation
import IMV2ServerContracts
import Synchronization
import IMV2ActorContracts

/// Explicit completion belongs to the actual operation, not its caller's lifetime.
/// The timer retains the recorder and completes synchronously exactly once.
public final class V2SendOperationStageTimer: Sendable {
    private let completed = Mutex(false)
    private let startedAt = ContinuousClock.now
    private let completion: @Sendable (Duration) -> Void

    fileprivate init(completion: @escaping @Sendable (Duration) -> Void) { self.completion = completion }

    public func finish() {
        completed.withLock { finished in
            guard !finished else { return }
            finished = true
            completion(startedAt.duration(to: .now))
        }
    }
}

/// One recorder per physical owner; fixed counters contain no room or user labels.
public final class V2SendOperationBatchMetrics: V2SendOperationBatchMetricsReading, Sendable {
    public enum Outcome: Sendable { case committed, rolledBack, outcomeUnknown }
    private let state = Mutex(V2SendOperationBatchMetricsSnapshot())
    public init() {}

    public func recordPolicyMemoryEvent(_ event: V2PolicyMemoryEvent) {
        state.withLock { $0.policyMemoryEvents[event] = Self.add($0.policyMemoryEvents[event, default: 0], 1) }
    }

    /// A completed diagnostic interval; does not acquire or release resources.
    package func recordCompletedStage(_ stage: V2SendOperationStage, duration: Duration) {
        let elapsed = Self.milliseconds(duration)
        state.withLock {
            var item = $0.stages[stage, default: .init()]
            item.count = Self.add(item.count, 1)
            item.totalMilliseconds += elapsed
            item.maxMilliseconds = max(item.maxMilliseconds, elapsed)
            $0.stages[stage] = item
        }
    }

    public func startStage(_ stage: V2SendOperationStage) -> V2SendOperationStageTimer {
        state.withLock { $0.stages[stage, default: .init()].inFlight += 1 }
        let trace = V2SendPathTrace.current, startedAt = ContinuousClock.now
        return V2SendOperationStageTimer { [self] duration in
            trace?.record(stage.rawValue, from: startedAt)
            let parts = duration.components
            let elapsed = max(0, Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)
            state.withLock {
                var item = $0.stages[stage, default: .init()]
                precondition(item.inFlight > 0)
                item.inFlight -= 1
                item.count = Self.add(item.count, 1)
                item.totalMilliseconds += elapsed
                item.maxMilliseconds = max(item.maxMilliseconds, elapsed)
                $0.stages[stage] = item
            }
        }
    }

    /// Call only after successful quota validation and beginCommit, immediately
    /// before COMMIT dispatch. Negative monotonic-clock durations clamp to zero.
    public func recordOwnerAdmissionHandoff(path: V2SendOperationAdmissionPath,
        resultReadyToValidated: Duration, validatedToCommitDispatch: Duration) {
        let ready = Self.milliseconds(resultReadyToValidated)
        let dispatch = Self.milliseconds(validatedToCommitDispatch)
        state.withLock {
            var item = $0.ownerAdmissionHandoffs[path, default: .init()]
            item.count = Self.add(item.count, 1)
            item.resultReadyToValidatedMillisecondsTotal += ready
            item.resultReadyToValidatedMillisecondsMax = max(item.resultReadyToValidatedMillisecondsMax, ready)
            item.validatedToCommitDispatchMillisecondsTotal += dispatch
            item.validatedToCommitDispatchMillisecondsMax = max(item.validatedToCommitDispatchMillisecondsMax, dispatch)
            $0.ownerAdmissionHandoffs[path] = item
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return max(0, Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)
    }

    /// Called on the actual SQL future's event loop, including failed futures.
    public func recordSQLResultSettled(source: V2RoomSQLContinuationSource) {
        state.withLock { $0.sqlContinuations[source, default: .init()].settledNotResumed += 1 }
    }

    /// Moves one actually settled result to its resumed Swift continuation.
    public func recordSQLTaskResumed(source: V2RoomSQLContinuationSource, duration: Duration) {
        let elapsed = Self.milliseconds(duration)
        state.withLock {
            var item = $0.sqlContinuations[source, default: .init()]
            precondition(item.settledNotResumed > 0)
            item.settledNotResumed -= 1
            item.resumedNotDispatched += 1
            item.settledToResumedCount = Self.add(item.settledToResumedCount, 1)
            item.settledToResumedTotalMilliseconds += elapsed
            item.settledToResumedMaxMilliseconds = max(item.settledToResumedMaxMilliseconds, elapsed)
            $0.sqlContinuations[source] = item
        }
    }

    /// Records an explicitly observed adjacent API dispatch, not its completion.
    public func recordSQLNextDispatch(source: V2RoomSQLContinuationSource, duration: Duration) {
        let elapsed = Self.milliseconds(duration)
        state.withLock {
            var item = $0.sqlContinuations[source, default: .init()]
            precondition(item.resumedNotDispatched > 0)
            item.resumedNotDispatched -= 1
            item.resumedToDispatchCount = Self.add(item.resumedToDispatchCount, 1)
            item.resumedToDispatchTotalMilliseconds += elapsed
            item.resumedToDispatchMaxMilliseconds = max(item.resumedToDispatchMaxMilliseconds, elapsed)
            $0.sqlContinuations[source] = item
        }
    }

    /// Ends a sequence without recording its successor dispatch; unobserved
    /// SQL or transaction finalization may continue. No duration is invented.
    public func recordSQLNoNextDispatch(source: V2RoomSQLContinuationSource) {
        state.withLock {
            var item = $0.sqlContinuations[source, default: .init()]
            precondition(item.resumedNotDispatched > 0)
            item.resumedNotDispatched -= 1
            item.noNextDispatch = Self.add(item.noNextDispatch, 1)
            $0.sqlContinuations[source] = item
        }
    }

    /// Record immediately before the actual setwise transaction attempt.
    public func recordOwnerCohortStarted(handleCount: Int, commandCount: Int) {
        precondition(handleCount > 0 && commandCount >= handleCount)
        state.withLock {
            $0.ownerCohortAttempts = Self.add($0.ownerCohortAttempts, 1)
            $0.ownerCohortHandles = Self.add($0.ownerCohortHandles, UInt64(handleCount))
            $0.ownerCohortCommands = Self.add($0.ownerCohortCommands, UInt64(commandCount))
        }
    }

    /// Only a confirmed COMMIT records its new acceptances and permanent replays.
    public func recordOwnerCohortCommitted(acceptedCommandCount: Int, replayedCommandCount: Int, roomCount: Int = 1) {
        precondition(acceptedCommandCount >= 0 && replayedCommandCount >= 0)
        state.withLock {
            if roomCount > 1 {
                $0.crossRoomCommitsByRoomCount[roomCount] = Self.add($0.crossRoomCommitsByRoomCount[roomCount] ?? 0, 1)
            }
            $0.ownerCohortCommits = Self.add($0.ownerCohortCommits, 1)
            $0.ownerCohortAcceptedCommands = Self.add($0.ownerCohortAcceptedCommands, UInt64(acceptedCommandCount))
            $0.ownerCohortReplayedCommands = Self.add($0.ownerCohortReplayedCommands, UInt64(replayedCommandCount))
        }
    }

    /// Each original scalar execution is counted once, irrespective of prior isolation depth.
    public func recordOwnerScalarFallback(handleCount: Int, commandCount: Int,
        reason: V2SendOperationOwnerScalarFallbackReason) {
        precondition(handleCount > 0 && commandCount >= handleCount)
        state.withLock {
            var item = $0.ownerScalarFallbacks[reason, default: .init()]
            item.handles = Self.add(item.handles, UInt64(handleCount))
            item.commands = Self.add(item.commands, UInt64(commandCount))
            $0.ownerScalarFallbacks[reason] = item
        }
    }

    /// A proven rollback enters binary isolation; this is not a fallback-command count.
    public func recordOwnerCohortIsolation() {
        state.withLock { $0.ownerCohortIsolations = Self.add($0.ownerCohortIsolations, 1) }
    }

    public func begin(commandCount: Int) {
        precondition(commandCount > 0)
        state.withLock {
            $0.inFlightBatches += 1
            $0.attemptedBatches = Self.add($0.attemptedBatches, 1)
            $0.submittedCommands = Self.add($0.submittedCommands, UInt64(commandCount))
            if commandCount == 1 { $0.singletonBatches = Self.add($0.singletonBatches, 1) }
            $0.largestBatch = max($0.largestBatch, commandCount)
        }
    }

    public func finish(commandCount: Int, outcome: Outcome, duration: Duration) {
        let components = duration.components
        let elapsed = max(0, Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15)
        let milliseconds = elapsed < Double(UInt64.max) ? UInt64(elapsed) : UInt64.max
        state.withLock {
            precondition($0.inFlightBatches > 0)
            $0.inFlightBatches -= 1
            switch outcome {
            case .committed:
                $0.committedBatches = Self.add($0.committedBatches, 1)
                $0.committedCommands = Self.add($0.committedCommands, UInt64(commandCount))
            case .rolledBack: $0.rolledBackBatches = Self.add($0.rolledBackBatches, 1)
            case .outcomeUnknown: $0.outcomeUnknownBatches = Self.add($0.outcomeUnknownBatches, 1)
            }
            $0.executionMillisecondsTotal = Self.add($0.executionMillisecondsTotal, milliseconds)
            $0.executionMillisecondsMax = max($0.executionMillisecondsMax, milliseconds)
        }
    }

    public func sendOperationBatchMetricsSnapshot() -> V2SendOperationBatchMetricsSnapshot {
        state.withLock { $0 }
    }

    private static func add(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let value = lhs.addingReportingOverflow(rhs)
        return value.overflow ? .max : value.partialValue
    }
}
