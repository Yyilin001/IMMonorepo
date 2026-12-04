import Foundation
import IMActorSystem
import Synchronization

/// The common bank is entered only for session changes and cumulative window
/// updates. A business completion deposits in its session's ledger. A later
/// control request can reuse those units for any Gateway.
final class V2CoreSendCapacity: Sendable {
    private struct Bank: Sendable {
        var free: V2RoomSendCost
        var active: [V2ActorServiceID: V2CoreSendAccount] = [:]
        var order: [V2ActorServiceID] = []
        var cursor = 0
    }
    let maximum: V2RoomSendCost
    private let bank: Mutex<Bank>
    init(maximum: V2RoomSendCost) {
        precondition(maximum.requests > 0 && maximum.bytes > 0)
        self.maximum = maximum
        bank = Mutex(.init(free: maximum))
    }

    func open(_ service: V2ActorServiceID, session: UUID, maximumGap: Int) -> V2CoreSendAccount {
        bank.withLock { bank in
            if let old = bank.active[service] {
                if old.session == session { return old }
                bank.free = try! bank.free.adding(old.seal())
            } else { bank.order.append(service) }
            let account = V2CoreSendAccount(owner: self, service: service, session: session, maximumGap: maximumGap)
            bank.active[service] = account
            return account
        }
    }

    func snapshot() -> [String: UInt64] {
        bank.withLock { bank in
            var unclaimed = V2RoomSendCost.zero, completed = V2RoomSendCost.zero, work = V2RoomSendCost.zero
            for account in bank.active.values {
                let (credit, pending, held) = account.occupancy
                unclaimed = try! unclaimed.adding(credit)
                completed = try! completed.adding(pending)
                work = try! work.adding(held)
            }
            let detached = try! maximum.subtracting(bank.free).subtracting(unclaimed).subtracting(completed).subtracting(work)
            return ["maximum_requests": maximum.requests, "maximum_bytes": maximum.bytes,
                    "free_requests": bank.free.requests, "free_bytes": bank.free.bytes,
                    "unclaimed_requests": unclaimed.requests, "unclaimed_bytes": unclaimed.bytes,
                    "pending_return_requests": completed.requests, "pending_return_bytes": completed.bytes,
                    "executing_requests": work.requests, "executing_bytes": work.bytes,
                    "fenced_requests": detached.requests, "fenced_bytes": detached.bytes,
                    "sessions": UInt64(bank.active.count)]
        }
    }

    func retire(_ account: V2CoreSendAccount) {
        bank.withLock { bank in
            guard bank.active[account.service] === account else { return }
            bank.active.removeValue(forKey: account.service)
            bank.order.removeAll { $0 == account.service }
            bank.free = try! bank.free.adding(account.seal())
        }
    }

    fileprivate func lateCompletion(_ cost: V2RoomSendCost) {
        bank.withLock { $0.free = try! $0.free.adding(cost) }
    }

    func update(_ account: V2CoreSendAccount, demand: V2RoomSendCost, returned: V2RoomSendCost) throws -> V2RoomSendCost {
        try bank.withLock { bank in
            guard bank.active[account.service] === account else { throw V2RoomSendWindowError.staleSession }
            let delta = try account.record(demand: demand, returned: returned)
            bank.free = try bank.free.adding(delta)
            for peer in bank.active.values { bank.free = try bank.free.adding(peer.harvest()) }
            let count = bank.order.count
            let quantum = V2RoomSendCost(requests: max(1, maximum.requests / UInt64(count)),
                                         bytes: max(1, maximum.bytes / UInt64(count)))
            let start = bank.cursor % count
            bank.cursor = (start + 1) % count
            for i in 0..<count {
                let peer = bank.active[bank.order[(start + i) % count]]!
                let assigned = try peer.assign(upTo: quantum.limited(to: bank.free))
                bank.free = try bank.free.subtracting(assigned)
                if bank.free == .zero { break }
            }
            return account.granted
        }
    }
}

