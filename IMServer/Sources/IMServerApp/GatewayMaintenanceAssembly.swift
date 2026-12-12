import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit
import IMActorApplication
import IMActorContracts
import IMActorRuntime
import IMServer
import IMServerInfrastructure

/// 构造定时维护、撤销清理和可选推送处理器，不启动轮询。
/// 全局撤销清理游标由组合根在监听器绑定前初始化。
struct GatewayMaintenanceAssembly {
    let profileSecurityInvalidationWorker: ProfileSecurityInvalidationWorker
    let readReceiptPreferencePropagationWorker: ReadReceiptPreferencePropagationWorker
    let revokedDeviceProjectionCleanupWorker: RevokedDeviceProjectionCleanupWorker
    let moderationAuditRetentionWorker: ModerationAuditRetentionWorker
    let mediaRetentionWorkers: [MediaRetentionWorker]
    let roomMaintenanceWorkers: [RoomActorMaintenanceWorker]
    let controlPlaneHousekeepingWorker: ControlPlaneHousekeepingWorker
    let accountNotificationWorker: AccountNotificationWorker

    /// 将维护库与房间归属库的处理器接到同一组后台依赖中。
    /// 构造 APNS 凭据或媒体保留策略失败时，错误交由组合根回滚。
    static func build(
        configuration: GatewayRuntimeConfiguration,
        prepared: GatewayPreparedAssembly,
        roomServices: GatewayRoomServicesAssembly,
        actors: RoomActorApplication
    ) throws -> Self {
        let topology = prepared.topology
        let maintenanceDatabase = topology.maintenanceDatabase
        let maintenanceUserShardStorage = topology.maintenanceUserShardStorage
        let maintenanceUserShardProjectionDelivery = prepared.projection.maintenanceUserShardProjectionDelivery
        let liveSyncNotifier = prepared.frontdoor.liveSyncNotifier
        let maintenanceUserShardRouter = prepared.projection.maintenanceUserShardRouter
        let coLocatedControlBuckets = prepared.coLocatedControlBuckets
        let actorDirectory = actors.commands
        let callTimeout = roomServices.callTimeout
        let profileSecurityInvalidationWorker = ProfileSecurityInvalidationWorker(
            database: maintenanceDatabase,
            projectionDelivery: maintenanceUserShardProjectionDelivery,
            liveNotifier: liveSyncNotifier
        )
        let readReceiptPreferencePropagationWorker = ReadReceiptPreferencePropagationWorker(
            database: maintenanceDatabase
        )
        let revokedDeviceProjectionCleanupWorker = RevokedDeviceProjectionCleanupWorker(
            store: PostgresDeviceRevocationEventStore.projectionCleanup(
                database: maintenanceDatabase
            ),
            cleaner: RoutedRevokedDeviceProjectionCleaner(
                routeFence: maintenanceUserShardRouter,
                registry: maintenanceUserShardStorage,
                coLocatedControlBuckets: coLocatedControlBuckets
            )
        )
        let moderationAuditRetentionWorker = ModerationAuditRetentionWorker(
            store: PostgresModerationAuditRetentionStore(database: maintenanceDatabase)
        )
        guard let ownerMaintenance = prepared.ownerMaintenance else {
            throw ActorContractError.invalidConfiguration("missing resource owner maintenance")
        }
        let mediaRetentionWorkers = try ownerMaintenance.resourceStores.map { store in
            try MediaRetentionWorker(store: PostgresMediaRetentionStore(database: store.database),
                withdrawnRetention: TimeInterval(configuration.mediaWithdrawnRetentionSeconds))
        }
        // 房间日志保留：permanent 计入全部回执，window 只计入窗口内回执；
        // 缺少回执的当前成员始终保护历史，裁剪下界告知返回客户端历史不完整。
        let hostedShardIDs = prepared.roomOwners.actorConfiguration.allowedShards.isEmpty
            ? Set([configuration.fixedStorage.room.shardID])
            : prepared.roomOwners.actorConfiguration.allowedShards
        var seenRoomDBURLs: Set<String> = []
        var roomMaintenanceWorkers: [RoomActorMaintenanceWorker] = []
        for roomShard in configuration.fixedStorage.rooms where hostedShardIDs.contains(roomShard.shardID) {
            guard seenRoomDBURLs.insert(roomShard.databaseURL).inserted else { continue }
            let roomMaintenanceDB = topology.database(forURL: roomShard.databaseURL, preferredRole: .maintenance)
            roomMaintenanceWorkers.append(RoomActorMaintenanceWorker(
                scanner: PostgresRoomMaintenanceScanner(database: roomMaintenanceDB),
                invoker: RoomRefMaintenanceInvoker(directory: actorDirectory),
                callTimeout: callTimeout.duration
            ))
        }
        if roomMaintenanceWorkers.isEmpty {
            roomMaintenanceWorkers.append(RoomActorMaintenanceWorker(
                scanner: PostgresRoomMaintenanceScanner(database: maintenanceDatabase),
                invoker: RoomRefMaintenanceInvoker(directory: actorDirectory),
                callTimeout: callTimeout.duration
            ))
        }
        let controlPlaneHousekeepingWorker = ControlPlaneHousekeepingWorker(
            store: PostgresControlPlaneHousekeepingStore(database: maintenanceDatabase),
            idempotencyRetention: TimeInterval(configuration.idempotencyRetentionSeconds)
        )
        let accountNotificationDeliverer: (any AccountNotificationDelivering)?
        switch configuration.push {
        case .disabled:
            accountNotificationDeliverer = nil
        case .apns(let pushConfiguration):
            let authorizer = try APNSJWTAuthorizer(
                teamID: pushConfiguration.teamID,
                keyID: pushConfiguration.keyID,
                privateKeyRawBase64: pushConfiguration.privateKeyRawBase64
            )
            let endpointStore = PostgresPushDeviceEndpointStore(
                database: maintenanceDatabase,
                envelopeKey: pushConfiguration.endpointEnvelopeKey
            )
            let pushHTTPClient = URLSessionPushHTTPClient()
            accountNotificationDeliverer = try APNSAccountNotificationDeliverer(
                database: maintenanceDatabase,
                endpointStore: endpointStore,
                httpClient: pushHTTPClient,
                authorizer: authorizer,
                topic: pushConfiguration.topic
            )
        }
        return .init(
            profileSecurityInvalidationWorker: profileSecurityInvalidationWorker,
            readReceiptPreferencePropagationWorker: readReceiptPreferencePropagationWorker,
            revokedDeviceProjectionCleanupWorker: revokedDeviceProjectionCleanupWorker,
            moderationAuditRetentionWorker: moderationAuditRetentionWorker,
            mediaRetentionWorkers: mediaRetentionWorkers,
            roomMaintenanceWorkers: roomMaintenanceWorkers,
            controlPlaneHousekeepingWorker: controlPlaneHousekeepingWorker,
            accountNotificationWorker: AccountNotificationWorker(
                store: PostgresAccountNotificationStore(database: maintenanceDatabase),
                delivery: accountNotificationDeliverer
            )
        )
    }
}
