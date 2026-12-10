import Foundation
import IMServerContracts
import Synchronization

public struct AccountNotificationReport: Sendable {
    public var expired = 0
    public var claimed = 0
    public var completed = 0
    public var retried = 0
}

/// No provider means retention only. Unconfigured APNs never acknowledges work
/// as delivered, performs network calls, or creates an immediate retry loop.
public struct AccountNotificationWorker: Sendable {
    private static let expireThrottleInterval: TimeInterval = 30
    private static let maxClaimBatchSize = 64
    private static let maxConcurrentDeliveries = 16

    private struct ExpireGateState: Sendable {
        var lastExpireAt: Date?
        var saturatedLastBatch = false
    }

    private final class ExpireGate: Sendable {
        let mutex = Mutex(ExpireGateState())
    }

    private enum LeaseExecutionOutcome: Sendable {
        case skippedExpired
        case finished(AccountNotificationLease, AccountNotificationOutcome)
    }

    private let store: any AccountNotificationStoring
    private let delivery: (any AccountNotificationDelivering)?
    private let now: @Sendable () -> Date
    private let expireGate = ExpireGate()

    public init(
        store: any AccountNotificationStoring,
        delivery: (any AccountNotificationDelivering)? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store
        self.delivery = delivery
        self.now = now
    }

    public func runOnce(limit: Int) async throws -> AccountNotificationReport {
        guard (1...128).contains(limit) else { throw RoomDispatchError.invalidInput }
        var result = AccountNotificationReport()
        let expireNow = now()
        if shouldRunExpire(at: expireNow) {
            let expiredCount = try await store.expire(now: expireNow, limit: limit)
            result.expired = expiredCount
            if delivery != nil {
                expireGate.mutex.withLock { state in
                    state.lastExpireAt = expireNow
                    state.saturatedLastBatch = expiredCount >= limit
                }
            }
        }
        guard let delivery else { return result }

        let claimLimit = min(max(limit, 1), Self.maxClaimBatchSize)
        let leases = try await store.claim(now: now(), limit: claimLimit)
        result.claimed = leases.count
        guard !leases.isEmpty else { return result }

        if leases.count == 1 {
            let lease = leases[0]
            try Task.checkCancellation()
            guard now() < lease.expiresAt else { return result }
            let outcome: AccountNotificationOutcome
            do { outcome = try await delivery.deliver(lease.notification) }
            catch is CancellationError { throw CancellationError() }
            catch { outcome = .retry }
            try Task.checkCancellation()
            switch outcome {
            case .accepted, .suppressed:
                if try await store.complete(lease, now: now()) { result.completed += 1 }
            case .retry:
                try await store.retry(lease, now: now(), after: Self.retryDelay(forAttempt: lease.attempt))
                result.retried += 1
            }
            return result
        }

        var completedLeases: [AccountNotificationLease] = []
        completedLeases.reserveCapacity(leases.count)
        var retryLeases: [AccountNotificationLease] = []

        try await withThrowingTaskGroup(of: LeaseExecutionOutcome.self) { group in
            var iterator = leases.makeIterator()
            let initialCount = min(Self.maxConcurrentDeliveries, leases.count)

            func enqueueNext() throws {
                guard let lease = iterator.next() else { return }
                try Task.checkCancellation()
                group.addTask {
                    try Task.checkCancellation()
                    guard now() < lease.expiresAt else {
                        return .skippedExpired
                    }
                    do {
                        let outcome = try await delivery.deliver(lease.notification)
                        return .finished(lease, outcome)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return .finished(lease, .retry)
                    }
                }
            }

            for _ in 0..<initialCount {
                try enqueueNext()
            }

            while let item = try await group.next() {
                switch item {
                case .skippedExpired:
                    break
                case .finished(let lease, let outcome):
                    switch outcome {
                    case .accepted, .suppressed:
                        completedLeases.append(lease)
                    case .retry:
                        retryLeases.append(lease)
                    }
                }
                try enqueueNext()
            }
        }

        try Task.checkCancellation()
        if !completedLeases.isEmpty {
            result.completed += try await store.complete(completedLeases, now: now())
        }
        for lease in retryLeases {
            try Task.checkCancellation()
            try await store.retry(lease, now: now(), after: Self.retryDelay(forAttempt: lease.attempt))
            result.retried += 1
        }
        return result
    }

    private func shouldRunExpire(at currentNow: Date) -> Bool {
        guard delivery != nil else { return true }
        return expireGate.mutex.withLock { state in
            guard let lastExpireAt = state.lastExpireAt else { return true }
            if state.saturatedLastBatch { return true }
            if currentNow < lastExpireAt { return true }
            return currentNow.timeIntervalSince(lastExpireAt) >= Self.expireThrottleInterval
        }
    }

    private static func retryDelay(forAttempt attempt: Int) -> TimeInterval {
        min(300, pow(2, Double(min(attempt, 9))))
    }
}
