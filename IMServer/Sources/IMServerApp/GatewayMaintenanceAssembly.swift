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
    let mediaRetentionWorker: MediaRetentionWorker
    let roomMaintenanceWorker: RoomActorMaintenanceWorker
    let controlPlaneHousekeepingWorker: ControlPlaneHousekeepingWorker
    let pushWakeWorker: PushWakeWorker?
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
        let mediaRetentionWorker = try MediaRetentionWorker(
            store: PostgresMediaRetentionStore(database: maintenanceDatabase),
            withdrawnRetention: TimeInterval(configuration.mediaWithdrawnRetentionSeconds)
        )
        // 房间日志保留：permanent 计入全部回执，window 只计入窗口内回执；
        // 缺少回执的当前成员始终保护历史，裁剪下界告知返回客户端历史不完整。
        let roomMaintenanceWorker = RoomActorMaintenanceWorker(scanner: PostgresRoomMaintenanceScanner(database: maintenanceDatabase),
            invoker: RoomRefMaintenanceInvoker(directory: actorDirectory), callTimeout: callTimeout.duration)
        let controlPlaneHousekeepingWorker = ControlPlaneHousekeepingWorker(
            store: PostgresControlPlaneHousekeepingStore(database: maintenanceDatabase),
            idempotencyRetention: TimeInterval(configuration.idempotencyRetentionSeconds)
        )
        let pushWakeWorker: PushWakeWorker?
        let roomRouter = PostgresRoomShardRouter(database: maintenanceDatabase)
        let roomShardID = configuration.fixedStorage.room.shardID
        switch configuration.push {
        case .disabled:
            pushWakeWorker = nil
        case .apns(let pushConfiguration):
            let authorizer = try APNSJWTAuthorizer(
                teamID: pushConfiguration.teamID,
                keyID: pushConfiguration.keyID,
                privateKeyRawBase64: pushConfiguration.privateKeyRawBase64
            )
            let provider = try APNSPushWakeProvider(
                endpointStore: PostgresPushDeviceEndpointStore(
                    database: maintenanceDatabase,
                    envelopeKey: pushConfiguration.endpointEnvelopeKey
                ),
                httpClient: URLSessionPushHTTPClient(),
                authorizer: authorizer,
                topic: pushConfiguration.topic
            )
            pushWakeWorker = .init(
                store: PostgresPushWakeStore(
                    database: maintenanceDatabase,
                    conversationMuted: { roomID, userID, now in
                        let route = try await roomRouter.route(for: RoomID(roomID.uuidString))
                        guard route.shardID == roomShardID,
                              let sql = maintenanceDatabase as? any SQLDatabase else {
                            throw RoomWriteStoreError.corruptPersistenceState
                        }
                        return try await sql.raw("""
                            SELECT EXISTS (SELECT 1 FROM im.user_room_preferences
                                WHERE room_id = \(bind: roomID) AND user_id = \(bind: userID)
                                  AND mute_until > \(bind: now)) AS muted
                            """).first(decoding: GatewayPushMuteRow.self)?.muted == true
                    }
                ),
                provider: provider
            )
        }
        return .init(
            profileSecurityInvalidationWorker: profileSecurityInvalidationWorker,
            readReceiptPreferencePropagationWorker: readReceiptPreferencePropagationWorker,
            revokedDeviceProjectionCleanupWorker: revokedDeviceProjectionCleanupWorker,
            moderationAuditRetentionWorker: moderationAuditRetentionWorker,
            mediaRetentionWorker: mediaRetentionWorker,
            roomMaintenanceWorker: roomMaintenanceWorker,
            controlPlaneHousekeepingWorker: controlPlaneHousekeepingWorker,
            pushWakeWorker: pushWakeWorker,
            accountNotificationWorker: AccountNotificationWorker(store: PostgresAccountNotificationStore(database: maintenanceDatabase))
        )
    }
}

private struct GatewayPushMuteRow: Decodable { let muted: Bool }
