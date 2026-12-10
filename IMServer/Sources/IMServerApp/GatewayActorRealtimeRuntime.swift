import Foundation
import Logging
import Synchronization
import IMActorApplication
import IMActorContracts
import IMCore
import IMServerApplication
import IMServerContracts
import IMServerGateway
import IMServerInfrastructure
import IMServer

/// The composition root owns this whole routing lifecycle. No public listener
/// may open until registration, ingress and local consumers are ready.
final class GatewayActorRealtimeRuntime: ActorRealtimeMetricsSource, Sendable {
    // Shared by generic fanout, room delivery and journal callbacks. Together
    // with the shard sender's control4/publish12 lanes this bounds RPCs at 32.
    private static let maximumCallbackCalls = 16
    let metrics: ActorRealtimeMetrics
    let publisher: ActorRealtimePublisher
    let userSyncWakeStore: any UserSyncWakeStore
    private let userInterests: SharedGroupEventWakeInterests
    private let coordinator: RealtimeInterestCoordinator
    private let fanout: RealtimeFanoutDispatcher
    private let ingress: GatewayRealtimeIngress
    private let stopTransport: @Sendable () async -> Bool
    private let snapshot: @Sendable () async -> ActorRealtimeMetricsSnapshot
    private let refresh: Task<Void, Never>
    private let journal: GatewayJournalRuntime

    private init(publisher: ActorRealtimePublisher, metrics: ActorRealtimeMetrics, userSyncWakeStore: any UserSyncWakeStore,
                 userInterests: SharedGroupEventWakeInterests,
                 coordinator: RealtimeInterestCoordinator, fanout: RealtimeFanoutDispatcher,
                 ingress: GatewayRealtimeIngress, stopTransport: @escaping @Sendable () async -> Bool,
                 refresh: Task<Void, Never>, journal: GatewayJournalRuntime,
                 snapshot: @escaping @Sendable () async -> ActorRealtimeMetricsSnapshot) {
        self.journal = journal
        self.snapshot = snapshot
        self.publisher = publisher; self.metrics = metrics; self.userSyncWakeStore = userSyncWakeStore
        self.userInterests = userInterests; self.coordinator = coordinator
        self.fanout = fanout; self.ingress = ingress; self.stopTransport = stopTransport; self.refresh = refresh
    }

