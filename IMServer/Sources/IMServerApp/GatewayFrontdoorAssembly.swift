import IMServerApplication
import IMServerContracts
import Foundation
import Logging
import IMServer
import IMServerInfrastructure
import IMServerGateway

/// 前台连接、数据库准入、短期缓存与进程内指标的共享依赖。
/// 这些对象只在本阶段构造，不打开 TLS 或指标监听端口。
struct GatewayFrontdoorAssembly {
    let authenticator: PostgresGatewayAuthenticator
    let commandRateLimiter: AuthenticatedGatewayCommandRateLimiter
    let connectionRegistry: DeviceConnectionRegistry
    let syncWakeCoalescer: SyncWakeCoalescer
    let liveSyncNotifier: any LiveSyncNotifier
    let databaseWorkAdmission: DatabaseWorkAdmissionController
    let databasePoolTopology: DatabasePoolTopologySnapshot
    let telemetry: CompositeTelemetrySink
    let prometheusTelemetry: PrometheusTelemetrySink
    let transportMetrics: GatewayTransportMetrics
    let directRoomLogAppendStageMetrics: DirectRoomLogAppendStageMetrics
    let sendCapacity: GatewaySendCapacity
    let gatewayEventLoopLagMetrics: EventLoopLagMetrics
    let directSendPolicyCache: DirectSendPolicyCache

    /// 根据网关配置建立前台限流和可观测性依赖，供后续装配阶段复用。
    static func build(
        configuration: GatewayRuntimeConfiguration,
        topology: GatewayDatabaseTopology,
        logger: Logger
    ) -> Self {
        let database = topology.database
        let authenticator = PostgresGatewayAuthenticator(database: database, tokenKey: configuration.accessTokenKey)
        let commandRateLimiter = AuthenticatedGatewayCommandRateLimiter(
            policy: configuration.commandRateLimitPolicy
        )
        let connectionRegistry = DeviceConnectionRegistry(
            connectionAdmissionPolicy: configuration.authenticatedConnectionAdmissionPolicy,
            livePresenceRenewalConfiguration: .init(
                maximumBatchSize: configuration.livePresenceRenewalBatchSize,
                maximumDelay: .milliseconds(
                    configuration.livePresenceRenewalMaximumDelayMilliseconds
                )
            ),
            maximumConnections: configuration.maximumConnections,
            foregroundFrameLimits: configuration.frameLimits,
            foregroundFrameCompression: configuration.frameCompression,
            foregroundMaximumUncompressedPayloadBytes:
                configuration.frameLimits.maximumPayloadBytes,
            foregroundCompressionThresholdBytes:
                configuration.frameCompressionThresholdBytes,
            foregroundMaximumCompressionExpansionRatio:
                configuration.frameCompressionMaximumExpansionRatio
        )
        let syncWakeCoalescer = SyncWakeCoalescer(
            downstream: connectionRegistry,
            interval: .milliseconds(configuration.syncWakeCoalescingMilliseconds),
            maximumPendingUsers: configuration.syncWakeMaximumPendingUsers,
            maximumConcurrentDeliveries:
                configuration.syncWakeDeliveryConcurrency
        )
        let liveSyncNotifier: any LiveSyncNotifier =
            configuration.syncWakeCoalescingEnabled
                ? syncWakeCoalescer
                : connectionRegistry
        let databaseWorkAdmission = DatabaseWorkAdmissionController(
            policy: Self.databaseWorkAdmissionPolicy(configuration),
            interactiveReadCoverageReservedQueued: coverageReservedQueued(
                maximumReadQueued: configuration.interactiveReadDatabaseWorkMaximumQueued)
        )
        let databasePoolTopology = GatewayPoolMetricsTopology.make(
            configuration: configuration,
            workloadRoles: topology.workloadRoles
        )
        let prometheusTelemetry = PrometheusTelemetrySink()
        let telemetry = CompositeTelemetrySink([
            GatewayApplicationTelemetrySink(
                logger: logger,
                successSamplePermille: configuration.commandSuccessLogSamplePermille,
                slowCommandThresholdMilliseconds:
                    configuration.commandSlowLogThresholdMilliseconds,
                diagnosticLogLimiter: .init(
                    maximumPerSecond:
                        configuration.commandDiagnosticLogMaximumPerSecond
                )
            ),
            prometheusTelemetry,
        ])
        let transportMetrics = GatewayTransportMetrics()
        let directRoomLogAppendStageMetrics = DirectRoomLogAppendStageMetrics()
        let sendCapacity = GatewaySendCapacity(
            maximumBytes: configuration.messageSendMaximumInFlightBytesProcess,
            maximumRequests: configuration.messageSendMaximumInFlightProcess, workers: configuration.tcpEventLoopThreads)
        let gatewayEventLoopLagMetrics = EventLoopLagMetrics()
        let directSendPolicyCache = DirectSendPolicyCache(
            capacity: configuration.directSendPolicyCacheMaximumEntries
        )
        return .init(
            authenticator: authenticator,
            commandRateLimiter: commandRateLimiter,
            connectionRegistry: connectionRegistry,
            syncWakeCoalescer: syncWakeCoalescer,
            liveSyncNotifier: liveSyncNotifier,
            databaseWorkAdmission: databaseWorkAdmission,
            databasePoolTopology: databasePoolTopology,
            telemetry: telemetry,
            prometheusTelemetry: prometheusTelemetry,
            transportMetrics: transportMetrics,
            directRoomLogAppendStageMetrics: directRoomLogAppendStageMetrics,
            sendCapacity: sendCapacity,
            gatewayEventLoopLagMetrics: gatewayEventLoopLagMetrics,
            directSendPolicyCache: directSendPolicyCache
        )
    }
    static func databaseWorkAdmissionPolicy(_ configuration: GatewayRuntimeConfiguration) -> DatabaseWorkAdmissionPolicy {
        .init(
                maximumForegroundWriteInFlight:
                    configuration.foregroundWriteDatabaseWorkLimit,
                maximumForegroundControlWriteInFlight:
                    configuration.foregroundControlWriteDatabaseWorkLimit,
                maximumInteractiveReadInFlight:
                    configuration.interactiveReadDatabaseWorkLimit,
                maximumSyncInFlight: configuration.syncDatabaseWorkLimit,
                maximumForegroundWriteQueued:
                    configuration.foregroundWriteDatabaseWorkMaximumQueued,
                maximumForegroundControlWriteQueued:
                    configuration.foregroundControlWriteDatabaseWorkMaximumQueued,
                maximumInteractiveReadQueued:
                    configuration.interactiveReadDatabaseWorkMaximumQueued,
                maximumSyncQueued: configuration.syncDatabaseWorkMaximumQueued,
                timeout: .milliseconds(
                    configuration.databaseWorkAdmissionTimeoutMilliseconds
                ),
                syncTimeout: .milliseconds(configuration.syncDatabaseWorkAdmissionTimeoutMilliseconds)
            )
    }

    /// Reserve at most one recovery batcher's capacity and leave space for ordinary reads.
    static func coverageReservedQueued(maximumReadQueued: Int) -> Int {
        min(HostRoomRecoveryQueryBatcher.Configuration.defaultMaximumInFlightBatches,
            maximumReadQueued > 1 ? maximumReadQueued - 1 : 0)
    }
}
