import Foundation
import IMActorSystem
import Synchronization

/// The common bank is entered only for session changes and cumulative window
/// updates. A business completion deposits in its session's ledger. A later
/// control request can reuse those units for any Gateway.
final class CoreSendCapacity: Sendable {
    private struct Bank: Sendable {
        var free: RoomSendCost
        var active: [ActorServiceID: CoreSendAccount] = [:]
        var order: [ActorServiceID] = []
        var cursor = 0
    }
    let maximum: RoomSendCost
    private let bank: Mutex<Bank>
    init(maximum: RoomSendCost) {
        precondition(maximum.requests > 0 && maximum.bytes > 0)
        self.maximum = maximum
        bank = Mutex(.init(free: maximum))
    }

    func open(_ service: ActorServiceID, session: UUID, maximumGap: Int) -> CoreSendAccount {
        bank.withLock { bank in
            if let old = bank.active[service] {
                if old.session == session { return old }
                bank.free = bank.free.addingClamping(old.seal()).limited(to: maximum)
            } else { bank.order.append(service) }
            let account = CoreSendAccount(owner: self, service: service, session: session, maximumGap: maximumGap)
            bank.active[service] = account
            return account
        }
    }

    func snapshot() -> [String: UInt64] {
        bank.withLock { bank in
            var unclaimed = RoomSendCost.zero, completed = RoomSendCost.zero, work = RoomSendCost.zero
            for account in bank.active.values {
                let (credit, pending, held) = account.occupancy
                unclaimed = unclaimed.addingClamping(credit)
                completed = completed.addingClamping(pending)
                work = work.addingClamping(held)
            }
            let detached = maximum.subtractingClamping(bank.free).subtractingClamping(unclaimed).subtractingClamping(completed).subtractingClamping(work)
            return ["maximum_requests": maximum.requests, "maximum_bytes": maximum.bytes,
                    "free_requests": bank.free.requests, "free_bytes": bank.free.bytes,
                    "unclaimed_requests": unclaimed.requests, "unclaimed_bytes": unclaimed.bytes,
                    "pending_return_requests": completed.requests, "pending_return_bytes": completed.bytes,
                    "executing_requests": work.requests, "executing_bytes": work.bytes,
                    "fenced_requests": detached.requests, "fenced_bytes": detached.bytes,
                    "sessions": UInt64(bank.active.count)]
        }
    }

    func retire(_ account: CoreSendAccount) {
        bank.withLock { bank in
            guard bank.active[account.service] === account else { return }
            bank.active.removeValue(forKey: account.service)
            bank.order.removeAll { $0 == account.service }
            bank.free = bank.free.addingClamping(account.seal()).limited(to: maximum)
        }
    }

    fileprivate func lateCompletion(_ cost: RoomSendCost) {
        bank.withLock { $0.free = $0.free.addingClamping(cost).limited(to: maximum) }
    }

    func update(_ account: CoreSendAccount, demand: RoomSendCost, returned: RoomSendCost) throws -> RoomSendCost {
        try bank.withLock { bank in
            guard bank.active[account.service] === account else { throw RoomSendWindowError.staleSession }
            let delta = try account.record(demand: demand, returned: returned)
            bank.free = try bank.free.adding(delta)
            for peer in bank.active.values { bank.free = try bank.free.adding(peer.harvest()) }
            let count = bank.order.count
            let quantum = RoomSendCost(requests: max(1, maximum.requests / UInt64(count)),
                                         bytes: max(1, maximum.bytes / UInt64(count)))
            let start = bank.cursor % count
            bank.cursor = (start + 1) % count
            for i in 0..<count {
                guard let peer = bank.active[bank.order[(start + i) % count]] else { continue }
                let assigned = try peer.assign(upTo: quantum.limited(to: bank.free))
                bank.free = try bank.free.subtracting(assigned)
                if bank.free == .zero { break }
            }
            return account.granted
        }
    }
}

