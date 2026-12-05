import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMServer
import IMServerInfrastructure
import Logging

/// 后台工作所需的依赖集合，按投递、投影、维护三类组织。
/// 接入节点只保留本机任务，持久任务由负责写入的节点装配。
struct GatewayBackgroundWorkers {
    let configuration: GatewayRuntimeConfiguration
    let logger: Logger
    let syncWakeCoalescer: SyncWakeCoalescer
    let deviceRevocationWorker: DeviceRevocationWorker
    let durable: DurableWork?

    struct DurableWork {
        let delivery: Delivery
        let projection: Projection
        let maintenance: Maintenance
    }

    struct Delivery {
        let forwardRuntime: ForwardDeliveryRuntime
        let roomCDC: PostgresRoomCDCWorker
        let userSyncWakeRelay: UserSyncWakeRelay
        let contentReviewWorker: ContentReviewWorker?
        let pushWakeWorker: PushWakeWorker?
        let accountNotificationWorker: AccountNotificationWorker
    }

    struct Projection {
        let userStateWorker: UserStateEventWorker
        let userProjectionWorker: PostgresUserProjectionWorker
        let databaseWorkAdmission: DatabaseWorkAdmissionController
        let messageWritesAreBusy: @Sendable () async -> Bool
        let snapshotArtifactBuilder: PostgresSnapshotArtifactBuilder
        let messageProjectionStateBodyCompactionWorker: PostgresMessageProjectionStateBodyCompactionWorker
    }

    struct Maintenance {
        let revokedDeviceProjectionCleanupWorker: RevokedDeviceProjectionCleanupWorker
        let controlPlaneHousekeepingWorker: ControlPlaneHousekeepingWorker
        let syncLogCompactionWorker: PostgresUserSyncLogCompactionWorker
        let roomMaintenanceWorker: RoomActorMaintenanceWorker
        let syncHousekeepingWorker: SyncHousekeepingWorker
        let projectionVersionGCWorker: PostgresProjectionVersionGCWorker
        let personalEventGCWorker: PostgresUserStateEventGCWorker
        let messageProjectionStateGCWorker: PostgresMessageProjectionStateGCWorker
        let forwardDatabase: any Database
        let profileSecurityInvalidationWorker: ProfileSecurityInvalidationWorker
        let readReceiptPreferencePropagationWorker: ReadReceiptPreferencePropagationWorker
        let moderationAuditRetentionWorker: ModerationAuditRetentionWorker
        let mediaRetentionWorker: MediaRetentionWorker
    }

    /// 汇集各装配阶段的后台依赖，并建立持久唤醒 outbox 的转发器。
    /// 返回值尚无运行中的 Worker；`GatewayRuntime` 会在 HTTP 服务运行时调用 `start`。
    static func assembleDurableWork(
        prepared: GatewayPreparedAssembly,
        ownerMaintenance: GatewayOwnerMaintenanceAssembly,
        realtime: GatewayActorRealtimeRuntime,
        commands: GatewayCommandAssembly,
        maintenance: GatewayMaintenanceAssembly,
        forwardDelivery: ForwardDeliveryRuntime
    ) -> DurableWork {
        let userShardWork = ownerMaintenance.userShardWork
        let frontdoor = prepared.frontdoor
        let messageOwner = prepared.roomOwners.hosted?.resources
        return .init(
            delivery: .init(
                forwardRuntime: forwardDelivery,
                roomCDC: ownerMaintenance.roomCDC,
                userSyncWakeRelay: .init(store: realtime.userSyncWakeStore, publisher: realtime.publisher),
                contentReviewWorker: commands.contentReviewWorker,
                pushWakeWorker: maintenance.pushWakeWorker,
                accountNotificationWorker: maintenance.accountNotificationWorker
            ),
            projection: .init(
                userStateWorker: ownerMaintenance.userStateWorker,
                userProjectionWorker: userShardWork.userProjectionWorker,
                databaseWorkAdmission: frontdoor.databaseWorkAdmission,
                messageWritesAreBusy: {
                    guard let messageOwner else { return false }
                    let pressure = await messageOwner.sendOperationOwnerMetricsSnapshot()
                    return pressure.queuedTurns > 0 || (pressure.connectionWorkers > 0
                        && pressure.executingConnectionWorkers >= pressure.connectionWorkers)
                },
                snapshotArtifactBuilder: userShardWork.snapshotArtifactBuilder,
                messageProjectionStateBodyCompactionWorker: ownerMaintenance.messageProjectionStateBodyCompactionWorker
            ),
            maintenance: .init(
                revokedDeviceProjectionCleanupWorker: maintenance.revokedDeviceProjectionCleanupWorker,
                controlPlaneHousekeepingWorker: maintenance.controlPlaneHousekeepingWorker,
                syncLogCompactionWorker: userShardWork.syncLogCompactionWorker,
                roomMaintenanceWorker: maintenance.roomMaintenanceWorker,
                syncHousekeepingWorker: userShardWork.syncHousekeepingWorker,
                projectionVersionGCWorker: userShardWork.projectionVersionGCWorker,
                personalEventGCWorker: ownerMaintenance.personalEventGCWorker,
                messageProjectionStateGCWorker: ownerMaintenance.messageProjectionStateGCWorker,
                forwardDatabase: prepared.topology.deliveryDatabase,
                profileSecurityInvalidationWorker: maintenance.profileSecurityInvalidationWorker,
                readReceiptPreferencePropagationWorker: maintenance.readReceiptPreferencePropagationWorker,
                moderationAuditRetentionWorker: maintenance.moderationAuditRetentionWorker,
                mediaRetentionWorker: maintenance.mediaRetentionWorker
            )
        )
    }

    /// 启动全部后台任务，返回供停机时统一取消与排空的监督器。
    func start() throws -> GatewayWorkerSupervisor {
        let workers = GatewayWorkerSupervisor()
        guard let durable else {
            startRealtimeWorkers(on: workers)
            startLocalDeviceRevocation(on: workers)
            return workers
        }
        let maintenanceCadence = try MaintenanceCadence(
            intervalMilliseconds: configuration.maintenancePollIntervalMilliseconds
        )
        startRealtimeWorkers(on: workers)
        startProjectionWorkers(durable.projection, on: workers)
        startDeliveryWorkers(durable.delivery, on: workers)
        startMaintenanceWorkers(durable.maintenance, on: workers, maintenanceCadence: maintenanceCadence)
        return workers
    }
}
