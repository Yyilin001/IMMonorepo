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
        let workerLeaderGate: PostgresWorkerLeaderGate
        let delivery: Delivery
        let projection: Projection
        let maintenance: Maintenance
    }

    struct Delivery {
        let forwardRuntimes: [ForwardDeliveryRuntime]
        let roomCDCWorkers: [PostgresRoomCDCWorker]
        let roomCDCWorkKeys: [String]
        let workerLeaderGate: PostgresWorkerLeaderGate
        let contentReviewWorker: ContentReviewWorker?
        let accountNotificationWorker: AccountNotificationWorker
    }

    struct Projection {
        let userStateWorker: UserStateEventWorker?
        let userProjectionWorkers: [PostgresUserProjectionWorker]
        let userShardWorkKeys: [String]
        let workerLeaderGate: PostgresWorkerLeaderGate
        let databaseWorkAdmission: DatabaseWorkAdmissionController
        let messageWritesAreBusy: @Sendable () async -> Bool
        let snapshotArtifactBuilders: [PostgresSnapshotArtifactBuilder]
        let messageProjectionStateBodyCompactionWorker: PostgresMessageProjectionStateBodyCompactionWorker
    }

    struct Maintenance {
        let revokedDeviceProjectionCleanupWorker: RevokedDeviceProjectionCleanupWorker
        let controlPlaneHousekeepingWorker: ControlPlaneHousekeepingWorker
        let syncLogCompactionWorkers: [PostgresUserSyncLogCompactionWorker]
        let roomMaintenanceWorkers: [RoomActorMaintenanceWorker]
        let syncHousekeepingWorkers: [SyncHousekeepingWorker]
        let projectionVersionGCWorkers: [PostgresProjectionVersionGCWorker]
        let personalEventGCWorker: PostgresUserStateEventGCWorker
        let messageProjectionStateGCWorker: PostgresMessageProjectionStateGCWorker
        let forwardDatabases: [any Database]
        let profileSecurityInvalidationWorker: ProfileSecurityInvalidationWorker
        let readReceiptPreferencePropagationWorker: ReadReceiptPreferencePropagationWorker
        let moderationAuditRetentionWorker: ModerationAuditRetentionWorker
        let mediaRetentionWorkers: [MediaRetentionWorker]
    }

    /// 汇集各装配阶段的后台依赖，并建立持久唤醒 outbox 的转发器。
    /// 返回值尚无运行中的 Worker；`GatewayRuntime` 会在 HTTP 服务运行时调用 `start`。
    static func assembleDurableWork(
        configuration: GatewayRuntimeConfiguration,
        prepared: GatewayPreparedAssembly,
        ownerMaintenance: GatewayOwnerMaintenanceAssembly,
        realtime: GatewayActorRealtimeRuntime,
        commands: GatewayCommandAssembly,
        maintenance: GatewayMaintenanceAssembly,
        forwardDelivery: [ForwardDeliveryRuntime]
    ) -> DurableWork {
        let userShardWorks = ownerMaintenance.userShardWorks
        let frontdoor = prepared.frontdoor
        let messageOwner = prepared.roomOwners.hosted?.resources
        let hostedShardIDs = prepared.roomOwners.actorConfiguration.allowedShards.isEmpty
            ? Set([configuration.fixedStorage.room.shardID])
            : prepared.roomOwners.actorConfiguration.allowedShards
        var seenForwardDBURLs: Set<String> = []
        var forwardDatabases: [any Database] = []
        for roomShard in configuration.fixedStorage.rooms where hostedShardIDs.contains(roomShard.shardID) {
            guard seenForwardDBURLs.insert(roomShard.databaseURL).inserted else { continue }
            forwardDatabases.append(prepared.topology.roomDatabase(for: roomShard, preferredRole: .delivery))
        }
        if forwardDatabases.isEmpty {
            forwardDatabases.append(prepared.topology.deliveryDatabase)
        }
        return .init(
            workerLeaderGate: ownerMaintenance.workerLeaderGate,
            delivery: .init(
                forwardRuntimes: forwardDelivery,
                roomCDCWorkers: ownerMaintenance.roomCDCWorkers,
                roomCDCWorkKeys: ownerMaintenance.roomCDCWorkKeys,
                workerLeaderGate: ownerMaintenance.workerLeaderGate,
                contentReviewWorker: commands.contentReviewWorker,
                accountNotificationWorker: maintenance.accountNotificationWorker
            ),
            projection: .init(
                userStateWorker: ownerMaintenance.userStateWorker,
                userProjectionWorkers: userShardWorks.map(\.userProjectionWorker),
                userShardWorkKeys: ownerMaintenance.userShardWorkKeys,
                workerLeaderGate: ownerMaintenance.workerLeaderGate,
                databaseWorkAdmission: frontdoor.databaseWorkAdmission,
                messageWritesAreBusy: {
                    guard let messageOwner else { return false }
                    let pressure = await messageOwner.sendOperationOwnerMetricsSnapshot()
                    return pressure.queuedTurns > 0 || (pressure.connectionWorkers > 0
                        && pressure.executingConnectionWorkers >= pressure.connectionWorkers)
                },
                snapshotArtifactBuilders: userShardWorks.map(\.snapshotArtifactBuilder),
                messageProjectionStateBodyCompactionWorker: ownerMaintenance.messageProjectionStateBodyCompactionWorker
            ),
            maintenance: .init(
                revokedDeviceProjectionCleanupWorker: maintenance.revokedDeviceProjectionCleanupWorker,
                controlPlaneHousekeepingWorker: maintenance.controlPlaneHousekeepingWorker,
                syncLogCompactionWorkers: userShardWorks.map(\.syncLogCompactionWorker),
                roomMaintenanceWorkers: maintenance.roomMaintenanceWorkers,
                syncHousekeepingWorkers: userShardWorks.map(\.syncHousekeepingWorker),
                projectionVersionGCWorkers: userShardWorks.map(\.projectionVersionGCWorker),
                personalEventGCWorker: ownerMaintenance.personalEventGCWorker,
                messageProjectionStateGCWorker: ownerMaintenance.messageProjectionStateGCWorker,
                forwardDatabases: forwardDatabases,
                profileSecurityInvalidationWorker: maintenance.profileSecurityInvalidationWorker,
                readReceiptPreferencePropagationWorker: maintenance.readReceiptPreferencePropagationWorker,
                moderationAuditRetentionWorker: maintenance.moderationAuditRetentionWorker,
                mediaRetentionWorkers: maintenance.mediaRetentionWorkers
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
        let leaderGate = durable.workerLeaderGate
        workers.start {
            await leaderGate.runElectionLoop()
        }
        startRealtimeWorkers(on: workers)
        startProjectionWorkers(durable.projection, on: workers)
        startDeliveryWorkers(durable.delivery, on: workers)
        startMaintenanceWorkers(durable.maintenance, on: workers, maintenanceCadence: maintenanceCadence)
        return workers
    }
}
