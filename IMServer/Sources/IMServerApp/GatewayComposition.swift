import IMServerApplication
import IMServerContracts
import IMActorContracts
import Foundation
import Logging
import IMServerGateway
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import IMServer
import IMServerInfrastructure
import IMServerHTTP
import IMActorApplication
import Vapor

/// 网关的进程组合根，负责把各装配阶段连接成可运行的服务。
///
/// `build` 会启动房间 Actor，并构造 TLS 服务与后台 Worker 的依赖；
/// 监听端口绑定和 Worker 轮询由 `GatewayRuntime.runServices` 稍后执行。
/// 装配失败先排空作者资料工作与 TLS，再排空 Actor 和已创建的辅助服务。
struct GatewayComposition {
    let server: TLSGatewayServer?
    let actors: RoomActorApplication
    let actorConfiguration: RoomActorApplicationConfiguration
    let connectionRegistry: DeviceConnectionRegistry
    let backgroundWorkers: GatewayBackgroundWorkers
    let accountRoomChangeService: AccountRoomChangeService
    let actorRealtime: GatewayActorRealtimeRuntime
    let authorPresentations: AuthorPresentationRuntime?
    let shutdownGrace: Duration
    let durableOwnerResourcesByShard: [String: RoomServerOwnerResources]
    private let policies: GatewayPolicyAssembly?
    private let roomCoreAuthorities: [String: GatewaySingleRoomCoreAuthority]
    private let databaseTopology: GatewayDatabaseTopology
    private let resourceStorage: ResourceStorageAssembly?
    private let clusterPresenceRegistration: ClusterPresenceNodeRegistration?

    var durableOwnerResources: RoomServerOwnerResources? {
        durableOwnerResourcesByShard.keys.sorted().first.flatMap { durableOwnerResourcesByShard[$0] }
    }

