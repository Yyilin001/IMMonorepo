import IMV2ServerApplication
import IMV2ServerContracts
import FluentKit
import Foundation
import IMV2Core
import IMV2ActorContracts
import SQLKit

/// Reads room ownership from the room itself.
public struct V2PostgresRoomShardRouter: V2DirectRoomShardRouting {
    private let database: any Database
    public init(database: any Database) { self.database = database }

    public func route(for roomID: RoomID) async throws -> V2RoomShardRoute {
        guard let sql = database as? any SQLDatabase,
              let roomUUID = UUID(uuidString: roomID.rawValue)
        else { throw V2RoomShardRouteError.corruptPersistenceState }
        #if VolatileSendBenchmark
        try V2VolatileBenchmarkFixture.requirePreparedRoute()
        #endif
        if let row = try await sql.raw("""
            SELECT room_shard_id, owner_epoch AS route_epoch
            FROM im_v2.rooms
            WHERE room_id = \(bind: roomUUID)
            """).first(decoding: RouteRow.self) {
            return try .init(shardID: row.roomShardID, epoch: row.routeEpoch)
        }
        throw V2RoomShardRouteError.roomNotFound
    }

    /// 通过一次集合查询批量解析显式目录中的路由。
    ///
    /// 两次读取未包裹在本方法创建的统一事务中，不保证跨查询的同一时刻快照。
    ///
    /// - Parameter roomIDs: 可重复的 UUID 房间标识，空输入不访问数据库。
    /// - Returns: 所有不同房间的完整路由映射，分片和代次均来自显式目录。
    /// - Throws: 缺失任一请求房间时抛出 `roomNotFound`；标识、SQL 能力、JSON 编码、
    ///   路由校验及查询错误按实际失败路径传播。
    public func routes(for roomIDs: [RoomID]) async throws -> [RoomID: V2RoomShardRoute] {
        guard !roomIDs.isEmpty else { return [:] }
        #if VolatileSendBenchmark
        try V2VolatileBenchmarkFixture.requirePreparedRoute()
        #endif
        let uniqueRoomIDs = Array(Set(roomIDs))
        let requestedRoomIDs: [(roomID: RoomID, uuid: UUID)] = try uniqueRoomIDs.map { roomID in
            guard let uuid = UUID(uuidString: roomID.rawValue) else {
                throw V2RoomShardRouteError.corruptPersistenceState
            }
            return (roomID, uuid)
        }
        guard let sql = database as? any SQLDatabase else {
            throw V2RoomShardRouteError.corruptPersistenceState
        }
        let requestedJSON = try roomRouteUUIDJSON(requestedRoomIDs.map(\.uuid))
        let explicitRows = try await sql.raw("""
            SELECT route.room_id, route.room_shard_id, route.owner_epoch AS route_epoch
            FROM im_v2.rooms AS route
            INNER JOIN jsonb_array_elements_text(\(bind: requestedJSON)::jsonb) AS requested(room_id)
              ON route.room_id = requested.room_id::uuid
            """).all(decoding: RoutedRoomRow.self)
        var routes: [RoomID: V2RoomShardRoute] = [:]
        routes.reserveCapacity(requestedRoomIDs.count)
        for row in explicitRows {
            routes[try RoomID(row.roomID.uuidString)] = try .init(
                shardID: row.roomShardID, epoch: row.routeEpoch
            )
        }
        guard routes.count == requestedRoomIDs.count else {
            throw V2RoomShardRouteError.roomNotFound
        }
        return routes
    }

