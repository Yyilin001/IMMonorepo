import Foundation
import IMCore
import IMServerApplication
import IMServerContracts
import FluentKit
import IMActorCluster
import IMActorContracts
import IMActorRuntime
import IMServer
import IMServerInfrastructure

public enum RoomActorApplicationError: Error, Sendable {
    case invalidRole
    case incompleteShutdown
}

/// Policy hosting binds room construction and mutation endpoints as one configuration.
public struct PolicyHostedServices: Sendable {
    package var clientBinding: PolicyClusterClientBinding? = nil
    package var forwardPairs: RoomForwardPairService? = nil
    public let placement: PolicyOwnerPlacementConfiguration
    public let ownership: any PolicyOwnershipServing
    public let mutations: any PolicyMutationServing
    public init(placement: PolicyOwnerPlacementConfiguration, ownership: any PolicyOwnershipServing,
        mutations: any PolicyMutationServing) {
        self.placement = placement; self.ownership = ownership; self.mutations = mutations
    }
    package func bindingClient(_ binding: PolicyClusterClientBinding) -> Self {
        var copy = self; copy.clientBinding = binding; return copy
    }
    package func servingForwardPairs(_ service: RoomForwardPairService) -> Self {
        var copy = self; copy.forwardPairs = service; return copy
    }
}

