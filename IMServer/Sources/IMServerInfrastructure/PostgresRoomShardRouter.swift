import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMActorContracts
import SQLKit
import Synchronization

/// Reads room ownership across one or more physical shard databases, deduplicating
/// queries by physical `databaseKey` and caching immutable `roomID -> shardID` mappings.
public struct PostgresRoomShardRouter: DirectRoomShardRouting, ForwardRoomDirectory {
    private struct PhysicalShardDatabase: Sendable {
        let databaseKey: String
        let database: any Database
    }

    private let controlDatabase: any Database
    private let shardDatabaseByID: [String: PhysicalShardDatabase]
    private let physicalDatabases: [PhysicalShardDatabase]
    private let cache: RoomShardCache
    private let routeCacheTTL: Duration?

    public init(database: any Database, routeCacheTTL: Duration? = nil) {
        self.init(controlDatabase: database, shardDatabases: [], routeCacheTTL: routeCacheTTL)
    }

    public init(
        controlDatabase: any Database,
        shardDatabases: [(shardID: String, databaseKey: String, database: any Database)],
        routeCacheTTL: Duration? = nil
    ) {
        self.controlDatabase = controlDatabase
        self.cache = RoomShardCache()
        self.routeCacheTTL = routeCacheTTL
        if shardDatabases.isEmpty {
            self.shardDatabaseByID = [:]
            self.physicalDatabases = [PhysicalShardDatabase(databaseKey: "primary", database: controlDatabase)]
        } else {
            var byShard: [String: PhysicalShardDatabase] = [:]
            var orderedPhysical: [PhysicalShardDatabase] = []
            var physicalByKey: [String: PhysicalShardDatabase] = [:]
            for entry in shardDatabases {
                let normalizedShard = entry.shardID.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = entry.databaseKey.isEmpty ? normalizedShard : entry.databaseKey
                let physical: PhysicalShardDatabase
                if let existing = physicalByKey[key] {
                    physical = existing
                } else {
                    physical = PhysicalShardDatabase(databaseKey: key, database: entry.database)
                    physicalByKey[key] = physical
                    orderedPhysical.append(physical)
                }
                byShard[normalizedShard] = physical
            }
            self.shardDatabaseByID = byShard
            self.physicalDatabases = orderedPhysical
        }
    }

    public func invalidateCachedShard(for roomID: RoomID) {
        cache.remove(roomID)
    }

    public func invalidateAllCachedShards() {
        cache.removeAll()
    }

    public func shardID(for roomID: RoomID) async throws -> String {
        if let cached = cache.entry(for: roomID) {
            return cached.shardID
        }
        return try await route(for: roomID).shardID
    }

