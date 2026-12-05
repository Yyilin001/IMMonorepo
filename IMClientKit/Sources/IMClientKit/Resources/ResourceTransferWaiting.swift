import Foundation
import IMClientPlatform

public enum ResourceTransferWaitingReason: Equatable, Sendable {
    case network, networkPolicy, transferSlot, requestSlot, serviceCooldown
}

struct ResourceTransferWaitContext: Sendable {
    let transfer: ManagedResourceTransferID
    let hub: ResourceTransferProgressHub
    func begin(_ reason: ResourceTransferWaitingReason) -> ResourceTransferWaitReporter? { hub.beginWait(transfer: transfer, reason: reason) }
}
enum ResourceTransferWaitScope {
    @TaskLocal static var context: ResourceTransferWaitContext?
}
struct ResourceTransferWaitReporter: Sendable {
    let id: UUID
    let hub: ResourceTransferProgressHub
    func update(_ reason: ResourceTransferWaitingReason) { hub.updateWait(id, reason: reason) }
    func end() { hub.endWait(id) }
}

extension ResourceTransferSnapshot {
    func applyingTransferWaiting(_ waiting: [ManagedResourceTransferID: ResourceTransferWaitingReason]) -> Self {
        guard case .available(let page) = self else { return self }
        return .available(.init(entries: page.entries.map { item in
            var item = item
            let accepts = [.queued, .resolvingMetadata, .preparing, .transferring, .confirming].contains(item.phase)
                && !(item.purpose == .serverImport && item.phase == .transferring)
            // A different consumer waiting for authorization cannot hide actual
            // byte progress, a user pause, failure or a business terminal fact.
            let activeBytes = item.attemptProgress.map { $0.transferredBytes > 0 } ?? false
            item.waitingReason = accepts && !activeBytes ? waiting[item.id] : nil
            if item.waitingReason != nil { item.attemptProgress = nil }
            return item
        }, nextCursor: page.nextCursor))
    }
}

/// Bridges serial Foundation delegate events into the account observation hub.
/// It owns no request/permit and never changes durable transfer state. Cancellation
/// closes the observation immediately; the transport still drains its real task.
final class ResourceConnectivityObservation: Sendable {
    private enum State: Sendable {
        case pending, waiting(ResourceTransferWaitReporter?), finished
    }
    private let state = Lock<State>(initialState: .pending)
    private let context: ResourceTransferWaitContext?
    init(context: ResourceTransferWaitContext? = ResourceTransferWaitScope.context) { self.context = context }
    func waiting() {
        state.withLock { value in
            guard case .pending = value else { return }
            value = .waiting(context?.begin(.network))
        }
    }
    /// Headers or positive body bytes prove the initial connectivity wait ended.
    /// Late waiting callbacks cannot resurrect a cancelled or already active task.
    func finish() {
        state.withLock { value in
            if case .waiting(let reporter) = value { reporter?.end() }
            value = .finished
        }
    }
}
