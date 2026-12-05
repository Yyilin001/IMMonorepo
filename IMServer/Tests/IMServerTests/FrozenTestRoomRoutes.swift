import IMCore
import IMServerContracts

/// Immutable test input lets a storage transaction observe a stale owner epoch without
/// reintroducing an executable room-routing cache into the Gateway.
struct FrozenTestRoomRoutes: RoomShardRouting, ForwardRoomDirectory {
    let values: [RoomID: RoomShardRoute]
    func route(for roomID: RoomID) async throws -> RoomShardRoute {
        guard let value = values[roomID] else { throw RoomShardRouteError.roomNotFound }
        return value
    }
    func existingRoutes(for rooms: Set<RoomID>) -> [RoomID: RoomShardRoute] {
        values.filter { rooms.contains($0.key) }
    }
}