    public func route(for roomID: RoomID) async throws -> RoomShardRoute {
        guard let roomUUID = UUID(uuidString: roomID.rawValue) else {
            throw RoomShardRouteError.corruptPersistenceState
        }
        #if VolatileSendBenchmark
        try VolatileBenchmarkFixture.requirePreparedRoute()
        #endif

        if let cached = cache.entry(for: roomID) {
            if let ttl = routeCacheTTL, ContinuousClock.now - cached.cachedAt < ttl {
                return try .init(shardID: cached.shardID, epoch: cached.epoch)
            }
            if let targetDB = databaseForCachedShard(cached.shardID) {
                guard let sql = targetDB as? any SQLDatabase else {
                    throw RoomShardRouteError.corruptPersistenceState
                }
                if let row = try await sql.raw("""
                    SELECT room_shard_id, owner_epoch AS route_epoch
                    FROM im.rooms
                    WHERE room_id = \(bind: roomUUID)
                    """).first(decoding: RouteRow.self) {
                    guard row.roomShardID == cached.shardID else {
                        cache.remove(roomID)
                        throw RoomShardRouteError.routeConflict
                    }
                    cache.record(roomID: roomID, shardID: row.roomShardID, epoch: row.routeEpoch)
                    return try .init(shardID: row.roomShardID, epoch: row.routeEpoch)
                }
                cache.remove(roomID)
            }
        }

        if physicalDatabases.count == 1 {
            guard let sql = physicalDatabases[0].database as? any SQLDatabase else {
                throw RoomShardRouteError.corruptPersistenceState
            }
            if let row = try await sql.raw("""
                SELECT room_shard_id, owner_epoch AS route_epoch
                FROM im.rooms
                WHERE room_id = \(bind: roomUUID)
                """).first(decoding: RouteRow.self) {
                guard shardDatabaseByID.isEmpty || shardDatabaseByID[row.roomShardID] != nil else {
                    throw RoomShardRouteError.routeConflict
                }
                cache.record(roomID: roomID, shardID: row.roomShardID, epoch: row.routeEpoch)
                return try .init(shardID: row.roomShardID, epoch: row.routeEpoch)
            }
            throw RoomShardRouteError.roomNotFound
        }

        let matches = try await withThrowingTaskGroup(of: RouteRow?.self) { group in
            for physical in physicalDatabases {
                group.addTask {
                    guard let sql = physical.database as? any SQLDatabase else {
                        throw RoomShardRouteError.corruptPersistenceState
                    }
                    return try await sql.raw("""
                        SELECT room_shard_id, owner_epoch AS route_epoch
                        FROM im.rooms
                        WHERE room_id = \(bind: roomUUID)
                        """).first(decoding: RouteRow.self)
                }
            }
            var found: [RouteRow] = []
            for try await row in group {
                if let row { found.append(row) }
            }
            return found
        }
        guard let row = matches.first else {
            throw RoomShardRouteError.roomNotFound
        }
        guard matches.count == 1,
              shardDatabaseByID.isEmpty || shardDatabaseByID[row.roomShardID] != nil
        else {
            throw RoomShardRouteError.routeConflict
        }
        cache.record(roomID: roomID, shardID: row.roomShardID, epoch: row.routeEpoch)
        return try .init(shardID: row.roomShardID, epoch: row.routeEpoch)
    }

    /// 一次读取所有存在的房间，按物理 `databaseKey` 去重查询。
    public func existingRoutes(for roomIDs: Set<RoomID>) async throws -> [RoomID: RoomShardRoute] {
        guard !roomIDs.isEmpty else { return [:] }
        #if VolatileSendBenchmark
        try VolatileBenchmarkFixture.requirePreparedRoute()
        #endif
        var uuidByRoom: [RoomID: UUID] = [:]
        uuidByRoom.reserveCapacity(roomIDs.count)
        for roomID in roomIDs {
            guard let uuid = roomID.uuidValue else {
                throw RoomShardRouteError.corruptPersistenceState
            }
            uuidByRoom[roomID] = uuid
        }

        if physicalDatabases.count == 1 {
            guard let sql = physicalDatabases[0].database as? any SQLDatabase else {
                throw RoomShardRouteError.corruptPersistenceState
            }
            let ids = Array(uuidByRoom.values)
            let rows = try await sql.raw("""
                SELECT room_id, room_shard_id, owner_epoch AS route_epoch
                FROM im.rooms WHERE room_id = ANY(\(bind: ids)::uuid[])
                """).all(decoding: RoutedRoomRow.self)
            var results: [RoomID: RoomShardRoute] = [:]
            results.reserveCapacity(rows.count)
            for row in rows {
                guard shardDatabaseByID.isEmpty || shardDatabaseByID[row.roomShardID] != nil else {
                    throw RoomShardRouteError.routeConflict
                }
                let roomID = RoomID(uuid: row.roomID)
                cache.record(roomID: roomID, shardID: row.roomShardID, epoch: row.routeEpoch)
                results[roomID] = try RoomShardRoute(shardID: row.roomShardID, epoch: row.routeEpoch)
            }
            return results
        }

        // Group cached rooms by physical databaseKey and broadcast uncached rooms across physical DBs.
        var cachedIDsByKey: [String: [UUID]] = [:]
        var uncachedIDs: [UUID] = []
        for (roomID, uuid) in uuidByRoom {
            if let cachedShard = cache.entry(for: roomID)?.shardID,
               let physical = shardDatabaseByID[cachedShard] {
                cachedIDsByKey[physical.databaseKey, default: []].append(uuid)
            } else {
                uncachedIDs.append(uuid)
            }
        }

        let perDatabaseRows = try await withThrowingTaskGroup(of: [RoutedRoomRow].self) { group in
            for physical in physicalDatabases {
                let idsForDB = (cachedIDsByKey[physical.databaseKey] ?? []) + uncachedIDs
                guard !idsForDB.isEmpty else { continue }
                group.addTask {
                    guard let sql = physical.database as? any SQLDatabase else {
                        throw RoomShardRouteError.corruptPersistenceState
                    }
                    return try await sql.raw("""
                        SELECT room_id, room_shard_id, owner_epoch AS route_epoch
                        FROM im.rooms WHERE room_id = ANY(\(bind: idsForDB)::uuid[])
                        """).all(decoding: RoutedRoomRow.self)
                }
            }
            var collected: [[RoutedRoomRow]] = []
            for try await rows in group {
                collected.append(rows)
            }
            return collected
        }

        var results: [RoomID: RoomShardRoute] = [:]
        for rows in perDatabaseRows {
            for row in rows {
                guard shardDatabaseByID.isEmpty || shardDatabaseByID[row.roomShardID] != nil else {
                    throw RoomShardRouteError.routeConflict
                }
                let roomID = RoomID(uuid: row.roomID)
                let route = try RoomShardRoute(shardID: row.roomShardID, epoch: row.routeEpoch)
                guard results.updateValue(route, forKey: roomID) == nil else {
                    throw RoomShardRouteError.routeConflict
                }
                cache.record(roomID: roomID, shardID: row.roomShardID, epoch: row.routeEpoch)
            }
        }
        return results
    }

