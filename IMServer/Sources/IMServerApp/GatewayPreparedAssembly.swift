import Foundation
import IMServerApplication
import IMServerContracts
import IMServerGateway
import Logging
import IMActorApplication
import IMActorContracts
import IMServerHTTP
import Vapor
import IMServer
import IMServerInfrastructure

/// Actor 启动前所需的依赖快照；包含数据库拓扑、投影、前台连接和房间归属资源。
/// 此阶段只准备依赖并配置指标地址，不启动房间 Actor 或 Broker。
struct GatewayPreparedAssembly {
    let topology: GatewayDatabaseTopology
    let frontdoor: GatewayFrontdoorAssembly
    let ownerMaintenance: GatewayOwnerMaintenanceAssembly?
    let durableWorkMetrics: CachedDurableWorkMetricsSource
    let projection: GatewayProjectionAssembly
    let roomOwners: GatewayRoomOwnerAssembly
    let coLocatedControlBuckets: Set<String>

    /// 先验证数据库拓扑，再建立前台/维护依赖、用户分片路由及房间归属资源。
    ///
    /// 这里的失败无需清理 Actor 或 Broker；数据库连接池仍由 `GatewayInfrastructure` 持有。
    static func build(
        configuration: GatewayRuntimeConfiguration,
        actorConfiguration: RoomActorApplicationConfiguration,
        resources: DatabaseWorkloadResources,
        app: Application,
        logger: Logger
    ) async throws -> Self {
        let topology = try await GatewayDatabaseTopology.build(
            configuration: configuration, resources: resources, logger: logger,
            actorConfiguration: actorConfiguration
        )
        let coLocatedControlBuckets = Set(
            configuration.fixedStorage.users
                .filter { $0.databaseURL == configuration.databaseURL }
                .map(\.bucket)
        )
        // 指标端口仅监听配置的运维地址，不由客户端 TLS 监听器暴露。
        app.serverConfiguration.hostname = configuration.metrics.host
        app.serverConfiguration.port = configuration.metrics.port
        let frontdoor = GatewayFrontdoorAssembly.build(
            configuration: configuration, topology: topology, logger: logger
        )
        let ownerMaintenance = actorConfiguration.isSingleCoreIngress ? nil
            : try GatewayOwnerMaintenanceAssembly.build(
                configuration: configuration,
                actorConfiguration: actorConfiguration,
                topology: topology
            )
        let metricsSource: any DurableWorkMetricsSource
        if let ownerMaintenance {
            metricsSource = ownerMaintenance.durableWorkMetrics
        } else {
            metricsSource = PostgresGatewayRevocationMetricsSource(
                database: topology.maintenanceDatabase, nodeID: configuration.gatewayNodeID)
        }
        let durableWorkMetrics = CachedDurableWorkMetricsSource(
            source: metricsSource,
            minimumRefreshInterval: TimeInterval(configuration.metricsMinimumRefreshIntervalMilliseconds) / 1_000,
            maximumRefreshDuration: TimeInterval(configuration.metricsRefreshTimeoutMilliseconds) / 1_000
        )
        let projection = try await GatewayProjectionAssembly.build(
            configuration: configuration,
            topology: topology,
            coLocatedControlBuckets: coLocatedControlBuckets
        )
        let roomOwners = try GatewayRoomOwnerAssembly.build(
            configuration: configuration,
            actorConfiguration: actorConfiguration,
            topology: topology,
            userShardProjectionDelivery: projection.userShardProjectionDelivery,
            databaseWorkAdmission: frontdoor.databaseWorkAdmission,
            directSendPolicyCache: frontdoor.directSendPolicyCache,
            directRoomLogAppendStageMetrics: frontdoor.directRoomLogAppendStageMetrics
        )
        return .init(
            topology: topology,
            frontdoor: frontdoor,
            ownerMaintenance: ownerMaintenance,
            durableWorkMetrics: durableWorkMetrics,
            projection: projection,
            roomOwners: roomOwners,
            coLocatedControlBuckets: coLocatedControlBuckets
        )
    }

