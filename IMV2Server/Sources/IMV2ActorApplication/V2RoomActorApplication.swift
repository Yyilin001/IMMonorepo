import Foundation
import IMV2Core
import IMV2ServerApplication
import IMV2ServerContracts
import FluentKit
import IMV2ActorCluster
import IMV2ActorContracts
import IMV2ActorRuntime
import IMV2Server
import IMV2ServerInfrastructure

public enum V2RoomActorApplicationError: Error, Sendable {
    case invalidRole
    case incompleteShutdown
}

/// Policy hosting binds room construction and mutation endpoints as one configuration.
public struct V2PolicyHostedServices: Sendable {
    package var clientBinding: V2PolicyClusterClientBinding? = nil
    package var forwardPairs: V2RoomForwardPairService? = nil
    public let placement: V2PolicyOwnerPlacementConfiguration
    public let ownership: any V2PolicyOwnershipServing
    public let mutations: any V2PolicyMutationServing
    public init(placement: V2PolicyOwnerPlacementConfiguration, ownership: any V2PolicyOwnershipServing,
        mutations: any V2PolicyMutationServing) {
        self.placement = placement; self.ownership = ownership; self.mutations = mutations
    }
    package func bindingClient(_ binding: V2PolicyClusterClientBinding) -> Self {
        var copy = self; copy.clientBinding = binding; return copy
    }
    package func servingForwardPairs(_ service: V2RoomForwardPairService) -> Self {
        var copy = self; copy.forwardPairs = service; return copy
    }
}