    /// Serializes direct-room creation on `controlDatabase` and checks `proposedShardID`'s
    /// database first (then any remaining distinct physical shard databases) without
    /// holding open shard transactions across `operation(route)`.
    public func withDirectPairRoute<Result: Sendable>(
        actorUserID: UserID,
        targetUserID: UserID,
        proposedShardID: String,
        deadline: ContinuousClock.Instant? = nil,
        _ operation: @escaping @Sendable (RoomShardRoute) async throws -> (result: Result, roomID: RoomID?)
    ) async throws -> Result {
        guard let actor = UUID(uuidString: actorUserID.rawValue),
              let target = UUID(uuidString: targetUserID.rawValue)
        else { throw RoomShardRouteError.corruptPersistenceState }
        let normalizedProposedShard = try RoomShardRoute(shardID: proposedShardID, epoch: 0).shardID
        if !shardDatabaseByID.isEmpty, shardDatabaseByID[normalizedProposedShard] == nil {
            throw RoomShardRouteError.invalidRoute
        }
        let pair = canonicalPair(actor, target)
        let lockKey = roomOwnerDirectRouteLockKey(pair)
        // 此控制侧围栏有意只短暂覆盖私聊房间创建。
        // 既有房间的发送使用 `route(for:)`，所有者事务运行时
        // 不会同时持有跨分片数据库事务。
        let stop = deadline ?? ContinuousClock.now.advanced(by: .seconds(10))
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < stop else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            let completion: DirectPairTurn<Result>? = try await controlDatabase.transaction { transaction in
                guard let sql = transaction as? any SQLDatabase else {
                    throw RoomShardRouteError.corruptPersistenceState
                }
                let acquired = try await sql.raw("SELECT pg_try_advisory_xact_lock(hashtextextended(\(bind: lockKey), 0)) AS acquired").first(decoding: DirectPairLockRow.self)
                guard acquired?.acquired == true else { return nil }
                try Task.checkCancellation()
                guard ContinuousClock.now < stop else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }

                let existing = try await findExistingDirectPair(
                    pair: pair,
                    proposedShardID: normalizedProposedShard,
                    controlTransactionSQL: sql
                )
                let route: RoomShardRoute
                if let existing {
                    cache.record(roomID: RoomID(uuid: existing.roomID), shardID: existing.roomShardID, epoch: existing.routeEpoch)
                    route = try .init(shardID: existing.roomShardID, epoch: existing.routeEpoch)
                } else {
                    route = try .init(shardID: normalizedProposedShard, epoch: 0)
                }
                let outcome = try await operation(route)
                if let roomID = outcome.roomID {
                    cache.record(roomID: roomID, shardID: route.shardID, epoch: route.epoch)
                }
                return .init(value: outcome.result)
            }
            if let completion { return completion.value }
            // Contended turns return their connection before sleeping; a
            // winner can acquire the control connection needed by its owner.
            try await Task.sleep(until: min(stop, ContinuousClock.now.advanced(by: .milliseconds(10))), clock: .continuous)
        }
    }

    private func databaseForCachedShard(_ shardID: String) -> (any Database)? {
        if shardDatabaseByID.isEmpty {
            return controlDatabase
        }
        return shardDatabaseByID[shardID]?.database
    }

    private func findExistingDirectPair(
        pair: CanonicalDirectPair,
        proposedShardID: String,
        controlTransactionSQL: any SQLDatabase
    ) async throws -> RoutedRoomRow? {
        if shardDatabaseByID.isEmpty {
            return try await queryDirectPair(pair: pair, on: controlTransactionSQL)
        }
        var checkedKeys = Set<String>()
        if let proposedPhysical = shardDatabaseByID[proposedShardID] {
            checkedKeys.insert(proposedPhysical.databaseKey)
            guard let proposedSQL = proposedPhysical.database as? any SQLDatabase else {
                throw RoomShardRouteError.corruptPersistenceState
            }
            if let found = try await queryDirectPair(pair: pair, on: proposedSQL) {
                return found
            }
        }
        for physical in physicalDatabases where checkedKeys.insert(physical.databaseKey).inserted {
            guard let shardSQL = physical.database as? any SQLDatabase else {
                throw RoomShardRouteError.corruptPersistenceState
            }
            if let found = try await queryDirectPair(pair: pair, on: shardSQL) {
                return found
            }
        }
        return nil
    }

    private func queryDirectPair(
        pair: CanonicalDirectPair,
        on sql: any SQLDatabase
    ) async throws -> RoutedRoomRow? {
        try await sql.raw("""
            SELECT room.room_id, room.room_shard_id, room.owner_epoch AS route_epoch
            FROM im.direct_room_pairs AS pair
            JOIN im.rooms AS room USING (room_id)
            WHERE pair.lower_user_id = \(bind: pair.lower)
              AND pair.higher_user_id = \(bind: pair.higher)
            """).first(decoding: RoutedRoomRow.self)
    }
}