    static func build(configuration: GatewayRuntimeConfiguration, prepared: GatewayPreparedAssembly,
                      roomServices: GatewayRoomServicesAssembly, actors: RoomActorApplication,
                      actorFactories: [String: RoomServerActivationFactory]) async throws -> GatewayActorRealtimeRuntime {
        let metrics = ActorRealtimeMetrics()
        let actor = prepared.roomOwners.actorConfiguration
        guard let serviceQualification = actors.serviceQualification else {
            throw ActorContractError.invalidConfiguration("missing Gateway service qualification")
        }
        let ownsPublication = !actor.isSingleCoreIngress
        let allowedOwnerNodeIDs = actor.allowedRealtimeOwnerNodeIDs
        guard !allowedOwnerNodeIDs.isEmpty else {
            throw RoomActorApplicationError.invalidRole
        }
        let registry = prepared.frontdoor.connectionRegistry
        let identity = GatewayRealtimeIdentity(nodeID: configuration.gatewayNodeID,
            serviceID: actor.signer.serviceID.rawValue, incarnationID: actors.callerIncarnation)
        // Deployment snapshots describe the business source, never recipients.
        // Durable data-owner checks remain in transactions; Actor lifetime governs execution.
        let userRouter = prepared.projection.userShardRouter
        let roomRouter = prepared.projection.roomShardRouter
        var roomStoresByShard: [String: PostgresRealtimeRoomHeadReader] = [:]
        for roomShard in configuration.fixedStorage.rooms {
            let shardDB = prepared.topology.roomDatabase(for: roomShard, preferredRole: .delivery)
            roomStoresByShard[roomShard.shardID] = try PostgresRealtimeRoomHeadReader(database: shardDB, schema: roomShard.schema)
        }
        var userStoresByBucket: [String: PostgresUserSyncWakeStore] = [:]
        for userShard in configuration.fixedStorage.users {
            let userDB = prepared.topology.database(forURL: userShard.databaseURL, preferredRole: .delivery)
            userStoresByBucket[userShard.bucket] = try PostgresUserSyncWakeStore(database: userDB, schema: userShard.schema)
        }
        let userHead = try userStoresByBucket[configuration.fixedStorage.user.bucket]
            ?? PostgresUserSyncWakeStore(database: prepared.topology.deliveryDatabase, schema: configuration.fixedStorage.user.schema)
        struct PhysicalCatalogKey: Hashable {
            let databaseURL: String
            let schema: String
        }
        var aliasesByPhysicalSource: [PhysicalCatalogKey: Set<String>] = [:]
        var orderedPhysicalKeys: [PhysicalCatalogKey] = []
        func registerCatalogAlias(_ alias: String, databaseURL: String, schema: String) {
            let key = PhysicalCatalogKey(databaseURL: databaseURL, schema: schema)
            if aliasesByPhysicalSource[key] == nil {
                orderedPhysicalKeys.append(key)
            }
            aliasesByPhysicalSource[key, default: []].insert(alias)
        }
        registerCatalogAlias("control", databaseURL: configuration.databaseURL, schema: configuration.fixedStorage.room.schema)
        for roomShard in configuration.fixedStorage.rooms {
            registerCatalogAlias(roomShard.shardID, databaseURL: roomShard.databaseURL, schema: roomShard.schema)
        }
        for userShard in configuration.fixedStorage.users {
            registerCatalogAlias("user:" + userShard.bucket, databaseURL: userShard.databaseURL, schema: userShard.schema)
        }
        let catalogSources: [GatewayJournalSourceCatalog.SourceDescriptor] = orderedPhysicalKeys.compactMap { key in
            guard let aliases = aliasesByPhysicalSource[key], !aliases.isEmpty else { return nil }
            return .init(
                logicalAliases: aliases,
                database: prepared.topology.database(forURL: key.databaseURL, preferredRole: .maintenance),
                schema: key.schema,
                isAuthenticationSource: key.databaseURL == configuration.databaseURL
            )
        }
        let catalog = try await GatewayJournalSourceCatalog.load(sources: catalogSources)
        let heads = RecoveryHeads(
            userRouter: userRouter,
            roomStoresByShard: roomStoresByShard,
            userStoresByBucket: userStoresByBucket,
            metrics: metrics
        )
        let topic: ActorRealtimePublisher.TopicResolver = { kind, id in
            switch kind {
            case .roomEvents, .roomTyping:
                let route = try await roomRouter.route(for: RoomID(id))
                return try .init(kind: kind, id: id, owner: .init(shardID: route.shardID, epoch: route.epoch))
            case .userPresence, .userSync:
                let routes = try await userRouter.routes(for: [UserID(id)])
                guard let route = routes.first, routes.count == 1 else { throw RealtimeDirectoryError.wrongOwner }
                return try .init(kind: kind, id: id, owner: .init(shardID: "user:" + route.bucket, epoch: route.observedRouterEpoch))
            }
        }
        let ingress = GatewayRealtimeIngress(identity: identity, registry: registry, metrics: metrics)
        let handle = try await actors.makeRealtimeTransport(identity: identity, ingress: ingress,
            serviceOwnerAccess: actor.realtimeServiceOwnerAccess,
            limits: .init(maximumConcurrentCalls: maximumCallbackCalls))
        do {
            let orderedFactories = actorFactories.keys.sorted().compactMap { actorFactories[$0] }
            await handle.configureRoomDeliveryPeerFailure { host, gateway in
                for factory in orderedFactories {
                    await factory.roomDeliveryPeerUnavailable(host: host, gateway: gateway)
                }
            }
            for factory in orderedFactories {
                try await factory.configureRoomSubscriptionDelivery(sendBatch: { batch, shard, target in
                    try await handle.sendRoomSubscriptionBatch(batch, sourceShardID: shard, to: target)
                }, sendPulse: { pulse, shard, target in
                    try await handle.sendDeliverySession(pulse, sourceShardID: shard, to: target)
                }, hostReady: { await actors.readiness() }, invalidations: await actors.roomAuthorityInvalidations(), maximumCalls: maximumCallbackCalls)
            }
            let roomIngress = try await registry.configureRoomSubscriptionIngress(
                authority: GatewayRoomSubscriptionAuthority(maximumRooms: configuration.onlineDeliveryMaximumRooms,
                    maximumConnections: configuration.maximumConnections),
                maximumRooms: configuration.onlineDeliveryMaximumRooms)
            try await handle.configureRoomSubscription(roomIngress)
            let ports = GatewayRoomSubscriptionPorts(gateway: handle.descriptor,
                publisher: { roomID in
                    let source = try await actors.subscriptionPublisher(for: roomID)
                    return .init(host: source.host, authenticatedServiceID: source.serviceID)
                }, subscribe: { try await actors.subscription(.subscribe($0), deadline: $1) },
                reset: { try await actors.subscription(.reset($0), deadline: $1) },
                activate: { try await actors.subscription(.activate($0), deadline: $1) },
                unsubscribe: { try await actors.subscription(.unsubscribe($0), deadline: $1) })
            try await registry.configureRoomSubscriptionPorts(ports, ingress: roomIngress,
                maximumRelations: configuration.onlineDeliveryMaximumRelations, maximumConcurrentCalls: 32)
        } catch {
            for factory in actorFactories.values {
                await factory.shutdownRoomSubscriptionDelivery()
            }
            _ = await handle.stop(deadline: .now + .seconds(60))
            throw error
        }
        let service = RealtimeShardService(qualification: serviceQualification, metrics: metrics,
            send: { target, batch in try await handle.send(batch, to: target) })
        let shardHandle = try await {
            do {
                return try await actors.makeRealtimeShardTransport(identity: identity, serving: service,
                    serviceOwnerAccess: actor.realtimeServiceOwnerAccess, discoveryPeers: actors.realtimeDiscoveryPeers,
                    serviceQualification: serviceQualification, allowedOwnerNodeIDs: allowedOwnerNodeIDs)
            } catch {
                await service.shutdown()
                _ = await handle.stop(deadline: .now + .seconds(60))
                throw error
            }
        }()
        await shardHandle.setQualificationObserver { await actors.qualificationDidChange() }
        let journalInstallation = Mutex<GatewayJournalRuntime?>(nil)
        let installer = PartitionInstallation(service: service, journal: { values in
            guard let journal = journalInstallation.withLock({ $0 }) else { throw RealtimeDirectoryError.invalidInput }
            try await journal.install(values)
        }, advertise: { try await shardHandle.installPartitions($0) })
        let shutdownLogger = Logger(label: "im.gateway.realtime_shutdown")
        let stopTransports: @Sendable () async -> Bool = {
            // Sequential transport drains share one deadline, including startup failure.
            let deadline = ContinuousClock.now + .seconds(60)
            shutdownLogger.notice("Actor transport drain started", metadata: ["stage": "shard"])
            let shardStopped = await shardHandle.stop(deadline: deadline)
            shutdownLogger.notice("Actor transport drain finished", metadata: ["stage": "shard", "drained": .string(String(shardStopped))])
            shutdownLogger.notice("Actor transport drain started", metadata: ["stage": "gateway"])
            let gatewayStopped = await handle.stop(deadline: deadline)
            shutdownLogger.notice("Actor transport drain finished", metadata: ["stage": "gateway", "drained": .string(String(gatewayStopped))])
            return shardStopped && gatewayStopped
        }
        let control: GatewayRealtimePartitionControl?
        if ownsPublication {
            do {
                guard let database = prepared.topology.maintenanceDatabase as? EventLoopBalancedDatabase else {
                    throw RealtimeDirectoryError.invalidInput
                }
                let leases = try PostgresRealtimePartitionLeaseStore(database: database.usingLoanClass(.renewal))
                control = try GatewayRealtimePartitionControl(identity: identity,
                    store: GatewayObservedRealtimeLeaseStore(underlying: leases, metrics: metrics),
                    qualification: serviceQualification,
                    rotatePartitions: { await service.partitionsNeedingRollover() },
                    install: { try await installer.install($0) })
            } catch {
                await service.shutdown()
                _ = await stopTransports()
                throw error
            }
        } else {
            control = nil
        }
        await shardHandle.setQualificationObserver {
            await actors.qualificationDidChange()
            await control?.qualificationDidChange()
        }
        // Filled exactly once before subscriptions/listeners start. Clearing it
        // during drain breaks the owned callback cycle.
        let confirmation = Mutex<RealtimeInterestCoordinator?>(nil)
        let coordinator = RealtimeInterestCoordinator(descriptor: handle.descriptor, transport: shardHandle, metrics: metrics,
            readHeads: { topics in
                try await DatabaseLoanObservationContext.$source.withValue(.realtimeRecoveryHead) {
                    try await heads.read(topics)
                }
            }, recovered: { values in
                try await registry.arrangeRealtimeRecoveryHeads(values)
            }, coverageReady: { values in
                guard let current = confirmation.withLock({ $0 }) else { return }
                await registry.realtimeCoverageReady(confirmations: values, confirms: { topic, value in
                    return current.confirms(topic: topic, confirmation: value)
                })
            }, coverageLost: { [weak registry] topics, cutoff in
                await registry?.invalidateRealtimeCoverage(topics: topics, registeredThrough: cutoff)
            })
        confirmation.withLock { $0 = coordinator }
        let journal: GatewayJournalRuntime
        do {
            journal = try await GatewayJournalRuntime.build(catalog: catalog, handle: handle, service: service,
                coordinator: coordinator, registry: registry, identity: identity)
        } catch {
            await service.shutdown(); _ = await stopTransports()
            throw error
        }
        journalInstallation.withLock { $0 = journal }
        ingress.start(coordinator: coordinator)
        let fanout = RealtimeFanoutDispatcher(transport: shardHandle, metrics: metrics)
        let publisher = ActorRealtimePublisher(interests: coordinator, fanout: fanout, topic: topic)
        let userInterests = SharedGroupEventWakeInterests(underlying: UserInterests(publisher: publisher))
        let stop: @Sendable () async -> Bool = {
            var success = true
            shutdownLogger.notice("Realtime component drain started", metadata: ["stage": "room_delivery"])
            for factory in actorFactories.values {
                await factory.shutdownRoomSubscriptionDelivery()
            }
            shutdownLogger.notice("Realtime component drain finished", metadata: ["stage": "room_delivery"])
            shutdownLogger.notice("Realtime component drain started", metadata: ["stage": "partition_control"])
            do { try await control?.shutdown() } catch { success = false }
            shutdownLogger.notice("Realtime component drain finished", metadata: ["stage": "partition_control", "drained": .string(String(success))])
            shutdownLogger.notice("Realtime component drain started", metadata: ["stage": "journal"])
            await journal.close()
            journalInstallation.withLock { $0 = nil }
            shutdownLogger.notice("Realtime component drain finished", metadata: ["stage": "journal"])
            shutdownLogger.notice("Realtime component drain started", metadata: ["stage": "shard_service"])
            await service.shutdown()
            shutdownLogger.notice("Realtime component drain finished", metadata: ["stage": "shard_service"])
            let transportsStopped = await stopTransports()
            confirmation.withLock { $0 = nil }
            metrics.registrations(0)
            return success && transportsStopped
        }
        do {
            await journal.start(publishes: ownsPublication)
            try await control?.start()
            try await coordinator.start()
        } catch {
            await userInterests.shutdown(); await coordinator.shutdown()
            await fanout.shutdown(); await ingress.shutdown()
            _ = await stop()
            throw error
        }
        await registry.configureRealtimeCoverageValidation(current: { kind, id in
            coordinator.currentConfirmation(kind: kind, id: id)
        }, confirms: { kind, id, value in
            coordinator.confirmsCurrent(kind: kind, id: id, confirmation: value)
        })
        await registry.configureUserSyncInterests(userInterests)
        await registry.configureLiveActivityBroker(publisher, routesLocalActivity: true)
        UserSyncWakeBroadcaster.shared.bind(publisher)
        let refresh = Task {
            var rosterBytes: Data?
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { break }
                do { rosterBytes = try await actor.reloadGatewayRoster(on: shardHandle, previous: rosterBytes) }
                catch { shutdownLogger.error("Gateway roster reload failed", metadata: ["error": "\(type(of: error))"]) }
                await registry.refreshAllObservedPresence()
            }
        }
        metrics.registrations(1)
        return GatewayActorRealtimeRuntime(publisher: publisher, metrics: metrics, userSyncWakeStore: userHead,
            userInterests: userInterests, coordinator: coordinator, fanout: fanout,
            ingress: ingress, stopTransport: stop, refresh: refresh, journal: journal, snapshot: {
                var value = await metrics.actorRealtimeMetricsSnapshot()
                value.transport = await shardHandle.metricsSnapshot()
                let pressure = await coordinator.pressureSnapshot()
                value.subscriptionControlActive = value.transport?.controlActive ?? 0
                value.subscriptionControlQueued = value.transport?.controlQueued ?? 0
                value.recoveryActive = pressure.recoveryInFlight
                value.recoveryQueued = pressure.recoveryQueued
                value.activationWaiters = pressure.activationWaiters
                value.desiredPartitions = pressure.partitions
                let leases = await control?.pressureSnapshot()
                value.installedPartitions = leases?.installed ?? 0
                value.partitionControlFailedTicks = leases?.failedTicks ?? 0
                if let proof = serviceQualification.snapshot() {
                    let remaining = ContinuousClock.now.duration(to: proof.validUntil).components
                    value.serviceQualified = 1
                    value.serviceQualificationRemainingSeconds = max(0,
                        Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
                }
                return value
            })
    }

