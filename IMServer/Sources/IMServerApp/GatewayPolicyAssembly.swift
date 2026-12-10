import Foundation
import IMActorApplication
import IMActorContracts
import IMServer
import IMServerApplication
import IMServerInfrastructure
import Logging

/// One host's policy dependencies, constructed before its RPC client exists.
/// The Actor application attaches that client before startup returns.
struct GatewayPolicyAssembly: Sendable {
    let hosted: PolicyHostedServices
    let resourcesByShard: [String: RoomServerOwnerResources]
    let forwardExecutorsByShard: [String: ActorForwardPairDomainExecutor]
    private let binding: PolicyClusterClientBinding
    private let cache: NodePolicyStateCache
    private let owners: PostgresPolicyOwnerDirectory
    private let worker: PolicyMaintenanceWorker
    private let pairServices: [RoomForwardPairService]
    private let snapshots: PolicySnapshotPublisher

    var resources: RoomServerOwnerResources? {
        resourcesByShard.keys.sorted().first.flatMap { resourcesByShard[$0] }
    }

    static func build(
        configuration: GatewayRuntimeConfiguration,
        prepared: GatewayPreparedAssembly,
        logger: Logger
    ) throws -> Self? {
        let actorConfiguration = prepared.roomOwners.actorConfiguration
        guard let document = actorConfiguration.policyPlacement, let identity = actorConfiguration.hostIdentity else { return nil }
        guard let hostID = identity.hostID.uuidValue else { throw RoomActorApplicationError.invalidRole }
        guard let primaryOwner = prepared.roomOwners.hosted, !prepared.roomOwners.hostedByShard.isEmpty else {
            throw RoomActorApplicationError.invalidRole
        }
        let placement = try PolicyOwnerPlacement(document), binding = PolicyClusterClientBinding()
        // Cold state and policy mutations use the existing policy-control
        // pool. Current-state authorization has no room registrations or
        // revocation RPC dependency.
        let database = prepared.topology.directSendControlPool.database
        let stateMetrics = primaryOwner.resources.sendOperationMetrics
        let journal = PostgresPolicyAuthorizationJournal(database: database,
            stateReadAdmission: nil, stateMetrics: stateMetrics)
        let dispatcher = PostgresPolicyMutationDispatcher(database: database,
            projectionDelivery: prepared.projection.userShardProjectionDelivery)
        let endpoint = document.owners.first(where: { $0.hostID == hostID })?.endpoint
            ?? actorConfiguration.allowedShards.sorted()[0]
        let subscriber = try PolicySnapshotSubscriberWire(host: identity, endpoint: endpoint)
        let snapshotCapacity = try NodePolicyStateCache.capacityForActiveRooms(actorConfiguration.runtime.maximumActiveRooms)
        let cache = NodePolicyStateCache(maximumEntries: snapshotCapacity, identity: identity, subscriber: subscriber, releaseInterests: { request in
            let client = try binding.client()
            try await client.releasePolicyInterests(request, on: request.source, deadline: .now + .seconds(2))
        }, observe: { event in
            switch event {
            case .capacityEviction: stateMetrics.recordPolicyMemoryEvent(.nodeSnapshotEviction)
            case .releaseReset: stateMetrics.recordPolicyMemoryEvent(.snapshotReleaseReset)
            }
        })
        let snapshots = PolicySnapshotPublisher(targets: try actorConfiguration.discovery.peers.map { peer in
            try .init(hostID: peer.hostID,
                endpoint: document.owners.first { $0.hostID == peer.hostID.uuidValue }?.endpoint
                    ?? peer.accessibleShardIDs.sorted()[0])
        }, identity: identity, cache: cache, maximumScopesPerRecipient: snapshotCapacity, authorizeAdditionalTarget: { target in
            let service = try actorConfiguration.trust.configuredHostServiceID(for: target.hostID,
                requiring: [.policyRegistration])
            let configured = actorConfiguration.discovery.peers.first { $0.hostID == target.hostID }?.accessibleShardIDs
            return actorConfiguration.trust.authorizedSources(for: service, configured: configured,
                requiring: [.policyRegistration]).contains(target.endpoint)
        }, validateRecipient: { target in
            let client = try binding.client()
            guard try client.resolvePolicyHost(hostID: target.hostID, endpoint: target.endpoint) == target.host else {
                throw PolicyAuthorizationLifecycleError.ownerChanged
            }
        }, send: { request, target in
            let client = try binding.client()
            let host = try client.resolvePolicyHost(hostID: target.hostID, endpoint: target.endpoint)
            guard host == target.host else { throw PolicyAuthorizationLifecycleError.ownerChanged }
            try await client.updatePolicySnapshot(request, on: host, deadline: .now + .seconds(2))
        })
        let owners = PostgresPolicyOwnerDirectory(journal: journal, dispatcher: dispatcher,
            ownerID: identity.incarnationID,
            snapshotPublisher: snapshots,
            snapshotMaximumEntries: snapshotCapacity,
            snapshotObservation: { event in
                if case .capacityEviction = event { stateMetrics.recordPolicyMemoryEvent(.ownerSnapshotEviction) }
            },
            ownsScope: { placement.owns($0, hostID: hostID) })
        let remote = PostgresRemotePolicyOwners(clientProvider: { try binding.client() }, localOwners: owners, stateCache: cache, subscriber: subscriber, resolveBatch: { keys in
            let client = try binding.client()
            return try PostgresPolicyDeploymentRoutes(placement: placement, client: client).resolveScopes(keys)
        }, resolve: { key in
            let client = try binding.client()
            return try PostgresPolicyDeploymentRoutes(placement: placement, client: client).resolveScope(key)
        })

        var resourcesByShard: [String: RoomServerOwnerResources] = [:]
        var forwardExecutorsByShard: [String: ActorForwardPairDomainExecutor] = [:]
        var pairServicesByShard: [String: RoomForwardPairService] = [:]
        for shardID in prepared.roomOwners.hostedByShard.keys.sorted() {
            guard let owner = prepared.roomOwners.hostedByShard[shardID],
                  let shardStorage = configuration.fixedStorage.roomsByID[shardID] else {
                throw RoomActorApplicationError.invalidRole
            }
            let shardDatabase = prepared.topology.roomDatabase(for: shardStorage, preferredRole: .foreground)
            let locator = try RoomPolicyEndpointLocator(hostID: hostID, shardID: shardID)
            let service = RoomPolicyAuthorizationService(roomDatabase: shardDatabase,
                policyOwners: remote,
                locator: locator, maximumRooms: actorConfiguration.runtime.maximumActiveRooms,
                prefetchDirectRooms: document.owners.count == 1
                    && document.owners.first?.hostID == hostID,
                sendOperationMetrics: owner.resources.sendOperationMetrics)
            let boundResources = try owner.resources.usingPolicyAuthorizations(service)
            let boundForward = owner.forwardPair.usingPolicyAuthorizations(service)
            resourcesByShard[shardID] = boundResources
            forwardExecutorsByShard[shardID] = boundForward
            pairServicesByShard[shardID] = RoomForwardPairService(shardID: shardID, executor: boundForward)
        }

        let hosted = PolicyHostedServices(placement: document,
            ownership: PolicyOwnershipService(owners: owners, endpoint: endpoint, cache: cache),
            mutations: PolicyMutationService(owners: owners, endpoint: endpoint))
            .bindingClient(binding).servingForwardPairs(pairServicesByShard)
        let effects = PostgresPolicyCommittedEffectsPublisher(journal: journal,
            delivery: prepared.projection.maintenanceUserShardProjectionDelivery)
        let publisher = PostgresPolicyOutboxPublisher(journal: journal,
            ownsScope: { placement.owns($0, hostID: hostID) }, deliver: {
                try await owners.publishSnapshot(scopeKey: $0.scopeKey)
                try await effects.publish($0)
            })
        return .init(hosted: hosted, resourcesByShard: resourcesByShard,
            forwardExecutorsByShard: forwardExecutorsByShard,
            binding: binding, cache: cache, owners: owners,
            worker: .init(owners: owners, publisher: publisher, report: { value in
                if value.failed {
                    logger.warning("IM policy maintenance has unfinished work", metadata: [
                        "worker": "policy_maintenance",
                        "recovery_failed": .stringConvertible(value.recovery?.failed ?? -1),
                        "publication_failed": .stringConvertible(value.publication?.failed ?? -1)
                    ])
                }
            }), pairServices: pairServicesByShard.keys.sorted().compactMap { pairServicesByShard[$0] }, snapshots: snapshots)
    }

    func startMaintenance() async throws {
        await cache.startInterestReleases()
        try await snapshots.start(qualified: { await binding.isQualified() })
        try await worker.start()
    }
    func shutdown() async {
        for pairService in pairServices {
            await pairService.close()
        }
        await worker.shutdown()
        await snapshots.shutdown()
        await cache.shutdown()
        await owners.shutdown()
        binding.close()
    }
}
