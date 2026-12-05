import Foundation
import IMActorContracts
import IMServerApplication
import IMServerContracts

/// One pool-local dispatcher owns room fairness, physical connection capacity,
/// cancellation and drain. Room execution remains occupied through finalization.
public final class DurableSendOperationOwnerBatcher: SendOperationOwnerMetricsReading, Sendable {
    private let dispatcher: PhysicalSendDispatcher

    // Fixed roots may retain the dispatcher while parked, but must not retain
    // its owner forever. Explicit shutdown remains the awaited drain boundary.
    deinit { dispatcher.requestShutdown() }

    public convenience init(store: PostgresMessageSendOperationStore, capacityProfile: CapacityProfile,
                identifiers: AcceptanceIDFactory = .init(), now: @escaping @Sendable () -> Date,
                configuration: SendOperationSchedulingConfiguration,
                maximumRetainedBytes: Int) throws {
        guard let capacity = store.scheduledSendConnectionCapacity, capacity > 0 else {
            throw ActorContractError.invalidConfiguration("message send requires physical connection capacity")
        }
        self.init(store: store, configuration: configuration,
            maximumRetainedBytes: maximumRetainedBytes,
            resourceDemandLimit: capacity,
            scheduledConnection: { deadline, body in
                try await store.withMessageWriteConnection(deadline: deadline, pipelineDepth: configuration.pipelineDepth, body)
            }, scheduledGroup: { turn, handles in
                try await turn.executeGroup?(handles, capacityProfile, identifiers, now)
            }, scheduledExecute: { executor, prepared in
                try await executor.execute(prepared, capacityProfile, identifiers, now)
            })
    }

    /// Tests inject the same connection and execution boundaries used in production.
    package init(store: PostgresMessageSendOperationStore,
        configuration: SendOperationSchedulingConfiguration,
        maximumRetainedBytes: Int, resourceDemandLimit: Int,
        scheduledConnection: @escaping ScheduledSendConnection,
        scheduledGroup: ScheduledGroupExecution? = nil,
        scheduledExecute: @escaping ScheduledSendExecution) {
        dispatcher = PhysicalSendDispatcher(store: store, configuration: configuration,
            maximumRetainedBytes: maximumRetainedBytes, capacity: resourceDemandLimit,
            borrow: scheduledConnection, executeGroup: scheduledGroup, execute: scheduledExecute)
    }

    public func execute(_ prepared: PreparedMessageSendBatch) async throws -> [RoomMessagingResult] {
        try await dispatcher.execute(prepared)
    }

    public func sendOperationOwnerMetricsSnapshot() async -> SendOperationOwnerMetricsSnapshot {
        dispatcher.metrics()
    }

    package func pressureSnapshot() -> (retainedItems: Int, retainedBytes: Int, queuedTurns: Int,
        inFlightBatches: Int, occupiedRooms: Int, closed: Bool, drainingWaiters: Int) {
        dispatcher.pressureSnapshot()
    }

    public func shutdown() async { await dispatcher.shutdown() }
}