    /// 按依赖顺序组装网关，并持有后续运行与停机所需的组件。
    ///
    /// 本方法在 `RoomActorApplication.start` 启动房间 Actor 节点，随后构造房间服务、
    /// 实时通知、命令处理、维护任务和 TLS 传输，并初始化撤销处理游标。
    /// TLS 端口、指标 HTTP 端口及后台 Worker 分别由 `GatewayRuntime.runServices` 中的
    /// `server.bind()`、`HTTPService.withRunning`、`backgroundWorkers.start()` 启动。
    /// Actor 与实时 Runtime 创建后立即记录在局部状态中，以便任一后续抛错路径清理已启动的部分。
    /// 若 Actor 无法在失败期限内排空，会以失败状态退出进程，避免释放仍被使用的数据库资源。
    static func build(
        configuration: GatewayRuntimeConfiguration,
        actorConfiguration: RoomActorApplicationConfiguration,
        resourceConfiguration: ResourceRuntimeConfiguration?,
        resources: DatabaseWorkloadResources,
        app: Application,
        logger: Logger
    ) async throws -> Self {
        // 构建可能在任一阶段失败；这些可选值只记录已经创建、需要回滚的资源。
        var actorRealtime: GatewayActorRealtimeRuntime?
        var accountRoomChangeService: AccountRoomChangeService?
        var roomActorApplication: RoomActorApplication?
        var authorPresentations: AuthorPresentationRuntime?
        var constructedServer: TLSGatewayServer?
        var durableOwnerResourcesByShard: [String: RoomServerOwnerResources] = [:]
        var databaseTopology: GatewayDatabaseTopology?
        var preparedConnectionRegistry: DeviceConnectionRegistry?
        var policies: GatewayPolicyAssembly?
        var roomCoreAuthorities: [String: GatewaySingleRoomCoreAuthority] = [:]
        var resourceStorage: ResourceStorageAssembly?
        var clusterPresenceRegistration: ClusterPresenceNodeRegistration?
        do {
            // 1. 准备数据库拓扑、认证/限流、投影和房间归属资源，供后续装配阶段共享；
            // 此时尚未启动房间 Actor，也未绑定任何监听端口。
            let prepared = try await GatewayPreparedAssembly.build(
                configuration: configuration,
                actorConfiguration: actorConfiguration,
                resources: resources,
                app: app,
                logger: logger
            )
            durableOwnerResourcesByShard = prepared.roomOwners.hostedByShard.mapValues(\.resources)
            preparedConnectionRegistry = prepared.frontdoor.connectionRegistry
            databaseTopology = prepared.topology
            let deployment = PostgresPolicyDeploymentPlacementStore(database: prepared.topology.roomIdentityControlDatabase)
            guard let placement = actorConfiguration.policyPlacement else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            let policyPlacement = try PolicyOwnerPlacement(placement)
            if actorConfiguration.isSingleCoreIngress {
                try await deployment.verifyExisting(policyPlacement)
            } else {
                try await deployment.require(policyPlacement)
            }
            policies = try GatewayPolicyAssembly.build(configuration: configuration, prepared: prepared, logger: logger)
            if let policies {
                durableOwnerResourcesByShard = policies.resourcesByShard
            }

            var actorFactories: [String: RoomServerActivationFactory] = [:]
            if actorConfiguration.hostIdentity != nil {
                guard !durableOwnerResourcesByShard.isEmpty else { throw RoomActorApplicationError.invalidRole }
                for shardID in durableOwnerResourcesByShard.keys.sorted() {
                    guard let resourcesForShard = durableOwnerResourcesByShard[shardID] else {
                        throw RoomActorApplicationError.invalidRole
                    }
                    actorFactories[shardID] = try RoomServerActivationFactory(
                        shardID: shardID,
                        resources: resourcesForShard,
                        safetyActorUserID: configuration.contentReviewSafetyActorUserID
                    )
                }
            }
            let nodeID = configuration.gatewayNodeID
            let serviceQualification = try ActorServiceQualification(localNodeID: nodeID)
            var shardQualifications: [String: ActorServiceQualification] = [:]
            let allowedOwners = actorConfiguration.allowedRealtimeOwnerNodeIDs
            guard !allowedOwners.isEmpty,
                  allowedOwners.contains(nodeID) == (actorConfiguration.hostIdentity != nil),
                  actorConfiguration.realtimePeers.contains(where: {
                      $0.nodeID == nodeID && $0.serviceID == actorConfiguration.signer.serviceID.rawValue
                  }) else {
                throw RoomActorApplicationError.invalidRole
            }
            if let identity = actorConfiguration.hostIdentity {
                let hostedShards = actorConfiguration.allowedShards.sorted()
                let primaryHostedCount = hostedShards.filter {
                    configuration.fixedStorage.roomsByID[$0]?.databaseURL == configuration.databaseURL
                }.count
                if primaryHostedCount > 0 {
                    guard configuration.databasePolicy.maximumTotalConnections - configuration.databaseAllocatedConnectionLimit >= 2 * primaryHostedCount else {
                        throw GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MAX_TOTAL_CONNECTIONS")
                    }
                }
                for shardID in hostedShards {
                    guard let shardStorage = configuration.fixedStorage.roomsByID[shardID] else {
                        throw RoomActorApplicationError.invalidRole
                    }
                    let shardUnixSocket: String?
                    if shardStorage.databaseURL == configuration.databaseURL {
                        shardUnixSocket = configuration.databasePoolUnixSocket
                    } else {
                        shardUnixSocket = configuration.messageWriteUnixSockets[shardStorage.databaseURL]
                    }
                    let shardQualification = hostedShards.count == 1
                        ? serviceQualification
                        : try ActorServiceQualification(localNodeID: nodeID)
                    shardQualifications[shardID] = shardQualification
                    roomCoreAuthorities[shardID] = try await GatewaySingleRoomCoreAuthority.acquire(
                        url: shardStorage.databaseURL,
                        roomShardID: shardID,
                        identity: identity,
                        eventLoop: resources.resources(for: .foreground).eventLoopGroup.next(),
                        policy: configuration.databasePolicy,
                        unixSocketPath: shardUnixSocket,
                        qualification: shardQualification,
                        logger: logger
                    )
                }
                for roomCDC in prepared.ownerMaintenance?.roomCDCWorkers ?? [] {
                    try await roomCDC.verify()
                }
            }
            let localForwards: [String: ActorForwardPairDomainExecutor]?
            if let policies {
                localForwards = policies.forwardExecutorsByShard
            } else if !prepared.roomOwners.hostedByShard.isEmpty {
                localForwards = prepared.roomOwners.hostedByShard.mapValues(\.forwardPair)
            } else {
                localForwards = nil
            }
            let roomShardRouter = prepared.projection.roomShardRouter
            let actors = try await RoomActorApplication.start(
                configuration: prepared.roomOwners.actorConfiguration,
                factories: actorFactories.isEmpty ? nil : actorFactories,
                qualification: serviceQualification,
                shardQualifications: shardQualifications.isEmpty ? nil : shardQualifications,
                policyServices: policies?.hosted,
                shardEpochs: roomCoreAuthorities.isEmpty ? nil : roomCoreAuthorities.mapValues(\.epoch),
                recoveryAdmission: prepared.frontdoor.databaseWorkAdmission,
                localForwardExecutors: localForwards,
                ownerRouter: roomShardRouter,
                roomShardResolver: { try await roomShardRouter.shardID(for: $0) }
            )
            // 从这里开始，后续任何抛错都必须先排空已启动的房间 Actor。
            roomActorApplication = actors
            try await policies?.startMaintenance()
            await actors.qualificationDidChange()
            if let resourceConfiguration {
                let backends = try ResourceBackendConfiguration(environment: ProcessRuntimeEnvironment(),
                    defaultDirectory: resourceConfiguration.rootDirectory)
                resourceStorage = try await ResourceStorageAssembly.build(configuration: backends,
                    environment: ProcessRuntimeEnvironment())
            }
            if let resourceConfiguration, let resourceStorage {
                // Use the configured delivery handle. With workload isolation
                // enabled, optional SQL does not use foreground connections.
                let delivery = try await GatewayAuthorPresentationAssembly.delivery(
                    configuration: resourceConfiguration, storage: resourceStorage, controlDatabase: prepared.topology.deliveryDatabase)
                let authors = try await GatewayAuthorPresentationAssembly.build(controlDatabase: prepared.topology.deliveryDatabase,
                    actors: actors, delivery: delivery)
                authorPresentations = authors
                let diagnostics = prepared.roomOwners.hosted?.resources.profileReadDiagnostics
                VaporMetricsRoutes.registerAuthorPresentations(on: app, runtime: authors, roomReads: {
                    diagnostics?.snapshot() ?? .init()
                })
                try await prepared.frontdoor.connectionRegistry.installAuthorPresentationIngress(authors.ingress)
            }
            // 3. 用 Actor 目录装配房间创建、查询与事件服务；指标只登记为 Vapor 路由，
            // 指标 HTTP 端口要等 runServices 进入 HTTPService.withRunning 才会绑定。
            let roomServices = try GatewayRoomServicesAssembly.build(
                configuration: configuration,
                prepared: prepared,
                actors: actors
            )
            try await prepared.frontdoor.connectionRegistry.installDeviceRoomProgressStore(
                PostgresDeviceRoomProgressStore(database: prepared.topology.deliveryDatabase), states: roomServices.roomQueries)
            // 4. 装配 Actor 前台唤醒通道，并把兴趣订阅、在线活动回调和提交后提示
            // 接入连接注册表与事件流；这里是适配器装配，不启动客户端 TLS 监听。
            let realtime = try await GatewayActorRealtimeRuntime.build(
                configuration: configuration,
                prepared: prepared,
                roomServices: roomServices,
                actors: actors,
                actorFactories: actorFactories
            )
            actorRealtime = realtime
            prepared.registerMetrics(on: app, actors: actors, actorRealtimeMetrics: actorRealtime)
            // 实时阶段就绪后记录其生命周期，供后续失败关闭。
            // 5. 装配房间恢复查询及账号房间变更服务，并把后者登记到连接注册表；
            // 认证响应写出后建立固定账号恢复纪元；房间变化通过持久化个人流补读。
            let recoveryDirectory = try GatewayRoomRecoveryDirectory.build(
                configuration: configuration, topology: prepared.topology
            )
            let latestVisible = try RoomLatestVisibleCommandService(reader: roomServices.roomQueries)
            let roomRecovery = RoomRecoveryCommandService(
                directory: recoveryDirectory,
                states: roomServices.roomQueries,
                latestVisible: latestVisible
            )
            let accountChanges = AccountRoomChangeService()
            accountRoomChangeService = accountChanges
            await prepared.frontdoor.connectionRegistry.configureAccountRoomChanges(accountChanges)
            // 6. 将房间、同步、社交和在线活动等命令接到统一处理器。
            let commands = try await GatewayCommandAssembly.build(
                configuration: configuration,
                prepared: prepared,
                roomServices: roomServices,
                roomRecovery: roomRecovery,
                actors: actors
            )
            clusterPresenceRegistration = commands.clusterPresenceRegistration
            // 7. 创建每条连接所需的会话工厂和 TLS 服务对象。构造期间加载 TLS 配置、
            // 创建 NIO 事件循环；公网端口直到 runServices 调用 server?.bind() 才绑定。
            // 纯 room-core 节点不暴露客户端 TLS 端口，仅通过内部 mTLS 集群端口服务 Gateway。
            let server: TLSGatewayServer?
            if configuration.nodeRole == .roomCore {
                server = nil
            } else {
                server = try GatewayTransportAssembly.build(
                    configuration: configuration,
                    prepared: prepared,
                    handler: commands.handler,
                    authors: authorPresentations
                )
            }
            constructedServer = server
            // 8. 在 TLS 接受连接前初始化本机设备撤销游标。
            // 新命名的副本尚无活动连接。客户端认证前先记录当前撤销水位，
            // 避免扩容时重扫只追加历史；已有游标则保留，以支持崩溃恢复。
            let deviceRevocationWorker = DeviceRevocationWorker(
                store: PostgresDeviceRevocationEventStore(database: prepared.topology.maintenanceDatabase),
                registry: prepared.frontdoor.connectionRegistry, nodeID: configuration.gatewayNodeID
            )
            try await deviceRevocationWorker.initializeForStartup()

            let durable: GatewayBackgroundWorkers.DurableWork?
            if let ownerMaintenance = prepared.ownerMaintenance {
                let maintenance = try GatewayMaintenanceAssembly.build(
                    configuration: configuration, prepared: prepared,
                    roomServices: roomServices, actors: actors
                )
                try await maintenance.revokedDeviceProjectionCleanupWorker.initializeForStartup()
                let forwardDelivery = try await GatewayForwardDeliveryAssembly.build(
                    configuration: configuration, resourceConfiguration: resourceConfiguration,
                    storageAssembly: resourceStorage, prepared: prepared, roomServices: roomServices, logger: logger
                )
                durable = GatewayBackgroundWorkers.assembleDurableWork(
                    configuration: configuration, prepared: prepared, ownerMaintenance: ownerMaintenance, realtime: realtime,
                    commands: commands, maintenance: maintenance, forwardDelivery: forwardDelivery
                )
            } else {
                durable = nil
            }
            let backgroundWorkers = GatewayBackgroundWorkers(
                configuration: configuration, logger: logger,
                syncWakeCoalescer: prepared.frontdoor.syncWakeCoalescer,
                deviceRevocationWorker: deviceRevocationWorker, durable: durable
            )
            return .init(
                server: server,
                actors: actors,
                actorConfiguration: prepared.roomOwners.actorConfiguration,
                connectionRegistry: prepared.frontdoor.connectionRegistry,
                backgroundWorkers: backgroundWorkers,
                accountRoomChangeService: accountChanges,
                actorRealtime: realtime,
                authorPresentations: authorPresentations,
                shutdownGrace: .milliseconds(configuration.shutdownGraceMilliseconds),
                durableOwnerResourcesByShard: durableOwnerResourcesByShard,
                policies: policies, roomCoreAuthorities: roomCoreAuthorities,
                databaseTopology: prepared.topology, resourceStorage: resourceStorage,
                clusterPresenceRegistration: clusterPresenceRegistration
            )
        } catch {
            if !roomCoreAuthorities.isEmpty, case RoomActorApplicationError.incompleteShutdown = error {
                logger.critical("Room Core startup drain incomplete; retaining writer generation")
                exit(EXIT_FAILURE)
            }
            logger.error("IM gateway composition failed; cleaning up", metadata:
                SafeLogMetadata.failure(error, stage: "gateway_composition"))
            await Self.drainAuthors(authorPresentations, timeout: .milliseconds(configuration.shutdownGraceMilliseconds), logger: logger)
            try? await constructedServer?.shutdown()
            await preparedConnectionRegistry?.shutdownRealtimeRecovery()
            clusterPresenceRegistration?.unregister()
            await Self.drainPolicies(policies, logger: logger)
            await Self.drainDurableOwners(durableOwnerResourcesByShard, logger: logger)
            if let actorRealtime {
                guard await actorRealtime.shutdown() else { exit(EXIT_FAILURE) }
            }
            if let roomActorApplication {
                await Self.drainActorsAfterFailure(roomActorApplication, logger: logger)
            }
            await accountRoomChangeService?.shutdown()
            await Self.drainRoomReads(durableOwnerResourcesByShard, logger: logger)
            await resourceStorage?.shutdown()
            if let databaseTopology { await Self.drainDatabaseLoans(databaseTopology, logger: logger) }
            await Self.releaseRoomCores(roomCoreAuthorities, logger: logger)
            throw error
        }
    }

