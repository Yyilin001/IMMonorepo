import IMV2Core
import IMV2ServerContracts

/// Immutable test input lets a storage transaction observe a stale owner epoch without
/// reintroducing an executable room-routing cache into the Gateway.
struct V2FrozenTestRoomRoutes: V2RoomShardRouting, V2ForwardRoomDirectory {
    let values: [RoomID: V2RoomShardRoute]
    func route(for roomID: RoomID) async throws -> V2RoomShardRoute {
        guard let value = values[roomID] else { throw V2RoomShardRouteError.roomNotFound }
        return value
    }
    func existingRoutes(for rooms: Set<RoomID>) -> [RoomID: V2RoomShardRoute] {
        values.filter { rooms.contains($0.key) }
    }
}