/// Gateway Host 与 Account/Operator 调用方共用的启动和停机组合入口。
/// 领域服务接收 RoomDirectory；集群 ActorID 仅保留在此边界内。
public actor V2RoomActorApplication: V2RoomRuntimeMetricsReading {
    public nonisolated let callerIncarnation: UUID
    public nonisolated let directory: V2RoomDirectory
    public nonisolated let reservations: V2RoomReservationCoordinator
    public nonisolated let configuration: V2RoomRuntimeConfiguration
    public nonisolated let serviceQualification: V2ActorServiceQualification?
    public nonisolated let realtimeDiscoveryPeers: [V2RealtimeShardDiscoveryPeer]
    private let policyPlacement: V2PolicyOwnerPlacement?
    private let forwardPairs: V2RoomForwardPairService?
    private let client: V2RoomClusterClient
    private let trust: V2ActorTrustStore
    private let node: Node
    private var creatingRealtimeTransport = false
    private let qualificationChanged: @Sendable () async -> Void
    private let metrics: @Sendable () async -> V2RoomRuntimeMetricsSnapshot

    private enum Node: Sendable {
        case host(V2RoomClusterNode)
        case caller(V2RoomClusterClientNode)
    }

    private init(policyPlacement: V2PolicyOwnerPlacement?, forwardPairs: V2RoomForwardPairService?, client: V2RoomClusterClient, trust: V2ActorTrustStore, callerIncarnation: UUID, directory: V2RoomDirectory, reservations: V2RoomReservationCoordinator,
                 configuration: V2RoomRuntimeConfiguration, node: Node,
                 qualificationChanged: @escaping @Sendable () async -> Void,
                 serviceQualification: V2ActorServiceQualification?,
                 realtimeDiscoveryPeers: [V2RealtimeShardDiscoveryPeer],
                 metrics: @escaping @Sendable () async -> V2RoomRuntimeMetricsSnapshot) {
        self.policyPlacement = policyPlacement
        self.forwardPairs = forwardPairs
        self.client = client
        self.trust = trust
        self.callerIncarnation = callerIncarnation
        self.directory = directory
        self.reservations = reservations
        self.configuration = configuration
        self.node = node
        self.qualificationChanged = qualificationChanged
        self.serviceQualification = serviceQualification
        self.realtimeDiscoveryPeers = realtimeDiscoveryPeers
        self.metrics = metrics
    }

    package func probePolicyOwners(deadline: ContinuousClock.Instant) async throws -> V2AdminPolicyObservation {
        guard let policyPlacement else { throw V2RoomActorApplicationError.invalidRole }
        var closed = false, owners = 0, operations = 0
        for target in policyPlacement.configuration.owners {
            let host = try client.resolvePolicyHost(hostID: .init(uuid: target.hostID), endpoint: target.endpoint)
            let pressure = try await client.policyPressure(endpoint: target.endpoint, on: host, deadline: deadline)
            let (totalOwners, ownerOverflow) = owners.addingReportingOverflow(pressure.owners)
            let (totalOperations, operationOverflow) = operations.addingReportingOverflow(pressure.inFlight)
            guard !ownerOverflow, !operationOverflow else { throw V2RoomActorApplicationError.invalidRole }
            owners = totalOwners; operations = totalOperations; closed = closed || pressure.closed
        }
        return .init(closed: closed, owners: owners, inFlight: operations)
    }

    package func isCoreReachable() -> Bool {
        client.routingSnapshot().healthyHostIDs().count == 1
    }

    package func policyMutationExecutor() throws -> PostgresV2RemotePolicyMutations {
        guard let policyPlacement else { throw V2RoomActorApplicationError.invalidRole }
        let routes = PostgresV2PolicyDeploymentRoutes(placement: policyPlacement, client: client)
        return .init(client: client, resolve: { try await routes.resolveScope($0) })
    }

    package func forwardPair(_ pair: V2ActorForwardPairWire,
        deadline: ContinuousClock.Instant) async throws -> V2ActorForwardMessageResultWire {
        guard policyPlacement != nil else { throw V2RoomActorApplicationError.invalidRole }
        return try await directory.callForwardPair(pair, deadline: deadline) { [client] token, pair, deadline in
            try await client.forwardPair(pair, token: token, deadline: deadline)
        }
    }

    /// Forward authenticated qualification changes without consulting membership
    /// or adding per-room database reads.
    public func qualificationDidChange() async {
        await qualificationChanged()
    }

    public static func start(configuration: V2RoomActorApplicationConfiguration,
                             ownerRouter: any V2RoomShardRouting,
                             roomDatabases: [String: any Database],
                             factory: V2RoomServerActivationFactory? = nil,
                             qualification: V2ActorServiceQualification? = nil,
                             policyServices: V2PolicyHostedServices? = nil,
                             singleCoreEpoch: UInt64? = nil) async throws -> V2RoomActorApplication {
        if let services = policyServices {
            guard configuration.hostIdentity != nil, configuration.policyPlacement == services.placement,
                  factory != nil else { throw V2RoomActorApplicationError.invalidRole }
        } else if configuration.hostIdentity != nil, configuration.policyPlacement != nil {
            throw V2RoomActorApplicationError.invalidRole
        }
        let policyPlacement = try configuration.policyPlacement.map(V2PolicyOwnerPlacement.init)
        guard let core = configuration.discovery.peers.first else {
            throw V2RoomActorApplicationError.invalidRole
        }
        let roomDiscovery = configuration.discovery
        let client: V2RoomClusterClient
        let node: Node
        let runtimeHost: V2RoomActivationHost<V2RoomRequest, V2RoomResponse>?
        let runtimeBudget: V2RoomCommandBudget?
        let directory: V2RoomDirectory
        let reservations: V2RoomReservationCoordinator
        if let identity = configuration.hostIdentity {
            guard let factory, let qualification,
                  configuration.allowedShards.isSubset(of: Set(roomDatabases.keys)) else {
                throw V2RoomActorApplicationError.invalidRole
            }
            let runtime = configuration.runtime
            let budget = V2RoomCommandBudget(configuration: runtime)
            guard let singleCoreEpoch else { throw V2RoomActorApplicationError.invalidRole }
            let roomPlacement = V2SingleRoomCorePlacement(
                authority: try .init(host: identity, epoch: singleCoreEpoch),
                allowedShards: configuration.allowedShards, qualification: qualification)
            let host = V2RoomActivationHost<V2RoomRequest, V2RoomResponse>(identity: identity,
                placement: roomPlacement, configuration: runtime, budget: budget,
                classify: { $0.turnSchedulingClass }, factory: factory.runtimeFactory(), qualification: qualification)
            runtimeHost = host
            runtimeBudget = budget
            let hostNode = V2RoomClusterNode(configuration: try .init(name: configuration.name,
                host: configuration.address, port: configuration.port, tls: configuration.tls,
                threadPoolSize: configuration.threadPoolSize, allowedShards: configuration.allowedShards,
                serviceShardAccess: configuration.serviceShardAccess), identity: identity, host: host,
                signer: configuration.signer, trust: configuration.trust,
                authenticationLimits: configuration.authentication, runtimeConfiguration: runtime,
                policyOwnership: policyServices?.ownership, policyMutations: policyServices?.mutations,
                forwardPairs: policyServices?.forwardPairs)
            do {
                let descriptor = try await hostNode.start()
                client = try await hostNode.makeClient(signer: configuration.signer,
                    trust: configuration.trust, limits: configuration.authentication)
                try await client.installDiscovered(descriptor)
                try await policyServices?.clientBinding?.bind(client, qualified: { await hostNode.readiness() })
                directory = V2RoomDirectory(owners: V2RoomServerOwnerResolver(router: ownerRouter),
                    placement: roomPlacement, hosts: client, transport: client, configuration: configuration.runtime)
                reservations = V2RoomReservationCoordinator(operations: await directory.reservationOperations(),
                    configuration: configuration.runtime)
                try await policyServices?.forwardPairs?.bind(reservations)
                node = .host(hostNode)
            } catch {
                let startupError = error
                let drained: V2RoomActivationDrainResult
                do {
                    drained = try await hostNode.stop(deadline: .now + runtime.drainTimeout.duration)
                    guard drained.completed else {
                        throw V2RoomActorApplicationError.incompleteShutdown
                    }
                } catch { throw V2RoomActorApplicationError.incompleteShutdown }
                throw startupError
            }
        } else {
            runtimeHost = nil
            runtimeBudget = nil
            guard factory == nil else { throw V2RoomActorApplicationError.invalidRole }
            let caller = V2RoomClusterClientNode(configuration: try .init(name: configuration.name,
                host: configuration.address, port: configuration.port, tls: configuration.tls,
                threadPoolSize: configuration.threadPoolSize), signer: configuration.signer,
                trust: configuration.trust, authenticationLimits: configuration.authentication,
                runtimeConfiguration: configuration.runtime)
            do {
                client = try await caller.start(discovery: roomDiscovery)
                let owners = V2RoomServerOwnerResolver(router: ownerRouter)
                directory = V2RoomDirectory(owners: owners, fixedHostID: core.hostID,
                    hosts: client, transport: client, configuration: configuration.runtime)
                reservations = V2RoomReservationCoordinator(operations: await directory.reservationOperations(),
                    configuration: configuration.runtime)
                node = .caller(caller)
            } catch {
                let startupError = error
                let stopped: Bool
                do {
                    stopped = try await caller.stop(deadline: .now + configuration.runtime.drainTimeout.duration)
                } catch {
                    throw V2RoomActorApplicationError.incompleteShutdown
                }
                guard stopped else { throw V2RoomActorApplicationError.incompleteShutdown }
                throw startupError
            }
        }
        let application = V2RoomActorApplication(policyPlacement: policyPlacement, forwardPairs: policyServices?.forwardPairs, client: client, trust: configuration.trust, callerIncarnation: client.callerIncarnation, directory: directory, reservations: reservations,
                     configuration: configuration.runtime, node: node, qualificationChanged: { await runtimeHost?.qualificationDidChange() },
                     serviceQualification: qualification, realtimeDiscoveryPeers: configuration.realtimePeers,
                     metrics: {
                         let location = await directory.snapshot()
                         return await .init(host: runtimeHost?.snapshot(), commands: runtimeBudget?.snapshot(),
                             cachedLocations: location.cached, pendingResolutions: location.pending,
                             activeResolutions: location.active, resolutionWaiters: location.waiters,
                             directoryCalls: directory.callMetricsSnapshot(),
                             transportCalls: client.callMetricsSnapshot())
                     })
        return application
    }

    /// Uses the actual resolved activation and its unique configured publisher;
    /// neither a caller-provided grant nor discovery metadata can choose service.
    public func resolveRoomSubscription(_ roomID: RoomID, deadline: ContinuousClock.Instant) async throws
        -> (activation: V2RoomActivationToken, authenticatedServiceID: String) {
        let activation = try await directory.resolve(roomID, deadline: deadline)
        let service = try trust.configuredHostServiceID(for: activation.host.hostID, requiring: [.realtimePublish])
        return (activation, service.rawValue)
    }

    public func subscribeRoom(_ command: V2RoomSubscriptionSubscribeCommand, token: V2RoomActivationToken,
                              deadline: ContinuousClock.Instant) async throws -> V2RoomSubscriptionResult {
        try await client.subscribeRoom(command, token: token, deadline: deadline)
    }

    public func activateRoomSubscription(_ command: V2RoomSubscriptionActivateCommand, token: V2RoomActivationToken,
                                         deadline: ContinuousClock.Instant) async throws -> V2RoomSubscriptionResult {
        try await client.activateRoomSubscription(command, token: token, deadline: deadline)
    }

    public func resetRoomSubscription(_ command: V2RoomSubscriptionResetCommand, token: V2RoomActivationToken,
                                      deadline: ContinuousClock.Instant) async throws -> V2RoomSubscriptionResult {
        try await client.resetRoomSubscription(command, token: token, deadline: deadline)
    }



    public func unsubscribeRoom(_ command: V2RoomSubscriptionUnsubscribeCommand, token: V2RoomActivationToken,
                                deadline: ContinuousClock.Instant) async throws -> V2RoomSubscriptionResult {
        try await client.unsubscribeRoom(command, token: token, deadline: deadline)
    }

    /// Creates a callback endpoint without granting the process room-host authority.
    public func makeRealtimeShardTransport(identity: V2GatewayRealtimeIdentity,
        serving: any V2RealtimeShardServing,
        serviceOwnerAccess: [V2ActorServiceID: Set<String>],
        discoveryPeers: [V2RealtimeShardDiscoveryPeer],
        limits: V2RealtimeTransportLimits = .init(),
        serviceQualification: V2ActorServiceQualification? = nil,
        fixedOwnerNodeID: String) async throws -> V2RealtimeShardTransportHandle {
        guard !creatingRealtimeTransport else { throw V2RoomActorApplicationError.invalidRole }
        creatingRealtimeTransport = true
        defer { creatingRealtimeTransport = false }
        let handle: V2RealtimeShardTransportHandle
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

    public func makeRealtimeTransport(identity: V2GatewayRealtimeIdentity,
                                      ingress: any V2RealtimeIngress,
                                      serviceOwnerAccess: [V2ActorServiceID: Set<String>],
                                      limits: V2RealtimeTransportLimits = .init(),
                                      journalProjectionHandler: (any V2RealtimeJournalProjectionHandler)? = nil) async throws -> V2RealtimeTransportHandle {
        let handle: V2RealtimeTransportHandle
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

    public func roomRuntimeMetricsSnapshot() async -> V2RoomRuntimeMetricsSnapshot {
        let base = await metrics()
        return .init(host: base.host, commands: base.commands, cachedLocations: base.cachedLocations,
            pendingResolutions: base.pendingResolutions, activeResolutions: base.activeResolutions,
            resolutionWaiters: base.resolutionWaiters, directoryCalls: base.directoryCalls,
            transportCalls: base.transportCalls, membership: nil)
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
        await directory.drain()
        async let directoryStopped = directory.quiesce(deadline: deadline)
        let nodeStopped: Bool
        do {
            switch node {
            case .host(let host):
                let result = try await host.stop(deadline: deadline)
                nodeStopped = result.completed
            case .caller(let caller): nodeStopped = try await caller.stop(deadline: deadline)
            }
        } catch {
            _ = await directoryStopped
            throw error
        }
        let resolutionsStopped = await directoryStopped
        guard nodeStopped && resolutionsStopped else { return false }
        await forwardPairs?.close()
        return true
    }
}
