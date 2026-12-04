import Foundation
import IMV2Core
import NIOCore
import Synchronization
import IMV2ActorContracts
import IMV2ServerApplication
import IMV2ServerContracts

/// Partition only within this physical pool. The same room always reaches the
/// same dispatcher and stays occupied through its own commit finalization.
public final class V2DurableSendOperationOwnerBatcher: V2SendOperationOwnerMetricsReading, Sendable {
    private let accepting = Atomic(true)
    private let dispatchers: [V2PhysicalSendDispatcher]

    // Fixed roots may retain the dispatcher while parked, but must not retain
    // its owner forever. Explicit shutdown remains the awaited drain boundary.
    deinit { for dispatcher in dispatchers { dispatcher.requestShutdown() } }

    public convenience init(store: PostgresV2MessageSendOperationStore, capacityProfile: V2CapacityProfile,
                identifiers: V2AcceptanceIDFactory = .init(), now: @escaping @Sendable () -> Date,
                configuration: V2SendOperationSchedulingConfiguration,
                maximumRetainedBytes: Int) throws {
        guard let capacity = store.scheduledSendConnectionCapacity, capacity > 0 else {
            throw V2ActorContractError.invalidConfiguration("message send requires physical connection capacity")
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
    package init(store: PostgresV2MessageSendOperationStore,
        configuration: V2SendOperationSchedulingConfiguration,
        maximumRetainedBytes: Int, resourceDemandLimit: Int,
        scheduledConnection: @escaping V2ScheduledSendConnection,
        scheduledGroup: V2ScheduledGroupExecution? = nil,
        scheduledExecute: @escaping V2ScheduledSendExecution) {
        let layout = Self.partitions(pending: configuration.maximumPendingRequests, bytes: maximumRetainedBytes,
                                     connections: resourceDemandLimit, cores: System.coreCount)
        dispatchers = layout.map { part in
            V2PhysicalSendDispatcher(store: store, configuration: .init(maximumPendingRequests: part.items,
                pipelineDepth: configuration.pipelineDepth, maximumCrossRoomMessages: configuration.maximumCrossRoomMessages),
                maximumRetainedBytes: part.bytes, capacity: part.connections,
                maximumRoomItems: part.roomItems, maximumRoomBytes: part.roomBytes,
                borrow: scheduledConnection, executeGroup: scheduledGroup, execute: scheduledExecute)
        }
    }

    struct Partition: Equatable {
        let items, bytes, connections, roomItems, roomBytes: Int
    }

    static func partitions(pending: Int, bytes: Int, connections: Int, cores: Int) -> [Partition] {
        let workers = max(1, min(pending, connections))
        // Keep each formerly admissible room turn admissible on an empty partition.
        let roomItems = max(256, pending / 4)
        let roomBytes = max(1, max(bytes / 4, bytes / pending))
        let count = max(1, min(4, cores, workers / 2, pending / roomItems, bytes / roomBytes))
        func share(_ total: Int, _ index: Int) -> Int { total / count + (index < total % count ? 1 : 0) }
        return (0..<count).map { i in
            .init(items: share(pending, i), bytes: share(bytes, i), connections: share(workers, i),
                  roomItems: roomItems, roomBytes: roomBytes)
        }
    }

    /// The partition is process-local, so no persistent routing state or cache is needed.
    private func dispatcher(for room: RoomID) -> V2PhysicalSendDispatcher {
        if dispatchers.count == 1 { return dispatchers[0] }
        return dispatchers[Int(UInt(bitPattern: room.hashValue) % UInt(dispatchers.count))]
    }

    public func execute(_ prepared: V2PreparedMessageSendBatch) async throws -> [V2RoomMessagingResult] {
        guard accepting.load(ordering: .acquiring) else { throw V2RoomCallFailure.notAccepted(.retired) }
        return try await dispatcher(for: prepared.activationToken.roomID).execute(prepared)
    }

    public func sendOperationOwnerMetricsSnapshot() async -> V2SendOperationOwnerMetricsSnapshot {
        await V2AggregatedSendOperationOwnerMetrics(owners: dispatchers).sendOperationOwnerMetricsSnapshot()
    }

    package func pressureSnapshot() -> (retainedItems: Int, retainedBytes: Int, queuedTurns: Int,
        inFlightBatches: Int, occupiedRooms: Int, closed: Bool, drainingWaiters: Int) {
        var total = (retainedItems: 0, retainedBytes: 0, queuedTurns: 0, inFlightBatches: 0,
                     occupiedRooms: 0, closed: true, drainingWaiters: 0)
        for dispatcher in dispatchers {
            let p = dispatcher.pressureSnapshot()
            total.retainedItems += p.retainedItems; total.retainedBytes += p.retainedBytes; total.queuedTurns += p.queuedTurns
            total.inFlightBatches += p.inFlightBatches; total.occupiedRooms += p.occupiedRooms
            total.closed = total.closed && p.closed; total.drainingWaiters += p.drainingWaiters
        }
        return total
    }

    public func shutdown() async {
        accepting.store(false, ordering: .releasing)
        for dispatcher in dispatchers { dispatcher.requestShutdown() }
        for dispatcher in dispatchers { await dispatcher.shutdown() }
    }
}
