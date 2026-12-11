import Foundation
import Synchronization
import IMCore
import IMActorContracts
import IMServerContracts
import IMServerGateway

/// Both remote repairs and local cold refreshes share this bounded owner.
/// A late stronger request waits for another pass, never an older result.
actor GatewayJournalRecoveryCoordinator {
    struct Work: Sendable {
        let batch: RealtimeJournalProjectionBatch
        let service: String
        var minimumCut: Int64
        var interestRevision: UInt64
        var controls: GatewayJournalRecoveryControls
        var baseline: Proof? = nil // Only the owner supplies a previously installed witness.
        var key: Key { .init(source: batch.source, service: service, fence: batch.fence) }
        mutating func merge(_ other: Work) {
            minimumCut = max(minimumCut, other.minimumCut)
            interestRevision = max(interestRevision, other.interestRevision)
            for (user, version) in other.controls.versions { controls.versions[user] = max(controls.versions[user] ?? 0, version) }
            controls.devices.formUnion(other.controls.devices)
            for (user, rooms) in other.controls.membershipRooms { controls.membershipRooms[user, default: []].formUnion(rooms) }
            for (user, version) in other.controls.membershipVersions { controls.membershipVersions[user] = max(controls.membershipVersions[user] ?? 0, version) }
        }
        var isBounded: Bool {
            controls.versions.count <= 65536 && controls.devices.count <= 65536
                && controls.membershipRooms.values.reduce(0, { $0 + $1.count }) <= 65536
                && controls.membershipVersions.count <= 65536
        }
    }
    struct Key: Hashable, Sendable {
        let source: RealtimeJournalSource
        let service: String
        let publisher: UUID
        let sourceEpoch: Int64
        let sourceToken: UUID
        let routingEpoch: Int64
        let routingToken: UUID
        let session: UUID
        let revision: Int64
        let gateway: UUID
        func sameAuthority(as other: Key) -> Bool {
            source == other.source && service == other.service && publisher == other.publisher
                && sourceEpoch == other.sourceEpoch && sourceToken == other.sourceToken
                && routingEpoch == other.routingEpoch && routingToken == other.routingToken
                && session == other.session && gateway == other.gateway
        }
        init(source: RealtimeJournalSource, service: String, fence: RealtimeJournalProjectionFence) {
            self.source = source; self.service = service; publisher = fence.publisherIncarnationID
            sourceEpoch = fence.sourceLeaseEpoch; sourceToken = fence.sourceLeaseToken
            routingEpoch = fence.routingPartitionEpoch; routingToken = fence.routingLeaseToken
            session = fence.sessionID; revision = fence.interestGeneration; gateway = fence.gatewayIncarnationID
        }
    }
    struct Proof: Sendable {
        let cut: Int64
        let interestRevision: UInt64
        let versions: [UserID: UInt64]
        var interests: Set<GatewayJournalUserControlInterest> = []
        /// Local device state was read, or the checked interest selection proved
        /// the changed device has no local socket. A new lifecycle cannot reuse it.
        var devices: Set<RealtimeJournalDeviceKey> = []
        /// All side effects represented by these requirements already settled.
        let controls: GatewayJournalRecoveryControls
        func satisfies(_ work: Work, requireCut: Bool = true) -> Bool {
            (!requireCut || cut >= work.minimumCut) && interestRevision >= work.interestRevision
                && work.controls.versions.allSatisfy { max(versions[$0.key, default: 0], controls.versions[$0.key, default: 0]) >= $0.value }
                && work.controls.devices.isSubset(of: devices)
                && work.controls.membershipVersions.allSatisfy { controls.membershipVersions[$0.key, default: 0] >= $0.value }
                && work.controls.membershipRooms.allSatisfy { $0.value.isSubset(of: controls.membershipRooms[$0.key] ?? []) }
        }
    }
    enum Reason: String, CaseIterable, Sendable {
        case requested, cacheHit, joined, executed, followup, failed, cancelled
        case firstBaseline, generationChanged, interestsChanged, requirementsAdvanced, bindingUnavailable
        case replayAdvanced, replayFallback, snapshotLoaded, incrementalLoaded, selectedConnections, sourceProofQueries, sourceProofPartitions
    }
    private static let metrics = Mutex<[Reason: UInt64]>([:])
    nonisolated static func record(_ reason: Reason, amount: UInt64 = 1) { metrics.withLock { $0[reason, default: 0] += amount } }
    nonisolated static func prometheus() -> String {
        let values = metrics.withLock { $0 }
        var lines = ["# HELP im_gateway_journal_recovery_total Shared local/remote control recovery by fixed reason. Reasons overlap; execution counts are actual passes, selectedConnections counts DB-read tickets, sourceProofPartitions counts requested partitions.",
                     "# TYPE im_gateway_journal_recovery_total counter"]
        for reason in Reason.allCases { lines.append("im_gateway_journal_recovery_total{reason=\"\(reason.rawValue)\"} \(values[reason, default: 0])") }
        return lines.joined(separator: "\n") + "\n"
    }
    private struct Waiter {
        let ticket: UInt64
        let work: Work
        let continuation: CheckedContinuation<Proof, any Error>
    }
    private struct Pending {
        var work: Work
        var waiters: [Waiter]
    }
    private let maximumSources: Int
    private let coalesceDelay: Duration
    private let execute: @Sendable (Work) async throws -> Proof
    private let isCurrent: @Sendable (Work, Proof) -> Bool
    private var pending: [Key: Pending] = [:]
    private var coalescing: [RealtimeJournalSource: (key: Key, task: Task<Void, Never>)] = [:]
    private var queue: [Key] = []
    private var queueOffset = 0
    private var actual: [Key: Task<Void, Never>] = [:]
    private var completed: [RealtimeJournalSource: (Key, Proof)] = [:]
    private var waiting = 0
    private var closed = false
    private var nextWaiter: UInt64 = 0
    struct Snapshot: Sendable {
        let waiting: Int
        let actual: Int
        let queued: Int
        let cached: Int
        let closed: Bool
    }
    func snapshot() -> Snapshot {
        .init(waiting: waiting, actual: actual.count, queued: queue.count - queueOffset,
              cached: completed.count, closed: closed)
    }

    init(maximumSources: Int = 256,
         coalesceDelay: Duration = .zero,
         isCurrent: @escaping @Sendable (Work, Proof) -> Bool,
         execute: @escaping @Sendable (Work) async throws -> Proof) {
        self.maximumSources = maximumSources; self.coalesceDelay = coalesceDelay
        self.isCurrent = isCurrent; self.execute = execute
    }
    func run(_ work: Work) async throws -> Proof {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        Self.record(.requested)
        if let (key, proof) = completed[work.batch.source] {
            if key == work.key, proof.interestRevision == work.interestRevision,
               proof.satisfies(work, requireCut: false), isCurrent(work, proof) {
                // The live receiver proves the requested cut was already applied
                // with installed floors. No new DB snapshot is needed merely
                // because the cached recovery finished at an earlier checkpoint.
                let advanced = Proof(cut: max(proof.cut, work.minimumCut), interestRevision: proof.interestRevision,
                    versions: proof.versions, interests: proof.interests, devices: proof.devices, controls: proof.controls)
                completed[work.batch.source] = (key, advanced)
                Self.record(.cacheHit); return advanced
            }
            if key != work.key { Self.record(.generationChanged) }
            else if proof.interestRevision != work.interestRevision { Self.record(.interestsChanged) }
            else if !proof.satisfies(work) { Self.record(.requirementsAdvanced) }
            else { Self.record(.bindingUnavailable) }
        } else { Self.record(.firstBaseline) }
        let source = work.batch.source
        let coalescedSameAuthorityKey: Key? = coalescing[source].flatMap { entry in
            entry.key.sameAuthority(as: work.key) && actual[entry.key] == nil ? entry.key : nil
        }
        let targetKey: Key
        var merged: Work
        if let existingKey = coalescedSameAuthorityKey, let existingPending = pending[existingKey], !existingPending.waiters.isEmpty {
            if work.key.revision >= existingKey.revision {
                targetKey = work.key
                merged = work
                merged.merge(existingPending.work)
            } else {
                targetKey = existingKey
                merged = existingPending.work
                merged.merge(work)
            }
        } else {
            guard waiting < 4096, pending[work.key] != nil || pending.count < maximumSources else {
                throw RealtimePublicationBackpressure.receiverQueue
            }
            targetKey = work.key
            merged = pending[work.key].flatMap { $0.waiters.isEmpty ? nil : $0.work } ?? work
            merged.merge(work)
        }
        guard waiting < 4096, merged.isBounded else { throw RealtimePublicationBackpressure.receiverQueue }
        nextWaiter &+= 1
        precondition(nextWaiter != 0)
        let ticket = nextWaiter
        return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            waiting += 1
            if let existingKey = coalescedSameAuthorityKey, var value = pending.removeValue(forKey: existingKey) {
                Self.record(.joined)
                value.work = merged
                value.waiters.append(.init(ticket: ticket, work: work, continuation: continuation))
                pending[targetKey] = value
                if var entry = coalescing[source] {
                    entry.key = targetKey
                    coalescing[source] = entry
                }
            } else if var value = pending[targetKey] {
                Self.record(.joined)
                value.work = merged; value.waiters.append(.init(ticket: ticket, work: work, continuation: continuation))
                pending[targetKey] = value
            } else {
                pending[targetKey] = .init(work: merged, waiters: [.init(ticket: ticket, work: work, continuation: continuation)])
                if coalesceDelay > .zero && coalescing[source] == nil {
                    let delay = coalesceDelay
                    let timerTask = Task { [weak self] in
                        do { try await Task.sleep(for: delay) } catch { return }
                        await self?.flushCoalesced(source)
                    }
                    coalescing[source] = (key: targetKey, task: timerTask)
                } else {
                    queue.append(targetKey)
                    admit()
                }
            }
        }
        } onCancel: {
            Task { await self.cancel(source, ticket: ticket) }
        }
    }
    private func flushCoalesced(_ source: RealtimeJournalSource) {
        guard let entry = coalescing.removeValue(forKey: source) else { return }
        guard !closed, let value = pending[entry.key], !value.waiters.isEmpty else { return }
        if actual[entry.key] == nil {
            queue.append(entry.key)
            admit()
        }
    }
    private func cancel(_ source: RealtimeJournalSource, ticket: UInt64) {
        guard let key = pending.keys.first(where: { $0.source == source && (pending[$0]?.waiters.contains(where: { $0.ticket == ticket }) == true) }),
              var value = pending[key],
              let index = value.waiters.firstIndex(where: { $0.ticket == ticket }) else { return }
        let waiter = value.waiters.remove(at: index)
        waiting -= 1; Self.record(.cancelled)
        waiter.continuation.resume(throwing: CancellationError())
        if let first = value.waiters.first {
            value.work = first.work
            for waiter in value.waiters.dropFirst() { value.work.merge(waiter.work) }
        }
        if value.waiters.isEmpty, actual[key] == nil {
            if coalescing[source]?.key == key {
                coalescing.removeValue(forKey: source)?.task.cancel()
            }
            pending.removeValue(forKey: key)
        } else {
            pending[key] = value
        }
        if value.waiters.isEmpty, actual[key] != nil { actual[key]?.cancel() }
    }
    private func admit() {
        while !closed, actual.count < 4, queueOffset < queue.count {
            let key = queue[queueOffset]; queueOffset += 1
            if queueOffset >= 64 { queue.removeFirst(queueOffset); queueOffset = 0 }
            guard actual[key] == nil, let value = pending[key] else { continue }
            if value.waiters.isEmpty { pending.removeValue(forKey: key); continue }
            var work = value.work
            if let (installedKey, proof) = completed[key.source], installedKey.sameAuthority(as: key) {
                work.baseline = proof
            }
            let workSnapshot = work
            Self.record(.executed)
            actual[key] = Task {
                let result: Result<Proof, any Error>
                do {
                    try Task.checkCancellation()
                    let proof = try await execute(workSnapshot)
                    try Task.checkCancellation()
                    result = .success(proof)
                }
                catch { result = .failure(error) }
                finished(key, result: result)
            }
        }
    }
    private func finished(_ key: Key, result: Result<Proof, any Error>) {
        actual.removeValue(forKey: key)
        guard var value = pending.removeValue(forKey: key) else { return }
        if case .success(let proof) = result, !closed {
            // A late predecessor may settle its callers, but cannot replace a
            // newer installed baseline. Validate the actual completed cut rather
            // than stronger requirements that arrived while this pass awaited SQL.
            var cachedWork = value.work
            cachedWork.minimumCut = proof.cut; cachedWork.interestRevision = proof.interestRevision
            let predecessor = completed[key.source].map {
                $0.0.sameAuthority(as: key) && $0.1.interestRevision > proof.interestRevision
            } ?? false
            if !predecessor, isCurrent(cachedWork, proof),
               completed[key.source] != nil || completed.count < maximumSources {
                completed[key.source] = (key, proof)
            }
            var remaining: [Waiter] = []
            for waiter in value.waiters {
                if proof.satisfies(waiter.work) {
                    waiting -= 1; waiter.continuation.resume(returning: proof)
                } else { remaining.append(waiter) }
            }
            if !remaining.isEmpty {
                Self.record(.followup)
                value.waiters = remaining; value.work = remaining[0].work
                for waiter in remaining.dropFirst() { value.work.merge(waiter.work) }
                pending[key] = value; queue.append(key)
            }
        } else {
            Self.record(.failed)
            waiting -= value.waiters.count
            for waiter in value.waiters {
                if closed { waiter.continuation.resume(throwing: CancellationError()) }
                else { waiter.continuation.resume(with: result) }
            }
        }
        admit()
    }
    func close() async {
        closed = true; completed.removeAll()
        for (_, entry) in coalescing { entry.task.cancel() }
        coalescing.removeAll()
        for key in Array(pending.keys) where actual[key] == nil {
            if let value = pending.removeValue(forKey: key) {
                waiting -= value.waiters.count
                for waiter in value.waiters { waiter.continuation.resume(throwing: CancellationError()) }
            }
        }
        queue.removeAll(); queueOffset = 0
        let running = Array(actual.values)
        for task in running { task.cancel() }
        for task in running { await task.value }
    }
}
