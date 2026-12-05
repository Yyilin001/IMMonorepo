import IMServerApplication
import IMServerContracts
import Foundation
import IMCore

/// Process-local effects only. A borrowed operation transaction can decode its
/// provisional result, but cannot publish caches.
struct RoomWriteCommitEffects: Sendable {
    let ownership: RoomWriteTransactionOwnership
    let directSendPolicyCache: DirectSendPolicyCache
    let appendStageMetrics: DirectRoomLogAppendStageMetrics?

    func finalize(
        command: SendMessageCommand,
        cacheKey: DirectSendPolicyCache.Key,
        commit: RoomWriteCommit
    ) async throws -> SendMessageOutcome {
        let outcome = try roomWritePersistedAcceptanceOutcome(commit.outcome)
        // The bound operation still owns the surrounding transaction. Its receipt
        // insert can fail, so no process cache may observe this provisional write.
        if ownership.borrowsTransaction {
            return outcome
        }
        let cacheStartedAt = ContinuousClock.now
        if let entry = commit.directPolicyCacheUpdate {
            await directSendPolicyCache.insert(entry, for: cacheKey)
        }
        if let update = commit.reciprocalDirectReplyCacheUpdate {
            await directSendPolicyCache.markRecipientsHaveReplied([.init(
                key: update.key,
                expectedDirectPairRevision: update.expectedDirectPairRevision
            )])
        }
        appendStageMetrics?.record(
            .cacheFinalization,
            duration: cacheStartedAt.duration(to: .now)
        )
        return outcome
    }

    func finalize(
        requests: [RoomWriteRequest],
        committed: [OrderedRoomWriteCommit]
    ) async throws -> [SendMessageOutcome] {
        let outcomes = try orderedOutcomes(requests: requests, committed: committed)
        if ownership.borrowsTransaction {
            return outcomes
        }
        let cacheFinalizationStartedAt = ContinuousClock.now

        var policyUpdates: [DirectSendPolicyCache.Update] = []
        var reciprocalPolicyUpdates: [DirectSendPolicyCache.RecipientReplyUpdate] = []
        policyUpdates.reserveCapacity(committed.count)
        reciprocalPolicyUpdates.reserveCapacity(committed.count)
        for item in committed {
            guard requests.indices.contains(item.originalIndex) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            if let entry = item.commit.directPolicyCacheUpdate {
                policyUpdates.append(.init(entry: entry, key: item.cacheKey))
            }
            if let update = item.commit.reciprocalDirectReplyCacheUpdate {
                reciprocalPolicyUpdates.append(.init(
                    key: update.key,
                    expectedDirectPairRevision: update.expectedDirectPairRevision
                ))
            }

        }

        // 这些修改只是 Actor 隔离的少量字典和计数器更新。
        // 策略缓存批量更新，避免为每个 PostgreSQL 微批次创建额外子任务
        // 成本更低且更可预测。
        await directSendPolicyCache.insert(policyUpdates)
        await directSendPolicyCache.markRecipientsHaveReplied(reciprocalPolicyUpdates)
        appendStageMetrics?.record(
            .cacheFinalization,
            duration: cacheFinalizationStartedAt.duration(to: .now)
        )

        return outcomes
    }

    private func orderedOutcomes(requests: [RoomWriteRequest], committed: [OrderedRoomWriteCommit]) throws -> [SendMessageOutcome] {
        guard committed.count == requests.count else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        var outcomes = Array<SendMessageOutcome?>(repeating: nil, count: requests.count)
        for item in committed {
            guard requests.indices.contains(item.originalIndex) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            outcomes[item.originalIndex] = try roomWritePersistedAcceptanceOutcome(item.commit.outcome)
        }
        guard outcomes.allSatisfy({ $0 != nil }) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        return outcomes.compactMap { $0 }
    }

}