/// 固定 Room Core 和远端调用方共用的启动与停机入口。
/// 领域服务通过 commands 按业务房间 ID 调用，房间激活只在 Core 内执行。
public actor RoomActorApplication: RoomRuntimeMetricsReading {
    public nonisolated let callerIncarnation: UUID
    public nonisolated let commands: RoomCoreCommands
    private nonisolated let coreID: ActorHostID
    public nonisolated let configuration: RoomRuntimeConfiguration
    public nonisolated let serviceQualification: ActorServiceQualification?
    public nonisolated let realtimeDiscoveryPeers: [RealtimeShardDiscoveryPeer]
    private let policyPlacement: PolicyOwnerPlacement?
    private let forwardPairs: RoomForwardPairService?
    private let client: RoomClusterClient
    private let trust: ActorTrustStore
    private let node: Node
    private var creatingRealtimeTransport = false
    private let qualificationChanged: @Sendable () async -> Void
    private let metrics: @Sendable () async -> RoomRuntimeMetricsSnapshot

    private enum Node: Sendable {
        case host(RoomClusterNode)
        case caller(RoomClusterClientNode)
    }

    private init(policyPlacement: PolicyOwnerPlacement?, forwardPairs: RoomForwardPairService?, client: RoomClusterClient, trust: ActorTrustStore, callerIncarnation: UUID, commands: RoomCoreCommands, coreID: ActorHostID,
                 configuration: RoomRuntimeConfiguration, node: Node,
                 qualificationChanged: @escaping @Sendable () async -> Void,
                 serviceQualification: ActorServiceQualification?,
                 realtimeDiscoveryPeers: [RealtimeShardDiscoveryPeer],
                 metrics: @escaping @Sendable () async -> RoomRuntimeMetricsSnapshot) {
        self.policyPlacement = policyPlacement
        self.forwardPairs = forwardPairs
        self.client = client
        self.trust = trust
        self.callerIncarnation = callerIncarnation
        self.commands = commands
        self.coreID = coreID
        self.configuration = configuration
        self.node = node
        self.qualificationChanged = qualificationChanged
        self.serviceQualification = serviceQualification
        self.realtimeDiscoveryPeers = realtimeDiscoveryPeers
        self.metrics = metrics
    }

    package func probePolicyOwners(deadline: ContinuousClock.Instant) async throws -> AdminPolicyObservation {
        guard let policyPlacement else { throw RoomActorApplicationError.invalidRole }
        var closed = false, owners = 0, operations = 0
        for target in policyPlacement.configuration.owners {
            let host = try client.resolvePolicyHost(hostID: .init(uuid: target.hostID), endpoint: target.endpoint)
            let pressure = try await client.policyPressure(endpoint: target.endpoint, on: host, deadline: deadline)
            let (totalOwners, ownerOverflow) = owners.addingReportingOverflow(pressure.owners)
            let (totalOperations, operationOverflow) = operations.addingReportingOverflow(pressure.inFlight)
            guard !ownerOverflow, !operationOverflow else { throw RoomActorApplicationError.invalidRole }
            owners = totalOwners; operations = totalOperations; closed = closed || pressure.closed
        }
        return .init(closed: closed, owners: owners, inFlight: operations)
    }

    package func isCoreReachable() -> Bool {
        client.routingSnapshot().healthyHostIDs().count == 1
    }

    package func policyMutationExecutor() throws -> PostgresRemotePolicyMutations {
        guard let policyPlacement else { throw RoomActorApplicationError.invalidRole }
        let routes = PostgresPolicyDeploymentRoutes(placement: policyPlacement, client: client)
        return .init(client: client, resolve: { try await routes.resolveScope($0) })
    }

    package func forwardPair(_ pair: ActorForwardPairWire,
        deadline: ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire {
        return try await client.forwardPair(pair, core: coreID, deadline: deadline)
    }

    /// Forward authenticated qualification changes without consulting membership
    /// or adding per-room database reads.
    public func qualificationDidChange() async {
        await qualificationChanged()
    }

    public static func start(configuration: RoomActorApplicationConfiguration,
                             factory: RoomServerActivationFactory? = nil,
                             qualification: ActorServiceQualification? = nil,
                             policyServices: PolicyHostedServices? = nil,
                             singleCoreEpoch: UInt64? = nil,
                             recoveryAdmission: DatabaseWorkAdmissionController? = nil,
                             localForwardExecutor: ActorForwardPairDomainExecutor? = nil) async throws -> RoomActorApplication {
        if let services = policyServices {
            guard configuration.hostIdentity != nil, configuration.policyPlacement == services.placement,
                  factory != nil else { throw RoomActorApplicationError.invalidRole }
        } else if configuration.hostIdentity != nil, configuration.policyPlacement != nil {
            throw RoomActorApplicationError.invalidRole
        }
        let policyPlacement = try configuration.policyPlacement.map(PolicyOwnerPlacement.init)
        guard let core = configuration.discovery.peers.first else {
            throw RoomActorApplicationError.invalidRole
        }
        let roomDiscovery = configuration.discovery
        let client: RoomClusterClient
        let node: Node
        let runtimeHost: RoomActivationHost<RoomRequest, RoomResponse>?
        let runtimeBudget: RoomCommandBudget?
        let pairService: RoomForwardPairService?
        if let identity = configuration.hostIdentity {
            guard let factory, let qualification, configuration.allowedShards == [factory.shardID] else {
                throw RoomActorApplicationError.invalidRole
            }
            let database = factory.database, shardID = factory.shardID
            let ownerRouter = PostgresRoomShardRouter(database: database)
            pairService = policyServices?.forwardPairs ?? localForwardExecutor.map { RoomForwardPairService(shardID: shardID, executor: $0) }
            let runtime = configuration.runtime
            let budget = RoomCommandBudget(configuration: runtime)
            guard let singleCoreEpoch else { throw RoomActorApplicationError.invalidRole }
            let roomPlacement = SingleRoomCorePlacement(
                authority: try .init(host: identity, epoch: singleCoreEpoch),
                allowedShards: configuration.allowedShards, qualification: qualification)
            let host = RoomActivationHost<RoomRequest, RoomResponse>(identity: identity,
                placement: roomPlacement, configuration: runtime, budget: budget,
                classify: { $0.turnSchedulingClass }, factory: factory.runtimeFactory(), qualification: qualification)
            let addressing = RoomCoreAddressing(host: host, owners: RoomServerOwnerResolver(router: ownerRouter), limits: runtime) { request, owner, deadline in
                guard owner.shardID == shardID else { throw RoomCallFailure.notAccepted(.unavailable) }
                if let recoveryAdmission {
                    switch await recoveryAdmission.acquire(.interactiveRead, callerDeadline: deadline) {
                    case .admitted: break
                    case .cancelled: throw RoomCallFailure.notAccepted(.cancelled)
                    case .rejected(.timeout): throw RoomCallFailure.notAccepted(.deadlineExceeded)
                    case .rejected(.queueFull): throw RoomCallFailure.notAccepted(.overloaded)
                    }
                }
                do {
                    try Task.checkCancellation()
                    let result = try await RoomSQLDeadline.withDeadline(deadline) {
                        try await PostgresMessageSendOperationStore.queryRecovery(request, database: database)
                    }
                    await recoveryAdmission?.release(.interactiveRead)
                    return result
                } catch {
                    await recoveryAdmission?.release(.interactiveRead)
                    throw error
                }
            }
            runtimeHost = host
            runtimeBudget = budget
            let hostNode = RoomClusterNode(configuration: try .init(name: configuration.name,
                host: configuration.address, port: configuration.port, tls: configuration.tls,
                threadPoolSize: configuration.threadPoolSize, allowedShards: configuration.allowedShards,
                serviceShardAccess: configuration.serviceShardAccess, maximumSendWindowRequests: configuration.maximumSendWindowRequests,
                maximumSendWindowBytes: configuration.maximumSendWindowBytes), identity: identity, host: host,
                addressing: addressing, signer: configuration.signer, trust: configuration.trust,
                authenticationLimits: configuration.authentication, runtimeConfiguration: runtime,
                policyOwnership: policyServices?.ownership, policyMutations: policyServices?.mutations,
                forwardPairs: pairService)
            do {
                let descriptor = try await hostNode.start()
                client = try await hostNode.makeClient(signer: configuration.signer,
                    trust: configuration.trust, limits: configuration.authentication)
                try await client.installDiscovered(descriptor)
                try await policyServices?.clientBinding?.bind(client, qualified: { await hostNode.readiness() })
                if let pairService {
                    try await pairService.bind(RoomReservationCoordinator(operations: addressing.reservations(authorizedShards: configuration.allowedShards),
                        configuration: runtime))
                }
                node = .host(hostNode)
            } catch {
                let startupError = error
                let drained: RoomActivationDrainResult
                do {
                    drained = try await hostNode.stop(deadline: .now + runtime.drainTimeout.duration)
                    guard drained.completed else {
                        throw RoomActorApplicationError.incompleteShutdown
                    }
                } catch { throw RoomActorApplicationError.incompleteShutdown }
                throw startupError
            }
        } else {
            runtimeHost = nil
            runtimeBudget = nil
            pairService = nil
            guard factory == nil, localForwardExecutor == nil else { throw RoomActorApplicationError.invalidRole }
            let caller = RoomClusterClientNode(configuration: try .init(name: configuration.name,
                host: configuration.address, port: configuration.port, tls: configuration.tls,
                threadPoolSize: configuration.threadPoolSize), signer: configuration.signer,
                trust: configuration.trust, authenticationLimits: configuration.authentication,
                runtimeConfiguration: configuration.runtime)
            do {
                client = try await caller.start(discovery: roomDiscovery)
                node = .caller(caller)
            } catch {
                let startupError = error
                let stopped: Bool
                do {
                    stopped = try await caller.stop(deadline: .now + configuration.runtime.drainTimeout.duration)
                } catch {
                    throw RoomActorApplicationError.incompleteShutdown
                }
                guard stopped else { throw RoomActorApplicationError.incompleteShutdown }
                throw startupError
            }
        }
        let application = RoomActorApplication(policyPlacement: policyPlacement, forwardPairs: pairService, client: client, trust: configuration.trust, callerIncarnation: client.callerIncarnation, commands: client.commands(core: core.hostID), coreID: core.hostID,
                     configuration: configuration.runtime, node: node, qualificationChanged: { await runtimeHost?.qualificationDidChange() },
                     serviceQualification: qualification, realtimeDiscoveryPeers: configuration.realtimePeers,
                     metrics: {
                         return await .init(host: runtimeHost?.snapshot(), commands: runtimeBudget?.snapshot(),
                             transportCalls: client.callMetricsSnapshot())
                     })
        return application
    }

    public nonisolated func subscriptionPublisher() throws -> (host: ActorHostIdentity, serviceID: String) {
        let host = try client.fixedCore(coreID)
        let service = try trust.configuredHostServiceID(for: coreID, requiring: [.realtimePublish])
        return (host, service.rawValue)
    }

    public nonisolated func subscription(_ command: RoomSubscriptionCommand, deadline: ContinuousClock.Instant) async throws -> RoomSubscriptionResult {
        let response = try await commands.call(.roomSubscription(command), principal: .user(command.actorUserID), deadline: deadline)
        guard case .roomSubscription(let result) = response else { throw RoomCallFailure.outcomeUnknown }
        return result
    }

    /// Creates a callback endpoint without granting the process room-host authority.
    public func makeRealtimeShardTransport(identity: GatewayRealtimeIdentity,
        serving: any RealtimeShardServing,
        serviceOwnerAccess: [ActorServiceID: Set<String>],
        discoveryPeers: [RealtimeShardDiscoveryPeer],
        limits: RealtimeTransportLimits = .init(),
        serviceQualification: ActorServiceQualification,
        fixedOwnerNodeID: String) async throws -> RealtimeShardTransportHandle {
        guard !creatingRealtimeTransport else { throw RoomActorApplicationError.invalidRole }
        creatingRealtimeTransport = true
        defer { creatingRealtimeTransport = false }
        let handle: RealtimeShardTransportHandle
        switch node {
        case .host(let host):
            handle = try await host.makeRealtimeShardTransport(identity: identity, serving: serving,
                serviceOwnerAccess: serviceOwnerAccess, discoveryPeers: discoveryPeers, limits: limits,
                serviceQualification: serviceQualification, fixedOwnerNodeID: fixedOwnerNodeID)
        case .caller(let caller):
            handle = try await caller.makeRealtimeShardTransport(identity: identity, serving: serving,
                serviceOwnerAccess: serviceOwnerAccess, discoveryPeers: discoveryPeers, limits: limits,
                serviceQualification: serviceQualification, fixedOwnerNodeID: fixedOwnerNodeID)
        }
        return handle
    }

    public func makeRealtimeTransport(identity: GatewayRealtimeIdentity,
                                      ingress: any RealtimeIngress,
                                      serviceOwnerAccess: [ActorServiceID: Set<String>],
                                      limits: RealtimeTransportLimits = .init(),
                                      journalProjectionHandler: (any RealtimeJournalProjectionHandler)? = nil) async throws -> RealtimeTransportHandle {
        let handle: RealtimeTransportHandle
        switch node {
        case .host(let host):
            handle = try await host.makeRealtimeTransport(identity: identity, ingress: ingress,
                serviceOwnerAccess: serviceOwnerAccess, limits: limits)
        case .caller(let caller):
            handle = try await caller.makeRealtimeTransport(identity: identity, ingress: ingress,
                serviceOwnerAccess: serviceOwnerAccess, limits: limits)
        }
        if let journalProjectionHandler { try await handle.configureJournalProjection(journalProjectionHandler) }
        return handle
    }

    public func roomRuntimeMetricsSnapshot() async -> RoomRuntimeMetricsSnapshot {
        await metrics()
    }

    public func roomAuthorityInvalidations() async -> AsyncStream<Void> {
        switch node {
        case .host(let host): return await host.roomAuthorityInvalidations()
        case .caller: return AsyncStream { $0.finish() }
        }
    }

    public func readiness() async -> Bool {
        return switch node {
        case .host(let host): await host.readiness()
        case .caller(let caller): await caller.readiness()
        }
    }

    /// 返回 false 表示共享数据库和传输资源仍须保持存活。
    /// 实际操作结束后，调用方可用更晚的期限重试。
    public func stop(deadline: ContinuousClock.Instant) async throws -> Bool {
        let nodeStopped: Bool
        do {
            switch node {
            case .host(let host):
                let result = try await host.stop(deadline: deadline)
                nodeStopped = result.completed
            case .caller(let caller): nodeStopped = try await caller.stop(deadline: deadline)
            }
        }
        guard nodeStopped else { return false }
        await forwardPairs?.close()
        return true
    }
}