    /// Serializes direct-room creation and reuses the route from the existing pair.
    public func withDirectPairRoute<Result: Sendable>(
        actorUserID: UserID,
        targetUserID: UserID,
        proposedShardID: String,
        deadline: ContinuousClock.Instant? = nil,
        _ operation: @escaping @Sendable (V2RoomShardRoute) async throws -> (result: Result, roomID: RoomID?)
    ) async throws -> Result {
        guard let actor = UUID(uuidString: actorUserID.rawValue),
              let target = UUID(uuidString: targetUserID.rawValue)
        else { throw V2RoomShardRouteError.corruptPersistenceState }
        let pair = canonicalPair(actor, target)
        let lockKey = roomOwnerDirectRouteLockKey(pair)
        // 此控制侧围栏有意只短暂覆盖私聊房间创建。
        // 既有房间的发送使用 `route(for:)`，所有者事务运行时
        // 不会同时持有控制侧事务。
        let stop = deadline ?? ContinuousClock.now.advanced(by: .seconds(10))
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < stop else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
            let completion: DirectPairTurn<Result>? = try await database.transaction { transaction in
                guard let sql = transaction as? any SQLDatabase else {
                    throw V2RoomShardRouteError.corruptPersistenceState
                }
                let acquired = try await sql.raw("SELECT pg_try_advisory_xact_lock(hashtextextended(\(bind: lockKey), 0)) AS acquired").first(decoding: DirectPairLockRow.self)
                guard acquired?.acquired == true else { return nil }
                try Task.checkCancellation()
                guard ContinuousClock.now < stop else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
                let route: V2RoomShardRoute
                if let existing = try await sql.raw("""
                    SELECT room.room_shard_id, room.owner_epoch AS route_epoch
                    FROM im_v2.direct_room_pairs AS pair
                    JOIN im_v2.rooms AS room USING (room_id)
                    WHERE pair.lower_user_id = \(bind: pair.lower)
                      AND pair.higher_user_id = \(bind: pair.higher)
                    """).first(decoding: RouteRow.self) {
                    route = try .init(shardID: existing.roomShardID, epoch: existing.routeEpoch)
                } else {
                    route = try .init(shardID: proposedShardID, epoch: 0)
                }
                return .init(value: try await operation(route).result)
            }
            if let completion { return completion.value }
            // Contended turns return their connection before sleeping; a
            // winner can acquire the control connection needed by its owner.
            try await Task.sleep(until: min(stop, ContinuousClock.now.advanced(by: .milliseconds(10))), clock: .continuous)
        }
    }

}

/// 房间的分片和代次行。
private struct RouteRow: Decodable {
    let roomShardID: String
    let routeEpoch: Int64
    enum CodingKeys: String, CodingKey {
        case roomShardID = "room_shard_id"
        case routeEpoch = "route_epoch"
    }
}

/// 集合查询得到的带房间标识的显式路由行。
private struct RoutedRoomRow: Decodable {
    let roomID: UUID
    let roomShardID: String
    let routeEpoch: Int64
    enum CodingKeys: String, CodingKey {
        case roomID = "room_id"
        case roomShardID = "room_shard_id"
        case routeEpoch = "route_epoch"
    }
}

/// 按小写 UUID 文本升序排列的用户对，用于对称目录键与锁键。
struct CanonicalDirectPair: Sendable {
    let lower: UUID
    let higher: UUID
    // 这是控制目录围栏。咨询锁命名空间须与
    // PostgresV2DirectMessagingStore 的所有者存储关系锁区分开；
    // 否则同址部署会等待自身尚未结束的事务。
}

/// 以规范 UUID 文本顺序排列用户对，不在此处检查两个用户是否相同。
private func canonicalPair(_ first: UUID, _ second: UUID) -> CanonicalDirectPair {
    first.uuidString.lowercased() < second.uuidString.lowercased()
        ? .init(lower: first, higher: second)
        : .init(lower: second, higher: first)
}

/// 将 UUID 数组编码为供 SQL 集合查询展开的 JSON 文本，编码错误向上传播。
private func roomRouteUUIDJSON(_ values: [UUID]) throws -> String {
    String(decoding: try JSONEncoder().encode(values.map(\.uuidString)), as: UTF8.self)
}

/// 生成用户对的稳定控制面建议锁键，与归属存储的用户对锁命名空间分离。
///
/// - Parameter pair: 已按规范顺序排列的用户对。
/// - Returns: 以 `room-route:` 开头、使用冒号分隔的小写 UUID 文本，不含 PostgreSQL 不接受的空字节。
func roomOwnerDirectRouteLockKey(_ pair: CanonicalDirectPair) -> String {
    // PostgreSQL 文本参数不能包含 NUL 字节。UUID 的文本形式固定，
    // 因此冒号分隔符在此不会歧义，也能让此命名空间
    // 与所有者存储的私聊关系锁区分开。
    "room-route:" + pair.lower.uuidString.lowercased() + ":" + pair.higher.uuidString.lowercased()
}

private struct DirectPairLockRow: Decodable { let acquired: Bool }
private struct DirectPairTurn<Value: Sendable>: Sendable { let value: Value }
