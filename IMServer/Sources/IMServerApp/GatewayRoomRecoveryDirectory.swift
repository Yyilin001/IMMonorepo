import IMServerApplication
import IMServerContracts
import Foundation
import IMServer
import IMServerInfrastructure

/// 房间目录按物理房间库分组并行扫描并归并分页，客户端仍按有效活动事实自行排序。
enum GatewayRoomRecoveryDirectory {
    static func build(
        configuration: GatewayRuntimeConfiguration,
        topology: GatewayDatabaseTopology,
        initialization: Bool = false
    ) throws -> UserRoomDirectoryService {
        struct GroupKey: Hashable {
            let databaseURL: String
            let schema: String
        }
        var grouped: [GroupKey: (shards: [String], sample: RoomShardStorageConfiguration)] = [:]
        for room in configuration.fixedStorage.rooms {
            let key = GroupKey(databaseURL: room.databaseURL, schema: room.schema)
            if var existing = grouped[key] {
                existing.shards.append(room.shardID)
                grouped[key] = existing
            } else {
                grouped[key] = ([room.shardID], room)
            }
        }
        let sources: [PostgresRoomRecoveryTopology.PhysicalSource] = try grouped.keys
            .sorted { ($0.databaseURL, $0.schema) < ($1.databaseURL, $1.schema) }
            .compactMap { key in
                guard let entry = grouped[key] else { return nil }
                let sortedShards = entry.shards.sorted()
                let database = initialization
                    ? topology.roomInitializationDatabase(for: entry.sample)
                    : topology.roomDatabase(for: entry.sample, preferredRole: .sync)
                let identity = try ServerJSON.encode([key.databaseURL + "\u{0}" + key.schema] + sortedShards).base64EncodedString()
                return try .init(database: database, schema: key.schema, shardIDs: Set(sortedShards), storeIdentity: identity)
            }
        let recoveryTopology = try PostgresRoomRecoveryTopology(sources: sources)
        return UserRoomDirectoryService(
            snapshotSource: recoveryTopology,
            cursorCodec: try .init(key: Data(configuration.accessTokenKey
                .digest("im-room-recovery-cursor-root-v1").utf8))
        )
    }
}
