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
    package var forwardPairsByShard: [String: RoomForwardPairService] = [:]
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
        var copy = self; copy.forwardPairs = service; copy.forwardPairsByShard = [:]; return copy
    }
    package func servingForwardPairs(_ servicesByShard: [String: RoomForwardPairService]) -> Self {
        var copy = self; copy.forwardPairs = nil; copy.forwardPairsByShard = servicesByShard; return copy
    }
}

private struct MultiShardRoomForwardPairService: RoomForwardPairServing {
    let servicesByShard: [String: RoomForwardPairService]

    func bind(_ coordinator: RoomReservationCoordinator) async throws {
        for shardID in servicesByShard.keys.sorted() {
            guard let service = servicesByShard[shardID] else { continue }
            try await service.bind(coordinator)
        }
    }

    func close() async {
        for service in servicesByShard.values {
            await service.close()
        }
    }

    func forwardPair(
        _ pair: ActorForwardPairWire,
        token: RoomActivationToken,
        deadline: ContinuousClock.Instant
    ) async throws -> ActorForwardMessageResultWire {
        guard let service = servicesByShard[token.owner.shardID] else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        return try await service.forwardPair(pair, token: token, deadline: deadline)
    }
}

/// 固定 Room Core 集群和远端调用方共用的启动与停机入口。
/// 领域服务通过 commands 按业务房间 ID 调用，房间激活只在归属 Core 内执行。
public actor RoomActorApplication: RoomRuntimeMetricsReading {
    public nonisolated let callerIncarnation: UUID
    public nonisolated let commands: RoomCoreCommands
    private nonisolated let singleCoreHostID: ActorHostID?
    private nonisolated let expectedCoreHostIDs: Set<ActorHostID>
    private nonisolated let peerHostByShardID: [String: ActorHostID]
    private nonisolated let shardResolver: (@Sendable (RoomID) async throws -> String)?
    public nonisolated let configuration: RoomRuntimeConfiguration
    public nonisolated let serviceQualification: ActorServiceQualification?
    public nonisolated let realtimeDiscoveryPeers: [RealtimeShardDiscoveryPeer]
    private let policyPlacement: PolicyOwnerPlacement?
    private let forwardPairsCleanup: (@Sendable () async -> Void)?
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

    private init(
        policyPlacement: PolicyOwnerPlacement?,
        forwardPairsCleanup: (@Sendable () async -> Void)?,
        client: RoomClusterClient,
        trust: ActorTrustStore,
        callerIncarnation: UUID,
        commands: RoomCoreCommands,
        singleCoreHostID: ActorHostID?,
        expectedCoreHostIDs: Set<ActorHostID>,
        peerHostByShardID: [String: ActorHostID],
        shardResolver: (@Sendable (RoomID) async throws -> String)?,
        configuration: RoomRuntimeConfiguration,
        node: Node,
        qualificationChanged: @escaping @Sendable () async -> Void,
        serviceQualification: ActorServiceQualification?,
        realtimeDiscoveryPeers: [RealtimeShardDiscoveryPeer],
        metrics: @escaping @Sendable () async -> RoomRuntimeMetricsSnapshot
    ) {
        self.policyPlacement = policyPlacement
        self.forwardPairsCleanup = forwardPairsCleanup
        self.client = client
        self.trust = trust
        self.callerIncarnation = callerIncarnation
        self.commands = commands
        self.singleCoreHostID = singleCoreHostID
        self.expectedCoreHostIDs = expectedCoreHostIDs
        self.peerHostByShardID = peerHostByShardID
        self.shardResolver = shardResolver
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
        guard !expectedCoreHostIDs.isEmpty else { return false }
        let healthy = client.routingSnapshot().healthyHostIDs()
        return expectedCoreHostIDs.isSubset(of: healthy)
    }

    package func policyMutationExecutor() throws -> PostgresRemotePolicyMutations {
        guard let policyPlacement else { throw RoomActorApplicationError.invalidRole }
        let routes = PostgresPolicyDeploymentRoutes(placement: policyPlacement, client: client)
        return .init(client: client, resolve: { try routes.resolveScope($0) })
    }

    package func forwardPair(_ pair: ActorForwardPairWire,
        deadline: ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire {
        if let singleCoreHostID {
            return try await client.forwardPair(pair, core: singleCoreHostID, deadline: deadline)
        }
        let target = try await resolveShardAndHost(for: pair.targetRoomID, deadline: deadline)
        return try await client.forwardPair(pair, core: target.hostID, shardID: target.shardID, deadline: deadline)
    }

    /// Forward authenticated qualification changes without consulting membership
    /// or adding per-room database reads.
    public func qualificationDidChange() async {
        await qualificationChanged()
    }

    public static func start(
        configuration: RoomActorApplicationConfiguration,
        factory: RoomServerActivationFactory? = nil,
        factories: [String: RoomServerActivationFactory]? = nil,
        qualification: ActorServiceQualification? = nil,
        shardQualifications: [String: ActorServiceQualification]? = nil,
        policyServices: PolicyHostedServices? = nil,
        singleCoreEpoch: UInt64? = nil,
        shardEpochs: [String: UInt64]? = nil,
        recoveryAdmission: DatabaseWorkAdmissionController? = nil,
        localForwardExecutor: ActorForwardPairDomainExecutor? = nil,
        localForwardExecutors: [String: ActorForwardPairDomainExecutor]? = nil,
        ownerRouter: PostgresRoomShardRouter? = nil,
        roomShardResolver: (@Sendable (RoomID) async throws -> String)? = nil
    ) async throws -> RoomActorApplication {
        guard !(factory != nil && factories != nil),
              !(singleCoreEpoch != nil && shardEpochs != nil),
              !(localForwardExecutor != nil && localForwardExecutors != nil)
        else {
            throw RoomActorApplicationError.invalidRole
        }

        let resolvedFactories: [String: RoomServerActivationFactory]?
        if let factories {
            guard !factories.isEmpty, factories.allSatisfy({ $0.key == $0.value.shardID }) else {
                throw RoomActorApplicationError.invalidRole
            }
            resolvedFactories = factories
        } else if let factory {
            resolvedFactories = [factory.shardID: factory]
        } else {
            resolvedFactories = nil
        }

        let resolvedShardEpochs: [String: UInt64]?
        if let shardEpochs {
            resolvedShardEpochs = shardEpochs
        } else if let singleCoreEpoch {
            guard let resolvedFactories, resolvedFactories.count == 1, let onlyShard = resolvedFactories.keys.first else {
                throw RoomActorApplicationError.invalidRole
            }
            resolvedShardEpochs = [onlyShard: singleCoreEpoch]
        } else {
            resolvedShardEpochs = nil
        }

        if let services = policyServices {
            guard configuration.hostIdentity != nil, configuration.policyPlacement == services.placement,
                  resolvedFactories != nil else { throw RoomActorApplicationError.invalidRole }
        } else if configuration.hostIdentity != nil, configuration.policyPlacement != nil {
            throw RoomActorApplicationError.invalidRole
        }
        let policyPlacement = try configuration.policyPlacement.map(PolicyOwnerPlacement.init)
        guard !configuration.discovery.peers.isEmpty else {
            throw RoomActorApplicationError.invalidRole
        }
        let roomDiscovery = configuration.discovery
        let client: RoomClusterClient
        let node: Node
        let runtimeHost: RoomActivationHost<RoomRequest, RoomResponse>?
        let runtimeBudget: RoomCommandBudget?
        let forwardPairsCleanup: (@Sendable () async -> Void)?
        let effectiveRoomShardResolver: (@Sendable (RoomID) async throws -> String)?

        if let identity = configuration.hostIdentity {
            guard let resolvedFactories,
                  let qualification,
                  let resolvedShardEpochs,
                  Set(resolvedFactories.keys) == configuration.allowedShards,
                  Set(resolvedShardEpochs.keys) == configuration.allowedShards
            else {
                throw RoomActorApplicationError.invalidRole
            }

            let sortedFactories = resolvedFactories.keys.sorted().compactMap { resolvedFactories[$0] }
            let resolvedOwnerRouter: PostgresRoomShardRouter
            if let ownerRouter {
                resolvedOwnerRouter = ownerRouter
            } else if sortedFactories.count == 1 {
                resolvedOwnerRouter = PostgresRoomShardRouter(database: sortedFactories[0].database)
            } else {
                resolvedOwnerRouter = PostgresRoomShardRouter(
                    controlDatabase: sortedFactories[0].database,
                    shardDatabases: sortedFactories.map { (shardID: $0.shardID, databaseKey: $0.shardID, database: $0.database) }
                )
            }

            let pairServing: MultiShardRoomForwardPairService?
            if let byShard = policyServices?.forwardPairsByShard, !byShard.isEmpty {
                guard Set(byShard.keys).isSubset(of: configuration.allowedShards) else {
                    throw RoomActorApplicationError.invalidRole
                }
                pairServing = MultiShardRoomForwardPairService(servicesByShard: byShard)
            } else if let singlePair = policyServices?.forwardPairs {
                guard sortedFactories.count == 1 else {
                    throw RoomActorApplicationError.invalidRole
                }
                pairServing = MultiShardRoomForwardPairService(servicesByShard: [sortedFactories[0].shardID: singlePair])
            } else if let localForwardExecutors {
                guard Set(localForwardExecutors.keys).isSubset(of: configuration.allowedShards) else {
                    throw RoomActorApplicationError.invalidRole
                }
                let built = Dictionary(uniqueKeysWithValues: localForwardExecutors.map {
                    ($0.key, RoomForwardPairService(shardID: $0.key, executor: $0.value))
                })
                pairServing = built.isEmpty ? nil : MultiShardRoomForwardPairService(servicesByShard: built)
            } else if let localForwardExecutor {
                guard sortedFactories.count == 1 else {
                    throw RoomActorApplicationError.invalidRole
                }
                let shardID = sortedFactories[0].shardID
                pairServing = MultiShardRoomForwardPairService(
                    servicesByShard: [shardID: RoomForwardPairService(shardID: shardID, executor: localForwardExecutor)]
                )
            } else {
                pairServing = nil
            }
            if let service = pairServing {
                forwardPairsCleanup = { await service.close() }
            } else {
                forwardPairsCleanup = nil
            }

            let resolvedShardQualifications: [String: ActorServiceQualification]
            if let shardQualifications {
                guard Set(shardQualifications.keys) == configuration.allowedShards else {
                    throw RoomActorApplicationError.invalidRole
                }
                resolvedShardQualifications = shardQualifications
            } else {
                resolvedShardQualifications = Dictionary(
                    uniqueKeysWithValues: configuration.allowedShards.map { ($0, qualification) }
                )
            }

            let runtime = configuration.runtime
            let budget = RoomCommandBudget(configuration: runtime)
            let roomPlacement = try SingleRoomCorePlacement(
                host: identity,
                shardEpochs: resolvedShardEpochs,
                qualificationsByShard: resolvedShardQualifications
            )
            let combinedRuntimeFactory = Self.makeCombinedRuntimeFactory(from: resolvedFactories)
            let host = RoomActivationHost<RoomRequest, RoomResponse>(identity: identity,
                placement: roomPlacement, configuration: runtime, budget: budget,
                classify: { $0.turnSchedulingClass }, factory: combinedRuntimeFactory, qualification: qualification)
            let databasesByShard = resolvedFactories.mapValues(\.database)
            let addressing = RoomCoreAddressing(host: host, owners: RoomServerOwnerResolver(router: resolvedOwnerRouter), limits: runtime) { request, owner, deadline in
                guard let shardDatabase = databasesByShard[owner.shardID] else {
                    throw RoomCallFailure.notAccepted(.unavailable)
                }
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
                        try await PostgresMessageSendOperationStore.queryRecovery(request, database: shardDatabase)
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
                forwardPairs: pairServing)
            do {
                let descriptor = try await hostNode.start()
                client = try await hostNode.makeClient(signer: configuration.signer,
                    trust: configuration.trust, limits: configuration.authentication)
                try await client.installDiscovered(descriptor)
                let remotePeers = roomDiscovery.peers.filter { $0.hostID != identity.hostID }
                if !remotePeers.isEmpty {
                    let remoteDiscovery = try RoomDiscoveryConfiguration(
                        peers: remotePeers,
                        pollInterval: roomDiscovery.pollInterval,
                        probeTimeout: roomDiscovery.probeTimeout,
                        failedHostGrace: roomDiscovery.failedHostGrace,
                        maximumCandidatesPerHost: roomDiscovery.maximumCandidatesPerHost,
                        maximumConcurrentProbes: roomDiscovery.maximumConcurrentProbes,
                        peerProvider: roomDiscovery.peerProvider
                    )
                    await client.startPeerDiscovery(remoteDiscovery)
                }
                try policyServices?.clientBinding?.bind(client, qualified: { await hostNode.readiness() })
                if let pairServing {
                    try await pairServing.bind(RoomReservationCoordinator(operations: addressing.reservations(authorizedShards: configuration.allowedShards),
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
            effectiveRoomShardResolver = roomShardResolver ?? { [resolvedOwnerRouter] roomID in
                try await resolvedOwnerRouter.route(for: roomID).shardID
            }
        } else {
            runtimeHost = nil
            runtimeBudget = nil
            forwardPairsCleanup = nil
            guard resolvedFactories == nil,
                  resolvedShardEpochs == nil,
                  localForwardExecutor == nil,
                  localForwardExecutors == nil
            else {
                throw RoomActorApplicationError.invalidRole
            }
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
            effectiveRoomShardResolver = roomShardResolver
        }

        let singleCoreHostID: ActorHostID? = roomDiscovery.peers.count == 1 ? roomDiscovery.peers[0].hostID : nil
        let expectedCoreHostIDs = Set(roomDiscovery.peers.map(\.hostID))
        let peerHostByShardID = configuration.peerHostByShardID
        let wrappedResolver: (@Sendable (RoomID) async throws -> String)?
        if let resolver = effectiveRoomShardResolver {
            wrappedResolver = { roomID in
                do {
                    return try await resolver(roomID)
                } catch {
                    throw Self.mapShardResolutionError(error)
                }
            }
        } else {
            wrappedResolver = nil
        }

        let commands: RoomCoreCommands
        if let singleCoreHostID {
            commands = client.commands(core: singleCoreHostID)
        } else {
            commands = client.commands(
                peerHostByShardID: peerHostByShardID,
                resolveShardID: { roomID in
                    guard let wrappedResolver else {
                        throw RoomCallFailure.notAccepted(.unavailable)
                    }
                    return try await wrappedResolver(roomID)
                }
            )
        }

        return RoomActorApplication(
            policyPlacement: policyPlacement,
            forwardPairsCleanup: forwardPairsCleanup,
            client: client,
            trust: configuration.trust,
            callerIncarnation: client.callerIncarnation,
            commands: commands,
            singleCoreHostID: singleCoreHostID,
            expectedCoreHostIDs: expectedCoreHostIDs,
            peerHostByShardID: peerHostByShardID,
            shardResolver: wrappedResolver,
            configuration: configuration.runtime,
            node: node,
            qualificationChanged: { await runtimeHost?.qualificationDidChange() },
            serviceQualification: qualification,
            realtimeDiscoveryPeers: configuration.realtimePeers,
            metrics: {
                return await .init(
                    host: runtimeHost?.snapshot(),
                    commands: runtimeBudget?.snapshot(),
                    transportCalls: client.callMetricsSnapshot()
                )
            }
        )
    }

    public nonisolated func subscriptionPublisher() throws -> (host: ActorHostIdentity, serviceID: String) {
        guard let coreID = singleCoreHostID else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        let host = try client.fixedCore(coreID)
        let service = try trust.configuredHostServiceID(for: coreID, requiring: [.realtimePublish])
        return (host, service.rawValue)
    }

    public nonisolated func subscriptionPublisher(for roomID: RoomID) async throws -> (host: ActorHostIdentity, serviceID: String) {
        if singleCoreHostID != nil {
            return try subscriptionPublisher()
        }
        let target = try await resolveShardAndHost(for: roomID, deadline: nil)
        let host = try client.resolveCoreHost(hostID: target.hostID, shardID: target.shardID)
        let service = try trust.configuredHostServiceID(for: target.hostID, requiring: [.realtimePublish])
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

    public func makeRealtimeShardTransport(
        identity: GatewayRealtimeIdentity,
        serving: any RealtimeShardServing,
        serviceOwnerAccess: [ActorServiceID: Set<String>],
        discoveryPeers: [RealtimeShardDiscoveryPeer],
        limits: RealtimeTransportLimits = .init(),
        serviceQualification: ActorServiceQualification,
        allowedOwnerNodeIDs: Set<String>
    ) async throws -> RealtimeShardTransportHandle {
        let encodedOwners = try encodeRealtimeOwnerNodeIDs(allowedOwnerNodeIDs)
        return try await makeRealtimeShardTransport(
            identity: identity,
            serving: serving,
            serviceOwnerAccess: serviceOwnerAccess,
            discoveryPeers: discoveryPeers,
            limits: limits,
            serviceQualification: serviceQualification,
            fixedOwnerNodeID: encodedOwners
        )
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
        await forwardPairsCleanup?()
        return true
    }

    // MARK: - Helpers

    private nonisolated func resolveShardAndHost(
        for roomID: RoomID,
        deadline: ContinuousClock.Instant?
    ) async throws -> (shardID: String, hostID: ActorHostID) {
        guard roomID.uuidValue != nil else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        guard !Task.isCancelled else {
            throw RoomCallFailure.notAccepted(.cancelled)
        }
        if let deadline, ContinuousClock.now >= deadline {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        guard let shardResolver else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        let shardID: String
        do {
            shardID = try await shardResolver(roomID)
        } catch let failure as RoomCallFailure {
            throw failure
        } catch {
            if let deadline, ContinuousClock.now >= deadline {
                throw RoomCallFailure.notAccepted(.deadlineExceeded)
            }
            throw Self.mapShardResolutionError(error)
        }
        guard let hostID = peerHostByShardID[shardID] else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        return (shardID: shardID, hostID: hostID)
    }

    private static func mapShardResolutionError(_ error: any Error) -> RoomCallFailure {
        if let failure = error as? RoomCallFailure {
            return failure
        }
        if error is CancellationError || Task.isCancelled {
            return .notAccepted(.cancelled)
        }
        switch error {
        case RoomShardRouteError.roomNotFound, RoomActorStateError.roomNotFound:
            return .notAccepted(.notFound)
        case RoomShardRouteError.invalidRoute:
            return .notAccepted(.invalidRequest)
        default:
            return .notAccepted(.unavailable)
        }
    }

    private static func makeCombinedRuntimeFactory(
        from factoriesByShard: [String: RoomServerActivationFactory]
    ) -> RoomActivationFactory<RoomRequest, RoomResponse> {
        if factoriesByShard.count == 1, let single = factoriesByShard.values.first {
            return single.runtimeFactory()
        }
        let subFactories = factoriesByShard.mapValues { $0.runtimeFactory() }
        return .init(
            recoveryBatch: { items in
                guard let first = items.first else {
                    return .committed([])
                }
                if items.allSatisfy({ $0.token.owner.shardID == first.token.owner.shardID }) {
                    guard let sub = subFactories[first.token.owner.shardID],
                          let batch = sub.recoveryBatch
                    else {
                        return .rolledBack(.invalidRequest)
                    }
                    return await batch(items)
                }
                var grouped: [String: [(Int, RoomRecoveryBatchCallItem)]] = [:]
                for (index, item) in items.enumerated() {
                    grouped[item.token.owner.shardID, default: []].append((index, item))
                }
                var outputs = Array<RoomRecoveryBatchCallOutcome?>(repeating: nil, count: items.count)
                for (shardID, shardItems) in grouped {
                    guard let sub = subFactories[shardID],
                          let batch = sub.recoveryBatch
                    else {
                        return .rolledBack(.invalidRequest)
                    }
                    let subCompletion = await batch(shardItems.map(\.1))
                    switch subCompletion {
                    case .committed(let subOutputs):
                        guard subOutputs.count == shardItems.count else {
                            return .outcomeUnknown
                        }
                        for (pair, outcome) in zip(shardItems, subOutputs) {
                            outputs[pair.0] = outcome
                        }
                    case .rolledBack(let reason):
                        return .rolledBack(reason)
                    case .outcomeUnknown:
                        return .outcomeUnknown
                    }
                }
                let unwrapped = outputs.compactMap { $0 }
                guard unwrapped.count == items.count else {
                    return .outcomeUnknown
                }
                return .committed(unwrapped)
            },
            pureRoomLogPull: { token, request, deadline in
                guard let sub = subFactories[token.owner.shardID],
                      let pull = sub.pureRoomLogPull
                else {
                    return .rolledBack(.invalidRequest)
                }
                return await pull(token, request, deadline)
            },
            make: { token in
                if let sub = subFactories[token.owner.shardID] {
                    return sub.make(token)
                }
                return .init(
                    restore: { _ in throw RoomCallFailure.notAccepted(.unavailable) },
                    execute: { _ in .rolledBack(.notReady) },
                    invalidateReservation: { _ in },
                    close: {}
                )
            }
        )
    }
}
