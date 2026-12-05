import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMServer
import IMServerInfrastructure

/// 按工作负载的连接池构造维护任务和指标来源。
struct GatewayOwnerMaintenanceAssembly {
    let personalEventGCWorker: PostgresUserStateEventGCWorker
    let messageProjectionStateBodyCompactionWorker: PostgresMessageProjectionStateBodyCompactionWorker
    let messageProjectionStateGCWorker: PostgresMessageProjectionStateGCWorker
    let durableWorkMetrics: AggregateDurableWorkMetricsSource
    let userShardWork: GatewayUserShardWork
    let userStateWorker: UserStateEventWorker
    let roomCDC: PostgresRoomCDCWorker

    /// 汇总控制库、用户分片和房间归属库的指标，并准备持久投递 Worker。
    /// 此阶段只创建 Worker 和指标源，轮询由 `GatewayBackgroundWorkers.start` 启动。
    static func build(
        configuration: GatewayRuntimeConfiguration,
        topology: GatewayDatabaseTopology
    ) throws -> Self {
        let userShardWork = GatewayUserShardWork.build(
            configuration: configuration,
            projectionLocation: topology.projectionLocation,
            maintenanceLocation: topology.maintenanceLocation
        )

        let maintenanceDatabase = topology.maintenanceDatabase
        let personalEventGCWorker = PostgresUserStateEventGCWorker(database: maintenanceDatabase)
        let messageProjectionStateBodyCompactionWorker = PostgresMessageProjectionStateBodyCompactionWorker(database: maintenanceDatabase)
        let messageProjectionStateGCWorker = PostgresMessageProjectionStateGCWorker(database: maintenanceDatabase,
            retention: TimeInterval(configuration.messageProjectionStateRetentionSeconds))
        let durableWorkMetrics = AggregateDurableWorkMetricsSource(sources: [
            PostgresDurableWorkMetricsSource(database: maintenanceDatabase,
                gatewayNodeID: configuration.gatewayNodeID, includesUserShardMetrics: false),
            PostgresUserStateEventMetricsSource(database: maintenanceDatabase),
            PostgresRoomMessageStateMetricsSource(database: maintenanceDatabase),
            PostgresSendCompletionMetricsSource(database: maintenanceDatabase),
            userShardWork.userShardMetricsSource
        ])
        let userStateProjector = try RoutedUserStateEventProjector(
            routeFence: topology.userStateRouter,
            registry: topology.deliveryUserShardStorage
        )
        let userStateWorker = UserStateEventWorker(
            outbox: try PostgresUserStateEventOutbox(database: topology.deliveryDatabase), projector: userStateProjector)
        let roomCDC = try PostgresRoomCDCWorker(databaseURL: configuration.roomCDCDatabaseURL,
            maintenanceDatabase: maintenanceDatabase, deliveryDatabase: topology.deliveryDatabase,
            concurrentWriters: configuration.databaseWorkloadPoolIsolationEnabled
                ? min(ProcessInfo.processInfo.activeProcessorCount,
                      max(1, configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: .delivery)
                          * configuration.databasePoolEventLoopCount(for: .delivery) - 1)) : 1)
        return .init(
            personalEventGCWorker: personalEventGCWorker,
            messageProjectionStateBodyCompactionWorker: messageProjectionStateBodyCompactionWorker,
            messageProjectionStateGCWorker: messageProjectionStateGCWorker,
            durableWorkMetrics: durableWorkMetrics,
            userShardWork: userShardWork,
            userStateWorker: userStateWorker,
            roomCDC: roomCDC
        )
    }
}
