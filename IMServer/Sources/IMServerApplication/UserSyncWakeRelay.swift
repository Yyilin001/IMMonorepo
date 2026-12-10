import Foundation
import IMServerContracts

/// Relays committed target-user watermarks. An incomplete Gateway acceptance
/// retains the outbox revision for retry; client cursors remain authoritative.
public struct UserSyncWakeRelayReport: Equatable, Sendable {
    public let claimed: Int
    public let published: Int
    public let retryScheduled: Int

    public init(claimed: Int, published: Int, retryScheduled: Int) {
        self.claimed = claimed
        self.published = published
        self.retryScheduled = retryScheduled
    }
}


public struct UserSyncWakeRelay: Sendable {
    private static let publishConcurrencyLimit = 16
    private static let confirmationBatchLimit = 256

    private let store: any UserSyncWakeStore
    private let publisher: any UserSyncWakePublishing
    private let now: @Sendable () -> Date

    public init(store: any UserSyncWakeStore, publisher: any UserSyncWakePublishing,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store; self.publisher = publisher; self.now = now
    }

    public func runOnce(limit: Int) async throws -> UserSyncWakeRelayReport {
        let leases = try await store.claimPending(now: now(), leaseDuration: 15, limit: limit)
        guard !leases.isEmpty else {
            return .init(claimed: 0, published: 0, retryScheduled: 0)
        }
        var published = 0
        var retried = 0
        var accepted: [UserSyncWakeLease] = []
        accepted.reserveCapacity(min(leases.count, Self.confirmationBatchLimit))

        let publisher = self.publisher
        for cohortStart in stride(from: 0, to: leases.count, by: Self.confirmationBatchLimit) {
            try Task.checkCancellation()
            let cohortEnd = min(cohortStart + Self.confirmationBatchLimit, leases.count)
            let cohortCount = cohortEnd - cohortStart
            let failures = try await withThrowingTaskGroup(
                of: (Int, (any Error)?).self,
                returning: [(any Error)?].self
            ) { group in
                var nextOffset = 0
                let initialWindow = min(Self.publishConcurrencyLimit, cohortCount)
                while nextOffset < initialWindow {
                    let offset = nextOffset
                    let wake = leases[cohortStart + offset].wake
                    nextOffset += 1
                    group.addTask {
                        try Task.checkCancellation()
                        do {
                            try await publisher.publish(wake)
                            return (offset, nil)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return (offset, error)
                        }
                    }
                }

                var outcomes = Array<(any Error)?>(repeating: nil, count: cohortCount)
                while let (offset, failure) = try await group.next() {
                    outcomes[offset] = failure
                    if nextOffset < cohortCount {
                        try Task.checkCancellation()
                        let next = nextOffset
                        let wake = leases[cohortStart + next].wake
                        nextOffset += 1
                        group.addTask {
                            try Task.checkCancellation()
                            do {
                                try await publisher.publish(wake)
                                return (next, nil)
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                return (next, error)
                            }
                        }
                    }
                }
                return outcomes
            }

            accepted.removeAll(keepingCapacity: true)
            for offset in 0..<cohortCount where failures[offset] == nil {
                accepted.append(leases[cohortStart + offset])
            }
            // A failed confirmation leaves leased rows for idempotent replay.
            // Never delete a newer revision written during publication.
            if !accepted.isEmpty {
                try await store.markPublished(accepted)
                published += accepted.count
            }

            for offset in 0..<cohortCount {
                guard let error = failures[offset] else { continue }
                let lease = leases[cohortStart + offset]
                guard lease.attempt > 0,
                      let retryAt = postgresFutureTimestamp(
                        now: now(),
                        interval: realtimePublicationRetryDelay(
                            error: error,
                            identity: lease.wake.userID,
                            attempt: lease.attempt,
                            maximumDelay: 30
                        )
                      )
                else {
                    throw RealtimeDirectoryError.corruptPersistenceState
                }
                try await store.scheduleRetry(lease, nextAttemptAt: retryAt)
                retried += 1
            }
        }
        return .init(claimed: leases.count, published: published, retryScheduled: retried)
    }
}