    /// 在连接注册表解除依赖后，先排空实时 Runtime，再关闭账号覆盖。
    func shutdownAuxiliaryServices(logger: Logger) async {
        logger.notice("IM auxiliary shutdown stage started", metadata: ["stage": "registry"])
        let registryDrain = Task { [actorRealtime, connectionRegistry] in
            // Release coverage waiters with the transports still available
            // for cleanup RPCs that were already submitted.
            await actorRealtime.closeRecoveryAdmission()
            await connectionRegistry.shutdownRealtimeRecovery { component in
                logger.notice("IM registry component drained", metadata: ["component": .string(component)])
            }
            logger.notice("IM presence lease drain started")
            await connectionRegistry.finishLivePresenceRenewals()
        }
        guard await waitForTaskDrain([registryDrain], timeout: shutdownGrace) else {
            logger.critical("IM registry drain exceeded its shutdown deadline",
                metadata: SafeLogMetadata.drainTimeout(stage: "gateway_registry_shutdown"))
            exit(EXIT_FAILURE)
        }
        clusterPresenceRegistration?.unregister()
        logger.notice("IM auxiliary shutdown stage completed", metadata: ["stage": "registry"])
        logger.notice("IM auxiliary shutdown stage started", metadata: ["stage": "actor_realtime"])
        guard await actorRealtime.shutdown() else { exit(EXIT_FAILURE) }
        logger.notice("IM auxiliary shutdown stage completed", metadata: ["stage": "actor_realtime"])
        logger.notice("IM auxiliary shutdown stage started", metadata: ["stage": "account_coverage"])
        await accountRoomChangeService.shutdown()
        logger.notice("IM auxiliary shutdown stage completed", metadata: ["stage": "account_coverage"])
        await Self.drainPolicies(policies, logger: logger)
        logger.notice("IM auxiliary shutdown stage started", metadata: ["stage": "durable_owners"])
        await Self.drainDurableOwners(durableOwnerResourcesByShard, logger: logger)
        logger.notice("IM auxiliary shutdown stage completed", metadata: ["stage": "durable_owners"])
    }

