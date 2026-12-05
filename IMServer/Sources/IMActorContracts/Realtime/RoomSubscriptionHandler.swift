/// Reports the actual room-local room subscription authority commit.
public enum RoomSubscriptionDeliveryResult: Equatable, Codable, Sendable {
    case appliedThrough(UInt64)
    case snapshotRequired
    case stale
}

/// Installed by trusted gateway composition. RPC publishers cannot install
/// session authority, room ownership, subscription generations or member grants.
public protocol RoomSubscriptionHandler: Sendable {
    func applyDeliverySession(_ pulse: RoomDeliverySessionPulse,
                              authenticatedServiceID: String) async -> RoomDeliverySessionResult
    func applyRoomSubscription(_ delivery: RoomSubscriptionDelivery,
                               authenticatedServiceID: String,
                               sourceShardID: String) async -> RoomSubscriptionDeliveryResult
    func applyRoomSubscriptionBatch(_ batch: RoomSubscriptionDeliveryBatch,
                                    authenticatedServiceID: String,
                                    sourceShardID: String) async -> RoomSubscriptionBatchResult
    func applyRoomSubscriptionBatch(_ batch: ValidatedRoomSubscriptionBatch,
                                    authenticatedServiceID: String,
                                    sourceShardID: String) async -> RoomSubscriptionBatchResult
}

extension RoomSubscriptionHandler {
    public func applyDeliverySession(_ pulse: RoomDeliverySessionPulse,
        authenticatedServiceID: String) async -> RoomDeliverySessionResult { .stale }
    public func applyRoomSubscriptionBatch(_ batch: ValidatedRoomSubscriptionBatch,
        authenticatedServiceID: String, sourceShardID: String) async -> RoomSubscriptionBatchResult {
        await applyRoomSubscriptionBatch(batch.batch, authenticatedServiceID: authenticatedServiceID, sourceShardID: sourceShardID)
    }
}