    /// Actor 已建立后，把 Actor、连接池及缓存的压力指标接入运维 HTTP 应用。
    /// 此操作仅登记路由；实际监听由 `GatewayRuntime.runServices` 启动。
    func registerMetrics(on app: Application, actors: RoomActorApplication, actorRealtimeMetrics: (any ActorRealtimeMetricsSource)? = nil) {
        let frontdoor = self.frontdoor
        let projection = self.projection
        let roomOwners = self.roomOwners
        let topology = self.topology
        let owner = roomOwners.hosted?.resources
        let roomRecoveryBatches: (@Sendable () -> RoomRecoveryBatchPressureSnapshot)? = owner.map { resource in
            { @Sendable in resource.recoveryBatchPressureSnapshot() }
        }
        let schedulingRegistry = frontdoor.connectionRegistry
        let roomCDCWorkers = ownerMaintenance?.roomCDCWorkers ?? []
        let traceCollection: SendPathTrace.Collection? = switch ProcessInfo.processInfo.environment["IM_SEND_PATH_TRACE_MODE"] {
        case "all": .all
        case "sampled": .sampledOperations
        default: nil
        }
        SendPathTraceLogging.install(collection: traceCollection)
        VaporMetricsRoutes.register(on: app, telemetry: frontdoor.prometheusTelemetry,
            connectionMetrics: frontdoor.connectionRegistry, transportMetrics: frontdoor.transportMetrics,
            durableWorkMetrics: durableWorkMetrics, includesGlobalDurableWork: ownerMaintenance != nil,
            runtimePressureMetrics: GatewayRuntimePressureMetricsSource(
                databaseWorkAdmission: frontdoor.databaseWorkAdmission, databasePools: frontdoor.databasePoolTopology,
                syncWakeCoalescer: frontdoor.syncWakeCoalescer,
                readReceiptBatcher: owner?.receiptBatchMetrics,
                directRoomLogAppendStageMetrics: frontdoor.directRoomLogAppendStageMetrics,
                gatewayEventLoopLagMetrics: frontdoor.gatewayEventLoopLagMetrics,
                directSendPolicyCache: frontdoor.directSendPolicyCache,
                preparedGroupEventPageCache: projection.preparedGroupEventPageCache,
                connectionRegistry: frontdoor.connectionRegistry, roomActors: actors,
                sendOperationMetrics: owner?.sendOperationMetrics,
                sendOperationOwnerMetrics: owner,
                databaseLoans: {
                    let snapshot = topology.loanMetricsSnapshot()
                    let ordinary = snapshot.classes[.ordinary, default: .init()]
                    let activation = snapshot.classes[.activation, default: .init()]
                    let renewal = snapshot.classes[.renewal, default: .init()]
                    let sync = snapshot.classes[.sync, default: .init()]
                    return .init(
                        ordinary: .init(inFlight: ordinary.inFlight, queued: ordinary.queued,
                                        granted: ordinary.granted, rejected: ordinary.rejected),
                        activation: .init(inFlight: activation.inFlight, queued: activation.queued,
                                          granted: activation.granted, rejected: activation.rejected),
                        renewal: .init(inFlight: renewal.inFlight, queued: renewal.queued,
                                       granted: renewal.granted, rejected: renewal.rejected),
                        sync: .init(inFlight: sync.inFlight, queued: sync.queued,
                                    granted: sync.granted, rejected: sync.rejected),
                        observations: loanObservationMetrics(snapshot.observations), pools: topology.loanMetricsByPool())
                }, gatewaySendCapacity: frontdoor.sendCapacity,
                roomRecoveryBatches: roomRecoveryBatches),
            actorRealtimeMetrics: actorRealtimeMetrics,
            recoverySchedulingMetrics: { schedulingRegistry.recoverySchedulingMetricsSnapshot() },
            roomHeadDeliveryMetrics: {
                renderPrometheusRoomSubscriptionHeadDeliveryMetrics(
                    RoomSubscriptionHeadDeliveryMetrics.shared.snapshot())
                    + renderPrometheusGatewayHeartbeatDiagnostics()
                    + GatewayJournalRecoveryCoordinator.prometheus()
                    + GatewayJournalDiagnostics.prometheus()
                    + PostgresRoomCDCWorker.combinedProjectionPrometheus(roomCDCWorkers)
            })
    }
}

/// 内部观测与对外指标共享固定标签，仅转换聚合快照。
private func loanObservationMetrics(
    _ observations: [DatabaseLoanSource: DatabaseLoanSourceSnapshot]
) -> [DatabaseLoanObservationMetricSource: DatabaseLoanObservationSourceMetric] {
    var result: [DatabaseLoanObservationMetricSource: DatabaseLoanObservationSourceMetric] = [:]
    for source in DatabaseLoanSource.allCases {
        let observed = observations[source, default: .init()]
        var metric = DatabaseLoanObservationSourceMetric()
        metric.actualHeldCount = observed.actualHeldCount
        metric.actualHeldTotalMilliseconds = observed.actualHeldTotalMilliseconds
        metric.actualHeldMaxMilliseconds = observed.actualHeldMaxMilliseconds
        for (phase, item) in observed.sqlPhases {
            var value = DatabaseLoanObservationSQLMetric()
            value.count = item.count
            value.totalMilliseconds = item.totalMilliseconds
            value.maxMilliseconds = item.maxMilliseconds
            metric.sqlPhases[phase] = value
        }
        for stage in DatabaseLoanStage.allCases {
            let item = observed.stages[stage, default: .init()]
            var value = DatabaseLoanObservationStageMetric()
            value.active = item.active
            value.oldestMilliseconds = item.oldestMilliseconds
            value.count = item.count
            value.totalMilliseconds = item.totalMilliseconds
            value.maxMilliseconds = item.maxMilliseconds
            metric.stages[stage] = value
        }
        result[source] = metric
    }
    return result
}
