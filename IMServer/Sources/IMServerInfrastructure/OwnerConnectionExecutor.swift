import Foundation
import IMServerApplication
import IMServerContracts
import IMActorContracts
import IMCore
import Synchronization
import _Concurrency

/// Scoped to one exclusively owned physical connection. Each turn gets its own
/// execution copy and post-commit collector; none of these captures may escape
/// the connection callback except the connection-free finalization action.
package struct OwnerConnectionExecutor: Sendable {
    package let isUsable: @Sendable () -> Bool
    package let observeClose: @Sendable (@escaping @Sendable () -> Void) -> @Sendable () -> Void
    package let confirmIdle: @Sendable () async -> Bool
    package let makeTurn: @Sendable () -> OwnerConnectionTurn
    package var independentlySettledTurns = false
    package var taskExecutor: (any TaskExecutor)? = nil
}

package struct OwnerConnectionTurn: Sendable {
    package var executeGroup: (@Sendable ([PreparedMessageSendBatch], CapacityProfile,
        AcceptanceIDFactory, @escaping @Sendable () -> Date) async throws -> [ScheduledSendOutcome]?)? = nil
    package let finalize: @Sendable () async -> Void
    package let execute: @Sendable (PreparedMessageSendBatch, CapacityProfile,
        AcceptanceIDFactory, @escaping @Sendable () -> Date) async throws -> [RoomMessagingResult]
}

public typealias RoomSendPreparation = @Sendable ([MessageSendOperationCommand],
    RoomActivationToken, ContinuousClock.Instant) async throws -> PreparedMessageSendBatch

/// One lease for an entire worker session, not one message or room transaction.
package typealias ScheduledSendConnection = @Sendable (ContinuousClock.Instant,
    @escaping @Sendable (OwnerConnectionExecutor) async throws -> Void) async throws -> Void
package typealias ScheduledSendExecution = @Sendable (OwnerConnectionTurn,
    PreparedMessageSendBatch) async throws -> [RoomMessagingResult]

package typealias ScheduledGroupExecution = @Sendable (OwnerConnectionTurn,
    [PreparedMessageSendBatch]) async throws -> [ScheduledSendOutcome]?

/// Result of one room in a settled cross-room transaction. Its publication
/// captures only synchronous in-memory state and post-commit notifications.
package struct ScheduledSendOutcome: Sendable {
    let result: Result<[RoomMessagingResult], any Error>
    let finalize: @Sendable () -> Void
}

package final class OwnerPostCommitWork: Sendable {
    private let actions = Mutex<[@Sendable () async -> Void]>([])
    package func append(_ action: @escaping @Sendable () async -> Void) { actions.withLock { $0.append(action) } }
    package func finish() async {
        let pending = actions.withLock { value in
            let pending = value
            value.removeAll()
            return pending
        }
        // These nonthrowing memory/notification actions must finish even when the
        // room task's caller has cancelled after a confirmed durable commit.
        for action in pending { await action() }
    }
}

/// The physical close future retains only this disarmable callback, never the
/// dispatcher after its worker has released the connection scope.
package final class MessageWriteConnectionCloseObservation: Sendable {
    private let callback: Mutex<(@Sendable () -> Void)?>
    package init(_ callback: @escaping @Sendable () -> Void) { self.callback = Mutex(callback) }
    package func notify() { callback.withLock { value in let result = value; value = nil; return result }?() }
    package func disarm() { callback.withLock { $0 = nil } }
}