    /// 完整装配之后的运行失败由 `GatewayRuntime` 调用：先排空作者资料和实时辅助服务，再关闭 Actor。
    func shutdownAfterFailure(logger: Logger) async {
        await shutdownAuthorPresentations(logger: logger)
        await shutdownAuxiliaryServices(logger: logger)
        await Self.drainActorsAfterFailure(actors, logger: logger)
        await shutdownDatabaseLoans(logger: logger)
    }

    /// Close borrow admission only after workers, connections and actors have drained.
    func shutdownDatabaseLoans(logger: Logger) async {
        await resourceStorage?.shutdown()
        await Self.drainRoomReads(durableOwnerResourcesByShard, logger: logger)
        await Self.drainDatabaseLoans(databaseTopology, logger: logger)
        await Self.releaseRoomCores(roomCoreAuthorities, logger: logger)
    }

    private static func releaseRoomCores(_ authorities: [String: GatewaySingleRoomCoreAuthority], logger: Logger) async {
        for shardID in authorities.keys.sorted() {
            do {
                try await authorities[shardID]?.release()
            } catch {
                logger.critical("Room Core writer authority release failed", metadata:
                    SafeLogMetadata.failure(error, stage: "room_core_release"))
                exit(EXIT_FAILURE)
            }
        }
    }

