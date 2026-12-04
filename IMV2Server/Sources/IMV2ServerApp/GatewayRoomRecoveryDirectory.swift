import IMV2ServerApplication
import IMV2ServerContracts
import Foundation
import IMV2Server
import IMV2ServerInfrastructure

/// 房间目录复用主库的同步或初始化读取连接池。
/// 目录按房间归属读取，客户端仍按有效活动事实自行排序。
enum GatewayRoomRecoveryDirectory {
    static func build(
        configuration: V2GatewayRuntimeConfiguration,
        topology: GatewayDatabaseTopology,
        initialization: Bool = false
    ) throws -> V2UserRoomDirectoryService {
        guard let room = configuration.roomShardStorage.first,
              configuration.roomShardStorage.count == 1, room.databaseURL == configuration.databaseURL,
              room.schema == "im_v2" else { throw V2RoomRecoveryReadError.invalidRequest }
        let database = initialization ? topology.initializationControlDatabase : topology.syncControlDatabase
        let identity = try JSONEncoder().encode([room.databaseURL + "\u{0}" + room.schema, room.shardID]).base64EncodedString()
        let recoveryTopology = try PostgresV2RoomRecoveryTopology(database: database, schema: room.schema,
            shardID: room.shardID, storeIdentity: identity)
        return V2UserRoomDirectoryService(
            snapshotSource: recoveryTopology,
            cursorCodec: try .init(key: Data(configuration.accessTokenKey
                .digest("im-v2-room-recovery-cursor-root-v1").utf8))
        )
    }
}