private final class RoomShardCache: Sendable {
    struct Entry: Sendable {
        let shardID: String
        let epoch: Int64
        let cachedAt: ContinuousClock.Instant
    }

    private static let maximumEntries = 262_144
    private let storage = Mutex<[RoomID: Entry]>([:])

    func entry(for roomID: RoomID) -> Entry? {
        storage.withLock { $0[roomID] }
    }

    func record(roomID: RoomID, shardID: String, epoch: Int64) {
        let now = ContinuousClock.now
        storage.withLock { entries in
            if entries[roomID] == nil && entries.count >= Self.maximumEntries {
                entries.removeAll(keepingCapacity: true)
            }
            entries[roomID] = Entry(shardID: shardID, epoch: epoch, cachedAt: now)
        }
    }

    func remove(_ roomID: RoomID) {
        _ = storage.withLock { $0.removeValue(forKey: roomID) }
    }

    func removeAll() {
        storage.withLock { $0.removeAll() }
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
    // PostgresDirectMessagingStore 的所有者存储关系锁区分开；
    // 否则同址部署会等待自身尚未结束的事务。
}

/// 以规范 UUID 文本顺序排列用户对，不在此处检查两个用户是否相同。
private func canonicalPair(_ first: UUID, _ second: UUID) -> CanonicalDirectPair {
    first.uuidString.lowercased() < second.uuidString.lowercased()
        ? .init(lower: first, higher: second)
        : .init(lower: second, higher: first)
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