    private static func drainPolicies(_ policies: GatewayPolicyAssembly?, logger: Logger) async {
        guard let policies else { return }
        let task = Task { await policies.shutdown() }
        guard await waitForTaskDrain([task], timeout: .seconds(60)) else {
            logger.critical("IM policy work remains owned after shutdown deadline",
                metadata: SafeLogMetadata.drainTimeout(stage: "gateway_policy_shutdown"))
            exit(EXIT_FAILURE)
        }
    }

    private static func drainRoomReads(_ resources: [String: RoomServerOwnerResources], logger: Logger) async {
        guard !resources.isEmpty else { return }
        let tasks = resources.keys.sorted().compactMap { shardID in
            resources[shardID].map { resource in Task { await resource.shutdownRoomReadQueries() } }
        }
        guard await waitForTaskDrain(tasks, timeout: .seconds(60)) else {
            logger.critical("IM room read SQL drain exceeded its shutdown deadline",
                metadata: SafeLogMetadata.drainTimeout(stage: "gateway_room_read_shutdown"))
            exit(EXIT_FAILURE)
        }
    }

    private static func drainDatabaseLoans(_ topology: GatewayDatabaseTopology, logger: Logger) async {
        let task = Task { await topology.shutdownLoans() }
        guard await waitForTaskDrain([task], timeout: .seconds(60)) else {
            logger.critical("IM database loans remain owned after shutdown deadline",
                metadata: SafeLogMetadata.drainTimeout(stage: "gateway_database_loan_shutdown"))
            exit(EXIT_FAILURE)
        }
    }

