import IMServerApplication
import IMServerContracts
import Foundation
import IMServer
import IMServerInfrastructure

/// 房间目录复用主库的同步或初始化读取连接池。
/// 目录按房间归属读取，客户端仍按有效活动事实自行排序。
enum GatewayRoomRecoveryDirectory {
    static func build(
        configuration: GatewayRuntimeConfiguration,
        topology: GatewayDatabaseTopology,
        initialization: Bool = false
    ) throws -> UserRoomDirectoryService {
        let room = configuration.fixedStorage.room
        let database = initialization ? topology.initializationControlDatabase : topology.syncControlDatabase
        let identity = try JSONEncoder().encode([room.databaseURL + "\u{0}" + room.schema, room.shardID]).base64EncodedString()
        let recoveryTopology = try PostgresRoomRecoveryTopology(database: database, schema: room.schema,
            shardID: room.shardID, storeIdentity: identity)
        return UserRoomDirectoryService(
            snapshotSource: recoveryTopology,
            cursorCodec: try .init(key: Data(configuration.accessTokenKey
                .digest("im-room-recovery-cursor-root-v1").utf8))
        )
    }
}
