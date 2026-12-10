import IMServerApplication
import IMServerContracts
import Foundation
import IMActorApplication
import IMActorContracts
import IMServer
import IMServerInfrastructure

/// Actor 已启动后，为房间创建、查询、事件读取和消息转发构造调用入口。
/// 所有房间调用使用同一 Actor 目录和配置的调用期限。
struct GatewayRoomServicesAssembly {
    let callTimeout: ActorMilliseconds
    let roomQueries: RoomRefQueryClient
    let roomActorServices: GatewayRoomActorServices
    let groupEventLog: RoomRefGroupEventLogClient
    let forwardPort: RoomRefForwardPort
    let forwardMessages: ActorForwardingCoordinator

    /// 连接控制库中的房间路由与各物理归属方的执行器，不启动新任务。
    /// 若创建协调器或转发协调器配置无效，错误交由组合根排空已启动的 Actor。
    static func build(
        configuration: GatewayRuntimeConfiguration,
        prepared: GatewayPreparedAssembly,
        actors: RoomActorApplication
    ) throws -> Self {
        let topology = prepared.topology
        let frontdoor = prepared.frontdoor
        let projection = prepared.projection
        let roomOwners = prepared.roomOwners
        let actorDirectory = actors.commands
        let callTimeout = roomOwners.actorConfiguration.runtime.callTimeout
        let roomQueries = RoomRefQueryClient(directory: actorDirectory, callTimeout: callTimeout.duration)
        let roomActorServices = GatewayRoomActorServices(directory: actorDirectory, callTimeout: callTimeout,
            readReceiptControlStore: PostgresReadReceiptStore(database: topology.database,
                projectionDelivery: projection.userShardProjectionDelivery), databaseWorkAdmission: frontdoor.databaseWorkAdmission)
        let groupEventLog = RoomRefGroupEventLogClient(rooms: roomQueries)
        let forwardPort = RoomRefForwardPort(directory: actorDirectory)
        let pair = ActorForwardPairPort { try await actors.forwardPair($0, deadline: $1) }
        var importRoutingByShard: [String: ResourceForwardImportRouting] = [:]
        var pairsByShard: [String: ActorForwardPairPort] = [:]
        var crossOwnersByShard: [String: any CrossOwnerForwarding] = [:]
        for roomShard in configuration.fixedStorage.rooms {
            let shardDatabase = topology.roomDatabase(for: roomShard, preferredRole: .foreground)
            importRoutingByShard[roomShard.shardID] = ResourceForwardImportRouting(
                shardID: roomShard.shardID,
                database: shardDatabase
            )
            pairsByShard[roomShard.shardID] = pair
            crossOwnersByShard[roomShard.shardID] = try ActorCrossOwnerForwardService(
                shardID: roomShard.shardID,
                receipts: PostgresForwardReceiptStore(database: shardDatabase),
                jobs: PostgresForwardDeliveryStore(database: shardDatabase),
                sourceCommand: { try await forwardPort.execute($0, deadline: $1) },
                deadline: { .now + callTimeout.duration }
            )
        }
        let configuredShardIDs = Set(configuration.fixedStorage.rooms.map(\.shardID))
        let importRoutingMap = importRoutingByShard
        // 资源跨房间复制与跨归属方转发都通过 Actor 命令和持久作业完成。
        let forwardMessages = try ActorForwardingCoordinator(
            shardIDs: configuredShardIDs,
            directory: projection.roomShardRouter,
            pairs: pairsByShard,
            crossOwners: crossOwnersByShard,
            requiresImport: { actor, operation, source, target, route in
                guard let routing = importRoutingMap[route.shardID] else {
                    throw RoomShardStorageRegistryError.unknownShardID
                }
                return try await routing.requiresImport(actor: actor, operation: operation,
                    source: source, target: target, route: route)
            },
            deadline: { .now + callTimeout.duration }
        )
        return .init(
            callTimeout: callTimeout,
            roomQueries: roomQueries,
            roomActorServices: roomActorServices,
            groupEventLog: groupEventLog,
            forwardPort: forwardPort,
            forwardMessages: forwardMessages
        )
    }
}