    func shutdownAuthorPresentations(logger: Logger) async {
        await Self.drainAuthors(authorPresentations, timeout: shutdownGrace, logger: logger)
    }

    private static func drainAuthors(_ authors: AuthorPresentationRuntime?, timeout: Duration, logger: Logger) async {
        guard let authors else { return }
        let task = Task { await authors.close() }
        guard await waitForTaskDrain([task], timeout: timeout) else {
            // A provider/SQL operation can ignore cancellation. Do not tear
            // down its database or socket event loops while it is still alive.
            logger.critical("IM author presentation drain exceeded its shutdown deadline",
                metadata: SafeLogMetadata.drainTimeout(stage: "gateway_author_shutdown"))
            exit(EXIT_FAILURE)
        }
    }

    private static func drainDurableOwners(_ resources: [String: RoomServerOwnerResources], logger: Logger?) async {
        guard !resources.isEmpty else { return }
        for shardID in resources.keys.sorted() {
            await resources[shardID]?.shutdownRoomSubscriptionDelivery()
        }
        let tasks = resources.keys.sorted().compactMap { shardID in
            resources[shardID].map { resource in Task { await resource.shutdownDurableSendOperations() } }
        }
        guard await waitForTaskDrain(tasks, timeout: .seconds(60)) else {
            logger?.critical("IM durable owner SQL drain exceeded its shutdown deadline",
                metadata: SafeLogMetadata.drainTimeout(stage: "gateway_durable_owner_shutdown"))
            exit(EXIT_FAILURE)
        }
    }

    /// 排空失败后不继续释放下层资源；活动 Actor 仍可能持有数据库工作。
    private static func drainActorsAfterFailure(
        _ actors: RoomActorApplication, logger: Logger
    ) async {
        do {
            guard try await actors.stop(deadline: .now + .seconds(60)) else {
                logger.critical("IM room actor failure drain exceeded its deadline",
                    metadata: SafeLogMetadata.drainTimeout(stage: "gateway_actor_failure_drain"))
                exit(EXIT_FAILURE)
            }
        } catch {
            logger.critical("IM room actor failure drain failed", metadata:
                SafeLogMetadata.failure(error, stage: "gateway_actor_failure_drain"))
            exit(EXIT_FAILURE)
        }
    }
}
