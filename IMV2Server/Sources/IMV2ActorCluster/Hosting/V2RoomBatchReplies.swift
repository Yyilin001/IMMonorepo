import IMV2ActorContracts
import Synchronization

/// One consumer writes the ordered parts. A physical batch reserves one result
/// slot per admitted operation, including while the writer is suspended.
final class V2RoomBatchReplies: Sendable {
    struct Item: Sendable {
        let reply: V2RoomMessageBatchReplyItem
        let trace: V2SendPathTrace?
    }
    struct Page: Sendable {
        let items: [Item]
        let finished: Bool
    }
    private struct State {
        var ready: [Item] = []
        var published: UInt32 = 0
        var remaining: Int
        var cancelled = false
        var withdrawals: [Int: @Sendable () -> Void] = [:]
        var reader: CheckedContinuation<Void, Never>?
        mutating func takeIfReady() -> Page? {
            guard !ready.isEmpty || remaining == 0 else { return nil }
            let items = ready
            ready = []
            return Page(items: items, finished: remaining == 0)
        }
    }
    private let state: Mutex<State>
    private let count: Int
    private let settled: (@Sendable (Int) -> Void)?
    private let trace: V2SendPathTrace?

    init(count: Int, settled: (@Sendable (Int) -> Void)?, trace: V2SendPathTrace?) {
        precondition((1...V2RoomMessageBatchItem.maximumCount).contains(count) && count <= UInt32.bitWidth)
        self.count = count
        self.settled = settled
        self.trace = trace
        state = Mutex(State(remaining: count))
    }

    func publish(_ index: Int, _ outcome: V2RoomMessageBatchOutcome, trace itemTrace: V2SendPathTrace?) {
        // The slot was reserved when the batch was accepted. Settle the physical
        // item even if the writer is busy with an earlier packet. No I/O here.
        itemTrace?.mark("item_result_published")
        settled?(index)
        let reader = state.withLock { value -> CheckedContinuation<Void, Never>? in
            let bit = UInt32(1) << index
            precondition(value.published & bit == 0)
            value.published |= bit
            value.withdrawals[index] = nil
            value.ready.append(.init(reply: .init(index: index, outcome: outcome), trace: itemTrace))
            itemTrace?.mark("item_result_enqueued")
            if value.remaining == count { trace?.mark("receiver_batch_first_room_result") }
            value.remaining -= 1
            if value.remaining == 0 { trace?.mark("receiver_batch_last_room_result") }
            defer { value.reader = nil }
            return value.reader
        }
        reader?.resume()
    }

    func registerWithdrawal(_ withdraw: @escaping @Sendable () -> Void, for index: Int) {
        let cancel = state.withLock { value in
            guard value.published & (UInt32(1) << index) == 0 else { return false }
            guard !value.cancelled else { return true }
            value.withdrawals[index] = withdraw
            return false
        }
        if cancel { withdraw() }
    }

    func cancelQueued() {
        let withdrawals = state.withLock { value in
            value.cancelled = true
            let owned = value.withdrawals
            value.withdrawals = [:]
            return owned
        }
        for withdraw in withdrawals.values { withdraw() }
    }

    /// Cancellation withdraws queued room work. The reader still waits for all
    /// genuinely dispatched operations and never synthesizes their outcome.
    func next() async -> Page {
        if let page = state.withLock({ $0.takeIfReady() }) { return page }
        await withCheckedContinuation { caller in
            let wake = state.withLock { value in
                guard value.remaining > 0, value.ready.isEmpty else { return true }
                precondition(value.reader == nil)
                value.reader = caller
                return false
            }
            if wake { caller.resume() }
        }
        // Only this reader removes completed items.
        return state.withLock { $0.takeIfReady()! }
    }
}