    func actorRealtimeMetricsSnapshot() async -> ActorRealtimeMetricsSnapshot { await snapshot() }

    func closeRecoveryAdmission() async {
        refresh.cancel()
        await coordinator.closeAdmission()
    }

    func shutdown() async -> Bool {
        UserSyncWakeBroadcaster.shared.bind(nil)
        await closeRecoveryAdmission()
        await refresh.value
        await userInterests.shutdown()
        await coordinator.shutdown(); await fanout.shutdown(); await ingress.shutdown()
        return await stopTransport()
    }

    private actor PartitionInstallation {
        let service: RealtimeShardService
        let advertise: @Sendable ([RealtimeShardLeaseAdvertisement]) async throws -> Void
        let journal: @Sendable ([GatewayRealtimePartitionControl.Installed]) async throws -> Void
        var tokens: [Int: RealtimeShardToken] = [:]
        init(service: RealtimeShardService, journal: @escaping @Sendable ([GatewayRealtimePartitionControl.Installed]) async throws -> Void,
             advertise: @escaping @Sendable ([RealtimeShardLeaseAdvertisement]) async throws -> Void) {
            self.service = service; self.advertise = advertise; self.journal = journal
        }
        func install(_ values: [GatewayRealtimePartitionControl.Installed]) async throws {
            let current = Dictionary(uniqueKeysWithValues: values.map { ($0.lease.partitionID, $0.token) })
            for (id, token) in tokens where current[id] != token { await service.retire(token: token) }
            tokens = current
            for value in values {
                await service.install(token: value.token, deadline: value.deadline,
                    qualificationGeneration: value.qualificationGeneration)
            }
            // Sample after service installation; advertising must never extend
            // the service's conservative deadline.
            let now = ContinuousClock.now
            let advertisements = values.compactMap { value -> RealtimeShardLeaseAdvertisement? in
                let duration = now.duration(to: value.deadline).components
                let ms = duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000
                guard ms > 0 else { return nil }
                return .init(token: value.token, remainingLeaseMilliseconds: ms)
            }
            try await advertise(advertisements)
            try await journal(values)
        }
    }