extension RoomSendCost {
    func limited(to other: Self) -> Self {
        .init(requests: min(requests, other.requests), bytes: min(bytes, other.bytes))
    }
    func deficit(having other: Self) -> Self {
        .init(requests: requests - min(requests, other.requests), bytes: bytes - min(bytes, other.bytes))
    }
    func addingClamping(_ other: Self) -> Self {
        let (r, ro) = requests.addingReportingOverflow(other.requests)
        let (b, bo) = bytes.addingReportingOverflow(other.bytes)
        if ro || bo { assertionFailure("RoomSendCost overflow in CoreSendCapacity") }
        return .init(requests: ro ? .max : r, bytes: bo ? .max : b)
    }
    func subtractingClamping(_ other: Self) -> Self {
        let (r, ro) = requests.subtractingReportingOverflow(other.requests)
        let (b, bo) = bytes.subtractingReportingOverflow(other.bytes)
        if ro || bo { assertionFailure("RoomSendCost underflow in CoreSendCapacity") }
        return .init(requests: ro ? 0 : r, bytes: bo ? 0 : b)
    }
}

final class CoreSendAccount: Sendable {
    private struct State: Sendable {
        var ledger: RoomCoreSessionWindow
        var completed = RoomSendCost.zero
        var work = RoomSendCost.zero
        var demand = RoomSendCost.zero
        var paths: [ObjectIdentifier: IMReplyChannelState] = [:]
        var sealed = false
    }
    private var owner: CoreSendCapacity? { ownerRef.value }
    private final class OwnerRef: @unchecked Sendable {
        weak var value: CoreSendCapacity?
        init(_ value: CoreSendCapacity) { self.value = value }
    }
    private let ownerRef: OwnerRef
    let service: ActorServiceID
    let session: UUID
    private let state: Mutex<State>
    var granted: RoomSendCost { state.withLock { $0.ledger.granted } }

    fileprivate init(owner: CoreSendCapacity, service: ActorServiceID, session: UUID, maximumGap: Int) {
        self.ownerRef = OwnerRef(owner)
        self.service = service
        self.session = session
        state = Mutex(.init(ledger: .init(sessionID: session, maximumGap: UInt64(maximumGap))))
    }

    fileprivate var occupancy: (RoomSendCost, RoomSendCost, RoomSendCost) {
        state.withLock { ($0.ledger.unclaimed, $0.completed, $0.work) }
    }

    func retire() { owner?.retire(self) }

    fileprivate func seal() -> RoomSendCost {
        state.withLock { state in
            state.sealed = true
            defer { state.completed = .zero }
            return state.ledger.fence().addingClamping(state.completed)
        }
    }

    fileprivate func record(demand: RoomSendCost, returned: RoomSendCost) throws -> RoomSendCost {
        try state.withLock { state in
            let delta = try state.ledger.returnIdle(sessionID: session, cumulative: returned)
            // The target is cumulative and computed against the sender's balance.
            // Bytes already written to the socket can still be unclaimed on
            // this side. They must not suppress replenishment.
            state.demand = demand.deficit(having: state.ledger.granted)
            return delta
        }
    }

    fileprivate func assign(upTo cap: RoomSendCost) throws -> RoomSendCost {
        try state.withLock { state in
            // Existing signed grants are valid. Withhold additional capacity
            // while this session cannot drain its physical data replies.
            guard !state.paths.values.contains(where: { $0.blocked }) else { return .zero }
            let amount = state.demand.limited(to: cap)
            _ = try state.ledger.grant(amount)
            // Demand is a one-shot request. New business consumption must not
            // automatically replenish an idle sender without a new poll.
            state.demand = try state.demand.subtracting(amount)
            return amount
        }
    }

    fileprivate func harvest() -> RoomSendCost {
        state.withLock { state in
            defer { state.completed = .zero }
            return state.completed
        }
    }

    func accept(_ claim: RoomSendClaim, measured: [UInt64], replyPath: IMReplyChannelState? = nil) throws {
        try state.withLock {
            try $0.ledger.accept(sessionID: session, batch: claim.batch, measuredBytes: measured, claimed: claim.cost)
            if let replyPath, $0.paths[ObjectIdentifier(replyPath)] == nil {
                $0.paths = $0.paths.filter { !$0.value.closed }
                $0.paths[ObjectIdentifier(replyPath)] = replyPath
            }
            $0.work = $0.work.addingClamping(claim.cost)
        }
    }

    func finish(_ batch: UInt64, item: Int) {
        let late = state.withLock { state -> RoomSendCost in
            let cost = state.ledger.finish(batch: batch, item: item)
            state.work = state.work.subtractingClamping(cost)
            if state.sealed { return cost }
            state.completed = state.completed.addingClamping(cost)
            return .zero
        }
        if late != .zero { owner?.lateCompletion(late) }
    }
}
