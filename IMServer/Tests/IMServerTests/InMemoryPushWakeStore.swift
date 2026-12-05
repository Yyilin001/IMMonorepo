@testable import IMServerApplication
import Foundation
import IMCore

struct PushDispatchSeed: Sendable {
    let wake: GenericPushWake
    let campaignEnabled: Bool
    let request: PushAdmissionRequest
    let budget: PushDeviceBudget

    init(wake: GenericPushWake, campaignEnabled: Bool, request: PushAdmissionRequest, budget: PushDeviceBudget) {
        self.wake = wake
        self.campaignEnabled = campaignEnabled
        self.request = request
        self.budget = budget
    }
}

actor InMemoryPushWakeStore: PushWakeStore {
    private enum State: Sendable { case pending, claimed(PushWakeLease), sent, suppressed(PushSuppressionReason) }
    private struct Entry: Sendable { var seed: PushDispatchSeed; var state: State }
    private var entries: [UUID: Entry]

    init(seeds: [PushDispatchSeed]) {
        entries = Dictionary(uniqueKeysWithValues: seeds.map { ($0.wake.dispatchID, Entry(seed: $0, state: .pending)) })
    }

    func claimAdmitted(now _: Date, leaseDuration _: TimeInterval, limit: Int) throws -> [PushWakeLease] {
        guard limit > 0 else { return [] }
        var result: [PushWakeLease] = []
        for id in entries.keys.sorted(by: { $0.uuidString < $1.uuidString }) where result.count < limit {
            guard var entry = entries[id], case .pending = entry.state else { continue }
            let admission = try PushAdmissionEvaluator.evaluate(campaignEnabled: entry.seed.campaignEnabled, request: entry.seed.request, budget: entry.seed.budget)
            switch admission {
            case .suppressed(let reason):
                entry.state = .suppressed(reason)
            case .allowed(let nextBudget):
                let lease = PushWakeLease(wake: entry.seed.wake, claimToken: UUID())
                entry.seed = .init(wake: entry.seed.wake, campaignEnabled: entry.seed.campaignEnabled, request: entry.seed.request, budget: nextBudget)
                entry.state = .claimed(lease)
                result.append(lease)
            }
            entries[id] = entry
        }
        return result
    }

    func markSent(_ lease: PushWakeLease, now _: Date) {
        guard var entry = entries[lease.wake.dispatchID], case .claimed(let active) = entry.state, active == lease else { return }
        entry.state = .sent
        entries[lease.wake.dispatchID] = entry
    }

    func suppress(_ lease: PushWakeLease, reason: PushSuppressionReason) {
        guard var entry = entries[lease.wake.dispatchID], case .claimed(let active) = entry.state, active == lease else { return }
        entry.state = .suppressed(reason)
        entries[lease.wake.dispatchID] = entry
    }

    func release(_ lease: PushWakeLease) {
        guard var entry = entries[lease.wake.dispatchID], case .claimed(let active) = entry.state, active == lease else { return }
        entry.state = .pending
        entries[lease.wake.dispatchID] = entry
    }

    func suppressionReason(for dispatchID: UUID) -> PushSuppressionReason? {
        guard let entry = entries[dispatchID], case .suppressed(let reason) = entry.state else { return nil }
        return reason
    }
}
