import Foundation
import IMClientPlatform

/// One physical download's monotonic demand, shared by its independently
/// cancellable readers. The small synchronous registration boundary closes the
/// race between observing a new priority and enqueuing a scheduler waiter.
final class ByteTransferDemand: Sendable {
    private struct State: Sendable {
        var priority: NetworkWorkPriority
        var observers: [UUID: @Sendable (NetworkWorkPriority) -> Void] = [:]
    }
    private let state: Lock<State>
    init(priority: NetworkWorkPriority) { state = Lock(initialState: .init(priority: priority)) }
    var priority: NetworkWorkPriority { state.withLock { $0.priority } }

    func promote(to priority: NetworkWorkPriority) {
        let observers = state.withLock { state -> [@Sendable (NetworkWorkPriority) -> Void] in
            guard priority.rawValue < state.priority.rawValue else { return [] }
            state.priority = priority
            return Array(state.observers.values)
        }
        for observer in observers { observer(priority) }
    }

    func observe(_ id: UUID, change: @escaping @Sendable (NetworkWorkPriority) -> Void) -> NetworkWorkPriority {
        state.withLock { state in state.observers[id] = change; return state.priority }
    }
    func removeObserver(_ id: UUID) { _ = state.withLock { $0.observers.removeValue(forKey: id) } }
    var observerCount: Int { state.withLock { $0.observers.count } }
}

enum ByteTransferWorkScope {
    @TaskLocal static var demand: ByteTransferDemand?
}