    private struct RecoveryHeads: Sendable {
        let userRouter: StaticUserShardRouter
        let roomStoresByShard: [String: PostgresRealtimeRoomHeadReader]
        let userStoresByBucket: [String: PostgresUserSyncWakeStore]
        let metrics: ActorRealtimeMetrics
        func read(_ topics: [RealtimeTopic]) async throws -> [RealtimeTopic: RealtimeRecoveryHeadOutcome] {
            guard topics.count <= 128 else { throw RealtimeDirectoryError.invalidInput }
            var result: [RealtimeTopic: RealtimeRecoveryHeadOutcome] = [:]
            for (wireKind, metricKind) in [(RealtimeTopicKind.roomEvents, ActorRealtimeRouteQueryKind.roomEvents),
                (.userSync, .userSync), (.userPresence, .userPresence), (.roomTyping, .roomTyping)] {
                let selected = Array(Set(topics.filter { $0.kind == wireKind }))
                guard !selected.isEmpty else { continue }
                let start = ContinuousClock.now
                let values = await readKind(selected)
                var outcome: ActorRealtimeHeadReadResult = .success
                for value in values.values {
                    if case .unavailable(let reason) = value {
                        if reason == .dependency { outcome = .dependency }
                        else if outcome != .dependency && reason == .wrongOwner { outcome = .wrongOwner }
                        else if outcome == .success { outcome = .invalid }
                    }
                }
                metrics.headRead(kind: metricKind, result: outcome, topics: selected.count,
                    outcomes: Array(values.values), elapsed: start.duration(to: .now))
                result.merge(values) { _, next in next }
            }
            guard Set(result.keys) == Set(topics) else { throw RealtimeDirectoryError.corruptPersistenceState }
            return result
        }
        private func readKind(_ topics: [RealtimeTopic]) async -> [RealtimeTopic: RealtimeRecoveryHeadOutcome] {
            var result: [RealtimeTopic: RealtimeRecoveryHeadOutcome] = [:]
            var valid: [RealtimeTopic] = []
            for topic in topics {
                guard UUID(uuidString: topic.id) != nil else { result[topic] = .unavailable(.invalid); continue }
                valid.append(topic)
            }
            var roomTopicsByShard: [String: [RealtimeTopic]] = [:]
            for topic in valid where topic.kind == .roomEvents {
                guard roomStoresByShard[topic.owner.shardID] != nil else {
                    result[topic] = .unavailable(.wrongOwner)
                    continue
                }
                roomTopicsByShard[topic.owner.shardID, default: []].append(topic)
            }
            for (shardID, values) in roomTopicsByShard {
                guard let roomStore = roomStoresByShard[shardID] else { continue }
                do {
                    let heads = try await roomStore.heads(topics: values)
                    guard Set(heads.keys) == Set(values) else { throw RealtimeDirectoryError.corruptPersistenceState }
                    result.merge(heads) { _, next in next }
                } catch {
                    for topic in values { result[topic] = .unavailable(.dependency) }
                }
            }
            let userTopics = valid.filter { $0.kind == .userSync }
            var userReadsByBucket: [String: [RealtimeTopic]] = [:]
            do {
                let ids = try userTopics.map { UserID(uuid: try $0.id.requireUUID()) }
                let routes = try await userRouter.routes(for: ids)
                guard routes.count == userTopics.count else { throw RealtimeDirectoryError.corruptPersistenceState }
                for (topic, route) in zip(userTopics, routes) {
                    guard topic.owner.shardID == "user:" + route.bucket,
                          topic.owner.epoch == route.observedRouterEpoch,
                          userStoresByBucket[route.bucket] != nil else {
                        result[topic] = .unavailable(.wrongOwner); continue
                    }
                    userReadsByBucket[route.bucket, default: []].append(topic)
                }
            } catch {
                for topic in userTopics { result[topic] = .unavailable(.dependency) }
            }
            for (bucket, values) in userReadsByBucket {
                guard let userStore = userStoresByBucket[bucket] else { continue }
                do {
                    let heads = try await userStore.highWatermarks(userIDs: try values.map { UserID(uuid: try $0.id.requireUUID()) })
                    for topic in values {
                        if let head = heads[UserID(uuid: try topic.id.requireUUID())] { result[topic] = .available(head) }
                        else { result[topic] = .unavailable(.dependency) }
                    }
                } catch {
                    for topic in values { result[topic] = .unavailable(.dependency) }
                }
            }
            for topic in valid where topic.kind == .userPresence || topic.kind == .roomTyping { result[topic] = .available(0) }
            return result
        }
    }

    private struct UserInterests: GroupEventWakeInterestManaging {
        let publisher: ActorRealtimePublisher
        func activate(roomID: RoomID) async throws { try await publisher.activateUser(userID: UserID(roomID.rawValue)) }
        func deactivate(roomID: RoomID) async {
            if let user = try? UserID(roomID.rawValue) { await publisher.deactivateUser(userID: user) }
        }
    }
}
