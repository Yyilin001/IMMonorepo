import IMServerInfrastructure
import IMActorContracts
import IMServerApplication
import IMServerContracts
import Foundation
import IMServerGateway

/// 将网关实际运行组件适配为统一运行压力指标来源。
///
/// 持有调用方注入的组件和固定连接池拓扑，每次调用时重新读取组件快照。
/// 采集不访问数据库验证持久化状态，也不启动后台轮询；跨组件的读取期间运行状态可继续变化。
public struct GatewayRuntimePressureMetricsSource: RuntimePressureMetricsSource {
    private let databaseWorkAdmission: DatabaseWorkAdmissionController
    private let roomRecoveryBatches: (@Sendable () -> RoomRecoveryBatchPressureSnapshot)?
    private let databaseLoans: (@Sendable () -> DatabaseLoanMetricsSnapshot)?
    private let gatewaySendCapacity: GatewaySendCapacity?
    private let databasePools: DatabasePoolTopologySnapshot
    private let syncWakeCoalescer: SyncWakeCoalescer
    private let readReceiptBatcher: (any ReadReceiptBatchMetricsReading)?
    private let directRoomLogAppendStageMetrics: DirectRoomLogAppendStageMetrics?
    private let gatewayEventLoopLagMetrics: EventLoopLagMetrics?
    private let directSendPolicyCache: DirectSendPolicyCache?
    private let preparedGroupEventPageCache: PreparedGroupEventPageCache?
    private let connectionRegistry: DeviceConnectionRegistry?
    private let roomActors: (any RoomRuntimeMetricsReading)?
    private let sendOperationMetrics: (any SendOperationBatchMetricsReading)?
    private let sendOperationOwnerMetrics: (any SendOperationOwnerMetricsReading)?

    /// 连接指标来源，保存依赖而不立即采样。
    ///
    /// 可选依赖默认不提供，对应指标不会被补成零值。
    ///
    /// - Parameters:
    ///   - databaseWorkAdmission: 数据库工作准入控制器。
    ///   - databasePools: 固定连接池配置拓扑；后续采集直接复用此值。
    ///   - syncWakeCoalescer: 同步可用性提示合并器。
    ///   - readReceiptBatcher: 已读回执批处理只读指标来源，可汇总多个物理归属。
    ///   - directRoomLogAppendStageMetrics: 私聊追加阶段耗时收集器。
    ///   - gatewayEventLoopLagMetrics: 网关事件循环延迟收集器。
    ///   - directSendPolicyCache: 私聊发送策略提示缓存。
    ///   - preparedGroupEventPageCache: 共享群事件编码页缓存。
    ///   - connectionRegistry: 设备连接注册表，用于取得在线租约续期批处理指标。
    public init(
        databaseWorkAdmission: DatabaseWorkAdmissionController,
        databasePools: DatabasePoolTopologySnapshot,
        syncWakeCoalescer: SyncWakeCoalescer,
        readReceiptBatcher: (any ReadReceiptBatchMetricsReading)? = nil,
        directRoomLogAppendStageMetrics: DirectRoomLogAppendStageMetrics? = nil,
        gatewayEventLoopLagMetrics: EventLoopLagMetrics? = nil,
        directSendPolicyCache: DirectSendPolicyCache? = nil,
        preparedGroupEventPageCache: PreparedGroupEventPageCache? = nil,
        connectionRegistry: DeviceConnectionRegistry? = nil,
        roomActors: (any RoomRuntimeMetricsReading)? = nil,
        sendOperationMetrics: (any SendOperationBatchMetricsReading)? = nil,
        sendOperationOwnerMetrics: (any SendOperationOwnerMetricsReading)? = nil,
        databaseLoans: (@Sendable () -> DatabaseLoanMetricsSnapshot)? = nil,
        gatewaySendCapacity: GatewaySendCapacity? = nil,
        roomRecoveryBatches: (@Sendable () -> RoomRecoveryBatchPressureSnapshot)? = nil
    ) {
        self.roomRecoveryBatches = roomRecoveryBatches
        self.gatewaySendCapacity = gatewaySendCapacity
        self.databaseLoans = databaseLoans
        self.databaseWorkAdmission = databaseWorkAdmission
        self.databasePools = databasePools
        self.syncWakeCoalescer = syncWakeCoalescer
        self.readReceiptBatcher = readReceiptBatcher
        self.directRoomLogAppendStageMetrics = directRoomLogAppendStageMetrics
        self.gatewayEventLoopLagMetrics = gatewayEventLoopLagMetrics
        self.directSendPolicyCache = directSendPolicyCache
        self.preparedGroupEventPageCache = preparedGroupEventPageCache
        self.connectionRegistry = connectionRegistry
        self.roomActors = roomActors
        self.sendOperationMetrics = sendOperationMetrics
        self.sendOperationOwnerMetrics = sendOperationOwnerMetrics
    }

    /// 采集一次基础压力与已注入组件的状态。
    ///
    /// 准入与同步提示快照通过 `async let` 并行读取，其余组件按各自同步或异步接口读取。
    /// 各读数可能来自不同时间点，适合监控趋势，不应据此推断跨组件业务事务的原子结果。
    ///
    /// - Returns: 固定拓扑和本轮读到的组件快照；未提供依赖或组件无快照时保留 `nil`。
    public func runtimePressureMetricsSnapshot() async -> RuntimePressureMetricsSnapshot {
        async let databaseWork = databaseWorkAdmission.snapshot()
        async let syncWake = syncWakeCoalescer.snapshot()
        let receiptBatching = await readReceiptBatcher?.snapshot()
        let appendStages = directRoomLogAppendStageMetrics?.snapshot()
        let eventLoopLag = gatewayEventLoopLagMetrics?.snapshot()
        let directSendPolicy = await directSendPolicyCache?.snapshot()
        let preparedPageCache = preparedGroupEventPageCache?.snapshot()
        let livePresenceRenewals = await connectionRegistry?.livePresenceRenewalMetrics()
        let actorMetrics = await roomActors?.roomRuntimeMetricsSnapshot()
        return await .init(
            databaseWork: databaseWork,
            databasePools: databasePools,
            syncWake: syncWake,
            readReceiptBatching: receiptBatching,
            directRoomLogAppendStages: appendStages,
            gatewayEventLoopLag: eventLoopLag,
            directSendPolicy: directSendPolicy,
            preparedGroupEventPageCache: preparedPageCache,
            livePresenceRenewals: livePresenceRenewals,
            roomActors: actorMetrics,
            sendOperationBatching: sendOperationMetrics?.sendOperationBatchMetricsSnapshot(),
            sendOperationOwnerBatching: await sendOperationOwnerMetrics?.sendOperationOwnerMetricsSnapshot(),
            databaseLoans: databaseLoans?(),
            gatewayMessageSend: gatewaySendCapacity?.metricsSnapshot(),
            registryRecovery: await connectionRegistry?.registryRecoveryMetricsSnapshot(),
            roomRecoveryBatches: roomRecoveryBatches?()
        )
    }
}
