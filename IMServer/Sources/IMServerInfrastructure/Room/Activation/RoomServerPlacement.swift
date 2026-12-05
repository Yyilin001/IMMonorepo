import IMServerContracts
import FluentKit
import IMActorContracts
import IMCore

/// 控制目录只解析已有身份。未知房间不会落入创建路径，
/// 也不会被分配给重新计算哈希所得的所有者。
public struct RoomServerOwnerResolver: RoomDataOwnerResolving {
    private let router: any RoomShardRouting

    public init(router: any RoomShardRouting) { self.router = router }

    public func owner(for roomID: RoomID) async throws -> RoomDataOwner {
        do {
            let route = try await router.route(for: roomID)
            return try .init(shardID: route.shardID, epoch: route.epoch)
        } catch RoomShardRouteError.roomNotFound {
            throw RoomActorStateError.roomNotFound
        }
    }
}
