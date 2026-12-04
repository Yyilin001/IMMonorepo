import IMV2ServerApplication
import IMV2ServerContracts
import FluentKit
import Foundation
import IMV2Server
import IMV2ServerInfrastructure
import Logging

/// 后台工作所需的依赖集合，按投递、投影、维护三类组织。
/// 接入节点只保留本机任务，持久任务由负责写入的节点装配。
struct GatewayBackgroundWorkers {
    let configuration: V2GatewayRuntimeConfiguration
    let logger: Logger
    let syncWakeCoalescer: V2SyncWakeCoalescer
    let deviceRevocationWorker: V2DeviceRevocationWorker
    let durable: DurableWork?

    struct DurableWork {
        let delivery: Delivery
        let projection: Projection
        let maintenance: Maintenance
    }

    struct Delivery {
        let forwardRuntime: V2ForwardDeliveryRuntime
        let roomCDC: PostgresV2RoomCDCWorker
        let userSyncWakeRelay: V2UserSyncWakeRelay
        let contentReviewWorker: V2ContentReviewWorker?
        let pushWakeWorker: V2PushWakeWorker?
        let accountNotificationWorker: V2AccountNotificationWorker
    }

    struct Projection {
        let userStateWorker: V2UserStateEventWorker
        let userProjectionWorker: PostgresV2UserProjectionWorker
        let databaseWorkAdmission: V2DatabaseWorkAdmissionController
        let messageWritesAreBusy: @Sendable () async -> Bool
        let snapshotArtifactBuilder: PostgresV2SnapshotArtifactBuilder
        let messageProjectionStateBodyCompactionWorker: PostgresV2MessageProjectionStateBodyCompactionWorker
    }

    struct Maintenance {
        let revokedDeviceProjectionCleanupWorker: V2RevokedDeviceProjectionCleanupWorker
        let controlPlaneHousekeepingWorker: V2ControlPlaneHousekeepingWorker
        let syncLogCompactionWorker: PostgresV2UserSyncLogCompactionWorker
        let roomMaintenanceWorker: V2RoomActorMaintenanceWorker
        let syncHousekeepingWorker: V2SyncHousekeepingWorker
        let projectionVersionGCWorker: PostgresV2ProjectionVersionGCWorker
        let personalEventGCWorker: PostgresV2UserStateEventGCWorker
        let messageProjectionStateGCWorker: PostgresV2MessageProjectionStateGCWorker
        let forwardDatabase: any Database
        let profileSecurityInvalidationWorker: V2ProfileSecurityInvalidationWorker
        let readReceiptPreferencePropagationWorker: V2ReadReceiptPreferencePropagationWorker
        let moderationAuditRetentionWorker: V2ModerationAuditRetentionWorker
        let mediaRetentionWorker: V2MediaRetentionWorker
    }

    /// 汇集各装配阶段的后台依赖，并建立持久唤醒 outbox 的转发器。
    /// 返回值尚无运行中的 Worker；`GatewayRuntime` 会在 HTTP 服务运行时调用 `start`。
    static func assembleDurableWork(
        prepared: GatewayPreparedAssembly,
        ownerMaintenance: GatewayOwnerMaintenanceAssembly,
        realtime: GatewayActorRealtimeRuntime,
        commands: GatewayCommandAssembly,
        maintenance: GatewayMaintenanceAssembly,
        forwardDelivery: V2ForwardDeliveryRuntime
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
        let maintenanceCadence = try V2MaintenanceCadence(
            intervalMilliseconds: configuration.maintenancePollIntervalMilliseconds
        )
        startRealtimeWorkers(on: workers)
        startProjectionWorkers(durable.projection, on: workers)
        startDeliveryWorkers(durable.delivery, on: workers)
        startMaintenanceWorkers(durable.maintenance, on: workers, maintenanceCadence: maintenanceCadence)
        return workers
    }
}