extension V2RoomSendCost {
    func limited(to other: Self) -> Self {
        .init(requests: min(requests, other.requests), bytes: min(bytes, other.bytes))
    }
    func deficit(having other: Self) -> Self {
        .init(requests: requests - min(requests, other.requests), bytes: bytes - min(bytes, other.bytes))
    }
}

final class V2CoreSendAccount: Sendable {
    private struct State: Sendable {
        var ledger: V2RoomCoreSessionWindow
        var completed = V2RoomSendCost.zero
        var work = V2RoomSendCost.zero
        var demand = V2RoomSendCost.zero
        var paths: [ObjectIdentifier: IMReplyChannelState] = [:]
        var sealed = false
    }
    private var owner: V2CoreSendCapacity? { ownerRef.value }
    private final class OwnerRef: @unchecked Sendable {
        weak var value: V2CoreSendCapacity?
        init(_ value: V2CoreSendCapacity) { self.value = value }
    }
    private let ownerRef: OwnerRef
    let service: V2ActorServiceID
    let session: UUID
    let maximumClaim: V2RoomSendCost
    private let state: Mutex<State>
    var granted: V2RoomSendCost { state.withLock { $0.ledger.granted } }

    fileprivate init(owner: V2CoreSendCapacity, service: V2ActorServiceID, session: UUID, maximumGap: Int) {
        self.ownerRef = OwnerRef(owner)
        self.service = service
        self.maximumClaim = .init(requests: min(UInt64(V2RoomMessageBatchItem.maximumCount), owner.maximum.requests),
                                  bytes: owner.maximum.bytes)
        self.session = session
        state = Mutex(.init(ledger: .init(sessionID: session, maximumGap: UInt64(maximumGap))))
    }

    fileprivate var occupancy: (V2RoomSendCost, V2RoomSendCost, V2RoomSendCost) {
        state.withLock { ($0.ledger.unclaimed, $0.completed, $0.work) }
    }

    func retire() { owner?.retire(self) }

    fileprivate func seal() -> V2RoomSendCost {
        state.withLock { state in
            state.sealed = true
            defer { state.completed = .zero }
            return try! state.ledger.fence().adding(state.completed)
        }
    }

    fileprivate func record(demand: V2RoomSendCost, returned: V2RoomSendCost) throws -> V2RoomSendCost {
        try state.withLock { state in
            let delta = try state.ledger.returnIdle(sessionID: session, cumulative: returned)
            // The target is cumulative and computed against the sender's balance.
            // Bytes already written to the socket can still be unclaimed on
            // this side. They must not suppress replenishment.
            state.demand = demand.deficit(having: state.ledger.granted)
            return delta
        }
    }

    fileprivate func assign(upTo cap: V2RoomSendCost) throws -> V2RoomSendCost {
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

    fileprivate func harvest() -> V2RoomSendCost {
        state.withLock { state in
            defer { state.completed = .zero }
            return state.completed
        }
    }

    func accept(_ claim: V2RoomSendClaim, measured: [UInt64], replyPath: IMReplyChannelState? = nil) throws {
        try state.withLock {
            try $0.ledger.accept(sessionID: session, batch: claim.batch, measuredBytes: measured, claimed: claim.cost)
            if let replyPath, $0.paths[ObjectIdentifier(replyPath)] == nil {
                $0.paths = $0.paths.filter { !$0.value.closed }
                $0.paths[ObjectIdentifier(replyPath)] = replyPath
            }
            $0.work = try! $0.work.adding(claim.cost)
        }
    }

    func finish(_ batch: UInt64, item: Int) {
        let late = state.withLock { state -> V2RoomSendCost in
            let cost = state.ledger.finish(batch: batch, item: item)
            state.work = try! state.work.subtracting(cost)
            if state.sealed { return cost }
            state.completed = try! state.completed.adding(cost)
            return .zero
        }
        if late != .zero { owner?.lateCompletion(late) }
    }
}
