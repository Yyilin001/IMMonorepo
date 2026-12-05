import IMV2ServerApplication
import IMV2ServerContracts
import FluentKit
import Foundation
import IMV2Server
import IMV2ServerInfrastructure

/// 按工作负载的连接池构造维护任务和指标来源。
struct GatewayOwnerMaintenanceAssembly {
    let personalEventGCWorker: PostgresV2UserStateEventGCWorker
    let messageProjectionStateBodyCompactionWorker: PostgresV2MessageProjectionStateBodyCompactionWorker
    let messageProjectionStateGCWorker: PostgresV2MessageProjectionStateGCWorker
    let durableWorkMetrics: V2AggregateDurableWorkMetricsSource
    let userShardWork: GatewayUserShardWork
    let userStateWorker: V2UserStateEventWorker
    let roomCDC: PostgresV2RoomCDCWorker

    /// 汇总控制库、用户分片和房间归属库的指标，并准备持久投递 Worker。
    /// 此阶段只创建 Worker 和指标源，轮询由 `GatewayBackgroundWorkers.start` 启动。
    static func build(
        configuration: V2GatewayRuntimeConfiguration,
        topology: GatewayDatabaseTopology
    ) throws -> Self {
        let userShardWork = GatewayUserShardWork.build(
            configuration: configuration,
            projectionLocation: topology.projectionLocation,
            maintenanceLocation: topology.maintenanceLocation
        )

        let maintenanceDatabase = topology.maintenanceDatabase
        let personalEventGCWorker = PostgresV2UserStateEventGCWorker(database: maintenanceDatabase)
        let messageProjectionStateBodyCompactionWorker = PostgresV2MessageProjectionStateBodyCompactionWorker(database: maintenanceDatabase)
        let messageProjectionStateGCWorker = PostgresV2MessageProjectionStateGCWorker(database: maintenanceDatabase,
            retention: TimeInterval(configuration.messageProjectionStateRetentionSeconds))
        let durableWorkMetrics = V2AggregateDurableWorkMetricsSource(sources: [
            PostgresV2DurableWorkMetricsSource(database: maintenanceDatabase,
                gatewayNodeID: configuration.gatewayNodeID, includesUserShardMetrics: false),
            PostgresV2UserStateEventMetricsSource(database: maintenanceDatabase),
            PostgresV2RoomMessageStateMetricsSource(database: maintenanceDatabase),
            PostgresV2SendCompletionMetricsSource(database: maintenanceDatabase),
            userShardWork.userShardMetricsSource
        ])
        let userStateProjector = try V2RoutedUserStateEventProjector(
            routeFence: topology.userStateRouter,
            registry: topology.deliveryUserShardStorage
        )
        let userStateWorker = V2UserStateEventWorker(
            outbox: try PostgresV2UserStateEventOutbox(database: topology.deliveryDatabase), projector: userStateProjector)
        let roomCDC = try PostgresV2RoomCDCWorker(databaseURL: configuration.roomCDCDatabaseURL,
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
