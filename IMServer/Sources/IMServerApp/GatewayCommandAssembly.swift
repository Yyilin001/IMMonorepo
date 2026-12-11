import IMServerApplication
import IMServerContracts
import Foundation
import IMActorApplication
import IMServer
import IMServerInfrastructure
import IMServerGateway

/// 装配登录后命令处理器及可选内容审核 Worker。
/// 账号房间变更服务由组合根先登记，避免此阶段抛错时遗漏关闭。
struct GatewayCommandAssembly {
    let handler: GatewayDomainCommandHandler
    let contentReviewWorker: ContentReviewWorker?
    let clusterPresenceRegistration: ClusterPresenceNodeRegistration?

    /// 把房间、社交、同步与在线活动服务接入统一命令处理器。
    /// 此阶段还将在线状态能力接入连接注册表；错误由组合根回滚 Actor 与辅助服务。
    static func build(
        configuration: GatewayRuntimeConfiguration,
        prepared: GatewayPreparedAssembly,
        roomServices: GatewayRoomServicesAssembly,
        roomRecovery: RoomRecoveryCommandService,
        actors: RoomActorApplication
    ) async throws -> Self {
        let topology = prepared.topology
        let projection = prepared.projection
        let frontdoor = prepared.frontdoor
        // 仅配置了审核模式和安全执行身份时才创建审核 Worker。
        let contentReviewWorker: ContentReviewWorker?
        if prepared.ownerMaintenance != nil, configuration.contentReviewMode == .enabled,
           configuration.contentReviewSafetyActorUserID != nil {
            let reviewer = ConfiguredContentReviewer(
                violatingTerms: configuration.contentReviewViolationTerms,
                reviewTerms: configuration.contentReviewEscalationTerms
            )
            let trustedModeration = RoomContentReviewSafetyApplicator(callTimeout: roomServices.callTimeout.duration) {
                request, deadline in
                try await actors.commands.call(request, principal: .service, deadline: deadline)
            }
            contentReviewWorker = try ContentReviewWorker(
                store: PostgresContentReviewStore(database: topology.maintenanceDatabase),
                reviewer: reviewer, moderation: trustedModeration, retryPolicy: configuration.durableRetryPolicy)
        } else {
            contentReviewWorker = nil
        }
        let conversationCapabilities = roomServices.roomActorServices.administration
        let isMultiGateway = Set(prepared.roomOwners.actorConfiguration.realtimePeers.map(\.nodeID)).count > 1
        let crossGatewayPresenceBridge: ClusterPresenceExpiryBridge? = isMultiGateway
            ? ClusterPresenceExpiryBridge(localNodeID: configuration.gatewayNodeID)
            : nil
        let liveActivityStore = try PostgresLiveActivityStore(
            database: topology.database,
            crossGatewayPresenceQuery: crossGatewayPresenceBridge
        )
        let clusterPresenceRegistration: ClusterPresenceNodeRegistration?
        if isMultiGateway {
            clusterPresenceRegistration = ClusterPresencePeerRegistry.shared.registerLocalStore(
                nodeID: configuration.gatewayNodeID,
                store: liveActivityStore.presenceLeases
            )
            await frontdoor.connectionRegistry.configureCrossGatewayPresenceChecker { userID, now in
                try await liveActivityStore.hasRemoteVisiblePresence(for: userID, now: now)
            }
        } else {
            clusterPresenceRegistration = nil
        }
        let liveActivity = LiveActivityService(store: liveActivityStore)
        await frontdoor.connectionRegistry.configureLivePresenceLeases(liveActivityStore)
        await frontdoor.connectionRegistry.configurePresenceReader(liveActivityStore)
        await frontdoor.connectionRegistry.configureLiveActivityObservationAuthorizer(liveActivity)
        let handler = GatewayDomainCommandHandler(
            roomActors: roomServices.roomActorServices,
            messageLimits: configuration.messageLimits,
            liveActivity: liveActivity,
            roomRecovery: roomRecovery,
            accountChanges: frontdoor.connectionRegistry,
            conversationCapabilities: conversationCapabilities,
            sync: .init(store: RoutedSyncStore(
                registry: topology.syncUserShardStorage, router: projection.userShardRouter,
                capabilityProfile: configuration.capabilityProfile,
                // 为 envelope、不透明令牌、回执、代次、能力配置及 protobuf
                // 长度前缀预留有界空间；记录本身的大小按实际值精确计算。
                maximumEncodedRecordsBytes: max(
                    1,
                    configuration.frameLimits.maximumPayloadBytes - 4_096
                )
            )),
            telemetry: frontdoor.telemetry,
            databaseWorkAdmission: frontdoor.databaseWorkAdmission,
            databaseFailureIsTransient: postgresGatewayFailureIsTransient,
            maximumGroupEventPagePayloadBytes: max(
                1,
                configuration.frameLimits.maximumPayloadBytes - 4_096
            )
        )
        return .init(
            handler: handler,
            contentReviewWorker: contentReviewWorker,
            clusterPresenceRegistration: clusterPresenceRegistration
        )
    }
}
