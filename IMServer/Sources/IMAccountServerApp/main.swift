import IMServerApplication
import IMServerContracts
import FluentPostgresDriver
import Foundation
import FluentKit
import Logging
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import IMCore
import IMActorApplication
import IMActorContracts
import IMServer
import IMServerInfrastructure
import IMServerHTTP
import NIOCore
import NIOPosix
import Vapor

@main
enum IMAccountServerApp {
    static func main() async {
        do { try ServiceLogging.bootstrap() }
        catch {
            FileHandle.standardError.write(Data("Invalid IM_LOG_LEVEL; expected a swift-log level.\n".utf8))
            exit(EXIT_FAILURE)
        }
        let logger = Logger(label: "im.account")
        do {
            try await withLogger(logger) { scopedLogger in
                try await run(logger: scopedLogger)
            }
        } catch {
            logger.error("IM account startup or shutdown failed", metadata:
                SafeLogMetadata.failure(error, stage: "account_lifecycle"))
            exit(EXIT_FAILURE)
        }
    }

    private static func run(logger: Logger) async throws {
        ProcessTerminationSignal.install()
        let storage: FixedShardSources
        let configuration: AccountRuntimeConfiguration
        let resourceConfiguration: ResourceRuntimeConfiguration?
        do {
            configuration = try AccountRuntimeConfiguration(environment: ProcessRuntimeEnvironment())
            storage = configuration.fixedStorage
            resourceConfiguration = try ResourceRuntimeConfiguration(environment: ProcessRuntimeEnvironment())
        } catch {
            throw StagedOperationalError(stage: "account_configuration", error: error)
        }
        let singletonEventLoops = Array(MultiThreadedEventLoopGroup.singleton.makeIterator())
        let ownedEventLoops: MultiThreadedEventLoopGroup?
        let applicationEventLoops: any EventLoopGroup
        let databaseEventLoops: [any EventLoop]
        if singletonEventLoops.count >= configuration.databasePolicy.eventLoopThreads {
            ownedEventLoops = nil
            applicationEventLoops = MultiThreadedEventLoopGroup.singleton
            databaseEventLoops = Array(singletonEventLoops.prefix(configuration.databasePolicy.eventLoopThreads))
        } else {
            let group = MultiThreadedEventLoopGroup(
                numberOfThreads: configuration.databasePolicy.eventLoopThreads
            )
            ownedEventLoops = group
            applicationEventLoops = group
            databaseEventLoops = Array(group.makeIterator())
        }
        let resources = DatabaseResources(eventLoopGroup: applicationEventLoops, logger: logger)
        let app: Application
        do {
            app = try await HTTPService.makeApplication(
                host: configuration.listener.host,
                port: configuration.listener.port,
                eventLoopGroup: applicationEventLoops
            )
        } catch {
            try? await resources.shutdown()
            try? await ownedEventLoops?.shutdownGracefully()
            throw StagedOperationalError(stage: "account_http_application", error: error)
        }
        RedactedHTTPMiddlewareConfiguration.install(on: app)
        let runtimeTasks = RuntimeTaskSupervisor()
        let passwordWorker = PasswordHashWorker()
        var roomActor: RoomActorApplication?
        var accountWakeFanout: RealtimeFanoutDispatcher?
        var accountWakeShardService: RealtimeShardService?
        var resourceProfileRuntime: ResourceProfilePresentationService?
        var resourceStorage: ResourceStorageAssembly?
        var stage = "account_composition"
        do {
            let primaryConnectionsPerEventLoop = max(1, configuration.databasePolicy.maximumConnectionsPerEventLoop - 1)
            resources.databases.use(
                try postgresDatabaseConfiguration(
                    url: configuration.databaseURL,
                    policy: configuration.databasePolicy,
                    connectionsPerEventLoop: primaryConnectionsPerEventLoop
                ),
                as: .psql
            )
            guard databaseEventLoops.count == configuration.databasePolicy.eventLoopThreads else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let databasePool = try EventLoopDatabasePool(
                databases: resources.databases, logger: logger,
                identifier: .psql,
                eventLoops: databaseEventLoops
            )
            for eventLoopDatabase in databasePool.eventLoopDatabases {
                try await PostgresSessionReadiness.verify(
                    database: eventLoopDatabase,
                    policy: configuration.databasePolicy
                )
            }
            let database: any Database = databasePool.database
            try await SchemaReadiness.verify(database: database)
            app.serverConfiguration.hostname = configuration.listener.host
            app.serverConfiguration.port = configuration.listener.port
            app.middleware.use(AccountEdgeAuthenticationMiddleware(secret: configuration.edgeAuthorizationSecret))
            let edgeClientRateLimiter = InMemoryAccountEdgeClientRateLimiter(
                policy: configuration.edgeClientRateLimit,
                key: configuration.edgeClientRateLimitKey
            )
            app.middleware.use(AccountEdgeClientRateLimitMiddleware(
                limiter: edgeClientRateLimiter,
                limitedPaths: [
                    "/api/account-auth/password/register",
                    "/api/account-auth/password/assertion",
                    "/api/account-auth/password/change",
                    "/api/account-auth/password/recovery-code",
                    "/api/account-auth/password/recover",
                    "/api/device-credentials",
                    "/api/device-credentials/refresh",
                    VaporDeviceRevocationCapabilityRoutes.path,
                    VaporDeviceRegistrationCancellationRoutes.path,
                    VaporPushNotificationResolveRoutes.path,
                ]
            ))

            let assertionIssuer = try HMACAccountAssertionIssuer(rawKey: configuration.accountAssertionKey)
            let credentials = try PostgresDeviceCredentialService(
                database: database,
                tokenHMACKey: configuration.accessTokenKey,
                replayEnvelopeKey: configuration.replayEnvelopeKey,
                registrationPolicy: configuration.deviceRegistrationPolicy
            )
            let authenticator = PostgresGatewayAuthenticator(
                database: database,
                tokenKey: configuration.accessTokenKey,
                verificationKeys: configuration.accessTokenVerificationKeys
            )
            let authenticatedAccountRoutes = app
                .grouped(AuthenticatedAccountMiddleware(authenticator: authenticator))
                .grouped(AuthenticatedAccountRateLimitMiddleware(limiter: edgeClientRateLimiter))
            let passwordAttemptLimiter = PostgresPasswordLoginAttemptLimiter(
                database: database, policy: configuration.passwordLoginRateLimit
            )
            await runtimeTasks.start("account_password_attempt_retention") {
                while !Task.isCancelled {
                    do {
                        _ = try await passwordAttemptLimiter.purgeExpired(limit: 1_000)
                    } catch is CancellationError {
                        break
                    } catch {
                        ServiceLogging.logWorkerFailure(logger,
                            worker: "account_password_attempt_retention", error: error)
                    }
                    do { try await sleep(for: .seconds(60)) } catch { break }
                }
            }
            var databasesByURL: [String: any Database] = [configuration.databaseURL: database]
            let allExternalURLs = Set(storage.rooms.map(\.databaseURL) + storage.users.map(\.databaseURL))
                .subtracting([configuration.databaseURL])
                .sorted()
            for (index, externalURL) in allExternalURLs.enumerated() {
                let externalID = DatabaseID(string: "account-shard-pool-\(index)")
                resources.databases.use(
                    try postgresDatabaseConfiguration(url: externalURL, policy: configuration.databasePolicy),
                    as: externalID
                )
                let externalPool = try EventLoopDatabasePool(
                    databases: resources.databases, logger: logger,
                    identifier: externalID, eventLoops: databaseEventLoops
                )
                for eventLoopDatabase in externalPool.eventLoopDatabases {
                    try await PostgresSessionReadiness.verify(
                        database: eventLoopDatabase,
                        policy: configuration.databasePolicy
                    )
                }
                try await SchemaReadiness.verify(database: externalPool.database)
                databasesByURL[externalURL] = externalPool.database
            }
            var roomDatabases: [String: any Database] = [:]
            var shardRouterEntries: [(shardID: String, databaseKey: String, database: any Database)] = []
            for roomShard in storage.rooms {
                guard let shardDB = databasesByURL[roomShard.databaseURL] else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                roomDatabases[roomShard.shardID] = shardDB
                shardRouterEntries.append((roomShard.shardID, roomShard.databaseURL, shardDB))
            }
            let socialUserRegistry = try StaticUserShardStorageRegistry(locations: storage.users.map { userShard in
                guard let userDB = databasesByURL[userShard.databaseURL] else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                return try .init(bucket: userShard.bucket, database: userDB, schema: userShard.schema)
            })
            let coLocatedControlBuckets = Set(storage.users.filter { $0.databaseURL == configuration.databaseURL }.map(\.bucket))
            // Partition the existing coordination budget N: the outer direct
            // pair-route transaction gets 1 dedicated connection per EventLoop;
            // all general and nested coordination work shares `.psql`'s N-1 budget.
            // Route waiters cannot consume identity/authorization/projection capacity.
            let socialCoordinationPool = databasePool
            let directPairRouteID = DatabaseID(string: "account-direct-pair-route")
            resources.databases.use(try postgresDatabaseConfiguration(url: configuration.databaseURL, policy: configuration.databasePolicy,
                connectionsPerEventLoop: 1), as: directPairRouteID)
            let directPairRoutePool = try EventLoopDatabasePool(databases: resources.databases, logger: logger, identifier: directPairRouteID, eventLoops: databaseEventLoops)
            for member in directPairRoutePool.eventLoopDatabases {
                try await PostgresSessionReadiness.verify(database: member, policy: configuration.databasePolicy)
            }
            let socialRouteFence = try PostgresUserShardRouter(database: socialCoordinationPool.database, buckets: storage.userBuckets)
            let socialProjectionDelivery = PostgresUserShardProjectionDelivery(
                registry: socialUserRegistry,
                routeFence: socialRouteFence,
                batchRouteFence: socialRouteFence,
                coLocatedControlBuckets: coLocatedControlBuckets
            )
            let identityReader = PostgresDirectRoomIdentityReader(database: socialCoordinationPool.database)
            var bootstrapOwners: [String: RoomBootstrapDomainExecutor] = [:]
            for roomShard in storage.rooms {
                guard let shardDB = roomDatabases[roomShard.shardID] else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                bootstrapOwners[roomShard.shardID] = try RoomBootstrapDomainExecutor(
                    shardID: roomShard.shardID,
                    direct: PostgresDirectMessagingStore(
                        database: shardDB,
                        identityReader: identityReader,
                        projectionDelivery: socialProjectionDelivery
                    ),
                    group: PostgresGroupMessagingStore(database: shardDB),
                    capacityProfile: configuration.capacityProfile
                )
            }
            let frozenBootstrapOwners = bootstrapOwners
            let groupCreationBootstrap = ActorCreationBootstrapPort(execute: { request, deadline in
                guard ContinuousClock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
                let shard: String = switch request {
                case .provenDirect(let value): value.roomShardID
                case .provenDirectRecovery(let value): value.roomShardID
                case .provenGroup(let value): value.placement.roomShardID
                }
                guard let owner = frozenBootstrapOwners[shard] else {
                    throw RoomCallFailure.notAccepted(.unavailable)
                }
                return try await owner.execute(request)
            }, stage: { placement, page, deadline in
                guard ContinuousClock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
                guard let owner = frozenBootstrapOwners[placement.roomShardID] else {
                    throw RoomCallFailure.notAccepted(.unavailable)
                }
                try await owner.stage(intent: placement, page: page)
            })
            let groupCreationOperations = try PostgresGroupCreationOperationStore(
                database: database,
                roomShardIDs: storage.groupRoomShardIDs,
                ownerDatabases: roomDatabases,
                bootstrap: groupCreationBootstrap,
                capacityProfile: configuration.capacityProfile
            )
            VaporGroupCreationOperationRoutes(authenticator: authenticator, store: groupCreationOperations).register(on: authenticatedAccountRoutes)
            let directPairRouter = PostgresRoomShardRouter(controlDatabase: directPairRoutePool.database, shardDatabases: shardRouterEntries)
            let directRoomOperations = try PostgresDirectRoomOperationStore(
                database: database,
                routes: directPairRouter,
                roomShardIDs: storage.directRoomShardIDs,
                bootstrap: groupCreationBootstrap
            )
            VaporDirectRoomOperationRoutes(authenticator: authenticator, store: directRoomOperations).register(on: authenticatedAccountRoutes)
            let roomRouter = PostgresRoomShardRouter(controlDatabase: database, shardDatabases: shardRouterEntries)
            let actorConfiguration = try RoomActorApplicationConfiguration(
                environment: ProcessRuntimeEnvironment(), hostsRooms: false,
                configuredShardIDs: storage.roomShardIDs)
            guard let placement = actorConfiguration.policyPlacement else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            try await PostgresPolicyDeploymentPlacementStore(database: database).require(
                PolicyOwnerPlacement(placement))
            let actor = try await RoomActorApplication.start(
                configuration: actorConfiguration,
                roomShardResolver: { try await roomRouter.route(for: $0).shardID }
            )
            roomActor = actor
            if !actor.realtimeDiscoveryPeers.isEmpty, !actorConfiguration.allowedRealtimeOwnerNodeIDs.isEmpty {
                let wakeServiceID = actorConfiguration.signer.serviceID.rawValue
                let localPeer = actor.realtimeDiscoveryPeers.first {
                    $0.serviceID == wakeServiceID
                        && $0.address == actorConfiguration.address
                        && $0.port == actorConfiguration.port
                }
                let wakeNodeID = localPeer?.nodeID ?? wakeServiceID
                let wakeIdentity = GatewayRealtimeIdentity(
                    nodeID: wakeNodeID,
                    serviceID: wakeServiceID,
                    incarnationID: actor.callerIncarnation
                )
                let wakeQualification = try ActorServiceQualification(localNodeID: wakeNodeID)
                let wakeService = RealtimeShardService(
                    qualification: wakeQualification,
                    metrics: nil,
                    send: { _, _ in .closed }
                )
                let wakeTransport = try await actor.makeRealtimeShardTransport(
                    identity: wakeIdentity,
                    serving: wakeService,
                    serviceOwnerAccess: actorConfiguration.realtimeServiceOwnerAccess,
                    discoveryPeers: actor.realtimeDiscoveryPeers,
                    serviceQualification: wakeQualification,
                    allowedOwnerNodeIDs: actorConfiguration.allowedRealtimeOwnerNodeIDs
                )
                let wakeFanout = RealtimeFanoutDispatcher(transport: wakeTransport)
                let staticUserRouter = try StaticUserShardRouter(buckets: storage.userBuckets)
                let wakePublisher = ClusterUserSyncWakePublisher(fanout: wakeFanout) { kind, id in
                    let routes = try await staticUserRouter.routes(for: [UserID(id)])
                    guard let route = routes.first, routes.count == 1 else {
                        throw RealtimeDirectoryError.wrongOwner
                    }
                    return try .init(
                        kind: kind,
                        id: id,
                        owner: .init(shardID: "user:" + route.bucket, epoch: route.observedRouterEpoch)
                    )
                }
                accountWakeShardService = wakeService
                accountWakeFanout = wakeFanout
                UserSyncWakeBroadcaster.shared.bind(wakePublisher)
            }
            let policies = try await actor.policyMutationExecutor()
            let socialOperations = PostgresSocialRelationshipStore(database: database,
                projectionDelivery: socialProjectionDelivery, policyOwners: policies)
            let accountPreferenceOperations = PostgresAccountPreferenceOperationStore(database: database,
                projectionDelivery: socialProjectionDelivery, policyOwners: policies)
            VaporSocialOperationRoutes(authenticator: authenticator, store: socialOperations).register(on: authenticatedAccountRoutes)
            VaporFavoriteRoutes(authenticator: authenticator, store: PostgresAccountFavoriteStore(database: database)).register(on: authenticatedAccountRoutes)
            VaporAccountPreferenceOperationRoutes(authenticator: authenticator, store: accountPreferenceOperations).register(on: authenticatedAccountRoutes)
            let forwardPlanWake = ForwardPlanWakeSignal()
            let forwardPlans=ForwardPlanService(store:.init(database:database),
                port:.init(router:roomRouter,rooms:.init(directory:actor.commands)),
                wakeSignal:forwardPlanWake)
            VaporForwardPlanRoutes(authenticator:authenticator,service:forwardPlans).register(on:authenticatedAccountRoutes)
            await runtimeTasks.start("forward_plan_recovery") {
                var cadence = AdaptiveWorkerCadence(minimumIntervalMilliseconds: 200, maximumIdleIntervalMilliseconds: 5_000)
                while !Task.isCancelled {
                    var didWork = false
                    do { didWork = try await forwardPlans.runOnce(limit:16) > 0 }
                    catch is CancellationError { break }
                    catch { ServiceLogging.logWorkerFailure(logger,worker:"forward_plan_recovery",error:error) }
                    await forwardPlanWake.wait(upTo: cadence.delayAfterPass(didWork: didWork))
                }
            }
            if let resourceConfiguration {
                let backendConfiguration = try ResourceBackendConfiguration(environment: ProcessRuntimeEnvironment(), defaultDirectory: resourceConfiguration.rootDirectory)
                let storageAssembly = try await ResourceStorageAssembly.build(configuration: backendConfiguration,
                    environment: ProcessRuntimeEnvironment())
                resourceStorage = storageAssembly
                var transportValues: [any UploadTransport] = []
                var rootUploadRoutesRegistered = false
                for entry in backendConfiguration.entries {
                    let binding = try entry.binding
                    switch entry.providerKind {
                    case .local:
                        guard let path = entry.directory else { throw ResourceProviderError.configurationInvalid }
                        let directory = URL(fileURLWithPath: path, isDirectory: true)
                        let isDefaultDirectory = directory.standardizedFileURL == resourceConfiguration.rootDirectory
                        let base = isDefaultDirectory ? resourceConfiguration.publicBaseURL :
                            resourceConfiguration.publicBaseURL.appendingPathComponent("api/resource-backends")
                                .appendingPathComponent(entry.id).appendingPathComponent(String(entry.revision))
                        let uploadProvider = try LocalFilesystemMediaProvider(rootDirectory: directory,
                            targetBaseURL: base, signingKey: resourceConfiguration.signingKey)
                        try await uploadProvider.prepare()
                        let routes = try VaporLocalFilesystemMediaRoutes(provider: uploadProvider,
                            publicBaseURL: base, maximumUploadBytes: resourceConfiguration.maximumBytes)
                        if isDefaultDirectory {
                            if !rootUploadRoutesRegistered { routes.register(on: app); rootUploadRoutesRegistered = true }
                        }
                        else { routes.register(on: app.grouped("api", "resource-backends", .constant(entry.id), .constant(String(entry.revision)))) }
                        transportValues.append(LocalResourceUploadTransport(binding: binding, provider: uploadProvider))
                    case .oss:
                        guard let client = storageAssembly.ossClients[binding] else { throw ResourceProviderError.configurationInvalid }
                        transportValues.append(OSSUploadTransport(client: client))
                    }
                }
                let configuredTransports = transportValues
                let resourceRegistry = storageAssembly.registry
                let resourceDelivery = try SignedResourceDelivery(registry: resourceRegistry,
                    baseURL: resourceConfiguration.publicBaseURL, keyID: "local-v1", keys: ["local-v1": resourceConfiguration.signingKey])
                VaporResourceByteRoutes(delivery: resourceDelivery, logger: logger).register(on: app)
                let mediaProvider = try BoundMediaProvider(database: database, registry: resourceRegistry,
                    delivery: resourceDelivery, transports: configuredTransports)
                try await mediaProvider.verifyReferencedBindings()
                var mediaProvidersByURL: [String: BoundMediaProvider] = [configuration.databaseURL: mediaProvider]
                for (url, shardDB) in databasesByURL where url != configuration.databaseURL {
                    let shardProvider = try BoundMediaProvider(database: shardDB, registry: resourceRegistry,
                        delivery: resourceDelivery, transports: configuredTransports)
                    try await shardProvider.verifyReferencedBindings()
                    mediaProvidersByURL[url] = shardProvider
                }
                let mediaOwners: [String: MessageMediaOwner] = Dictionary(uniqueKeysWithValues: storage.rooms.compactMap { roomShard in
                    guard let shardDB = roomDatabases[roomShard.shardID],
                          let shardProvider = mediaProvidersByURL[roomShard.databaseURL] else { return nil }
                    return (roomShard.shardID, MessageMediaOwner(database: shardDB, provider: shardProvider))
                })
                let resourceRouter = ResourceHomeRouter(controlDatabase: database, rooms: roomRouter,
                    ownerDatabases: roomDatabases, authorization: .init(directory: actor.commands))
                let imageWorkerPath = ProcessInfo.processInfo.environment["IM_RESOURCE_IMAGE_WORKER"]
                    ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                        .appendingPathComponent("IMResourceImageWorker").path
                let transformer: LocalResourceTransformer?
                if FileManager.default.isExecutableFile(atPath: imageWorkerPath) {
                    transformer = try .init(executable: URL(fileURLWithPath: imageWorkerPath),
                        temporaryDirectory: resourceConfiguration.rootDirectory.appendingPathComponent("processing"))
                } else { transformer = nil }
                if let transformer { try await transformer.verifyReadiness() }
                let mediaProbe = try LocalResourceMediaProbe(
                    executable: ProcessInfo.processInfo.environment["IM_RESOURCE_FFPROBE"].map { URL(fileURLWithPath: $0) } ?? LocalResourceMediaProbe.defaultExecutable,
                    temporaryDirectory: resourceConfiguration.rootDirectory.appendingPathComponent("media-processing"), maximumBytes: resourceConfiguration.maximumBytes)
                try await mediaProbe.verifyReadiness()
                let resourceScanner = try await ResourceScannerAssembly.build(configuration: resourceConfiguration)
                let scanWake = ResourceScanWakeSignal()
                let resourceService = try ResourceService(resolve: { home, usage, user, device in
                    try await resourceRouter.resolve(home: home, usage: usage, actorUserID: user, deviceID: device)
                }, registry: resourceRegistry,
                    transports: configuredTransports,
                    maximumBytes: resourceConfiguration.maximumBytes, supportsAvatars: transformer != nil,
                    maximumImageBytes: transformer == nil ? nil : LocalResourceTransformer.maximumInputBytes,
                    onUploadPublished: { Task { await scanWake.signal() } },
                    allocate: { binding in
                        return try storageAssembly.allocate(binding: binding)
                    })
                VaporResourceRoutes(authenticator: authenticator, service: resourceService).register(on: authenticatedAccountRoutes)
                VaporRoomResourceDirectoryRoutes(authenticator: authenticator,
                    service: try .init(authorization: .init(directory: actor.commands),
                        signingKey: resourceConfiguration.signingKey)).register(on: authenticatedAccountRoutes)
                let resourceProfiles = ResourceProfilePresentationService(controlDatabase: database,
                    authorization: .init(directory: actor.commands), avatars: .init(delivery: resourceDelivery))
                resourceProfileRuntime = resourceProfiles
                VaporProfilePresentationBatchRoutes(authenticator: authenticator, service: resourceProfiles).register(on: authenticatedAccountRoutes)
                let groupAvatars = ResourceGroupAvatarPresentationService(controlDatabase: database,
                    rooms: roomRouter, ownerDatabases: roomDatabases, authorization: .init(directory: actor.commands),
                    avatars: .init(delivery: resourceDelivery))
                VaporGroupAvatarPresentationRoutes(authenticator: authenticator, service: groupAvatars).register(on: authenticatedAccountRoutes)
                let groupAvatarCommands = ResourceGroupAvatarCommandService(controlDatabase: database,
                    administration: .init(directory: actor.commands))
                VaporGroupAvatarCommandRoutes(authenticator: authenticator, service: groupAvatarCommands).register(on: authenticatedAccountRoutes)
                VaporGroupAvatarRecoveryRoutes(authenticator: authenticator, service: groupAvatarCommands).register(on: authenticatedAccountRoutes)
                let importSources = ResourceImportSourceResolver(controlDatabase: database, rooms: roomRouter,
                    ownerDatabases: roomDatabases, authorization: .init(directory: actor.commands),
                    avatarAuthorization: { key, media, variant, user, device in
                        _ = try await resourceProfiles.authorizeAvatarImport(key: key, mediaID: media, variantID: variant,
                            actorUserID: user, deviceID: device)
                    })
                let importStore = PostgresResourceImportStore(resolve: { home, usage, user, device in
                    try await resourceRouter.resolve(home: home, usage: usage, actorUserID: user, deviceID: device)
                }, sources: importSources, recoveryDatabases: databasesByURL)
                let resourceImports = ResourceImportService(resources: resourceService, resolve: { home, usage, user, device in
                    try await resourceRouter.resolve(home: home, usage: usage, actorUserID: user, deviceID: device)
                }, persistence: importStore, registry: resourceRegistry, transports: configuredTransports)
                VaporResourceImportRoutes(authenticator: authenticator, service: resourceImports).register(on: authenticatedAccountRoutes)

                let mediaDownloads = RoomRefMediaDownloadClient(
                    local: .init(store: PostgresMediaStore(database: database), provider: mediaProvider),
                    rooms: roomRouter, owners: mediaOwners, controlDatabase: database,
                    authorization: .init(directory: actor.commands)
                )
                VaporMediaEdgeRoutes(
                    authenticator: authenticator,
                    handler: .init(resolver: mediaDownloads)
                ).register(on: authenticatedAccountRoutes)
                let variants = transformer.map { transformer in
                    ResourceVariantProcessor(database: database, registry: resourceRegistry, transformer: transformer,
                        allocate: { binding in
                            return try storageAssembly.allocate(binding: binding)
                        })
                }
                let scanner = try MediaScanWorker(store: PostgresMediaScanStore(database: database),
                    provider: PlacementMediaScanner(database: database, registry: resourceRegistry,
                        scanner: resourceScanner, variants: variants, mediaProbe: mediaProbe), leaseDuration: 300)
                let purger = try MediaPurgeWorker(store: PostgresMediaPurgeStore(database: database),
                    provider: PlacementMediaPurger(database: database, registry: resourceRegistry,
                        uploads: mediaProvider))
                let recovery = ResourceRecoveryWorker(database: database, service: resourceService)
                let stagingCleanup = ResourceStagingCleanupWorker(database: database, service: resourceService)
                // MediaRetentionWorker 统一由单活网关维护回路执行，避免双进程重复扫描同一媒体表；
                // 各资源持久队列采用独立自适应退避循环，空闲期指数退避至 5s，繁忙期立即以 200ms 排空。
                let maintenance: [(String, @Sendable () async throws -> Bool)] = [
                    ("resource_recovery", { try await recovery.runOnce(limit: 16) > 0 }),
                    ("resource_staging_cleanup", { try await stagingCleanup.runOnce(limit: 16) > 0 }),
                    ("resource_import", { try await resourceImports.runOnce(ownerID: configuration.databaseURL, limit: 16) > 0 }),
                    ("resource_scan", { try await scanner.runOnce(limit: 16).claimedCount > 0 }),
                    ("resource_purge", { try await purger.runOnce(limit: 16).claimedCount > 0 })
                ]
                for (worker, runOnce) in maintenance {
                    await runtimeTasks.start(worker) {
                        var cadence = AdaptiveWorkerCadence(minimumIntervalMilliseconds: 200, maximumIdleIntervalMilliseconds: 5_000)
                        while !Task.isCancelled {
                            var didWork = false
                            do { didWork = try await runOnce() }
                            catch is CancellationError { break }
                            catch { ServiceLogging.logWorkerFailure(logger, worker: worker, error: error) }
                            let delay = cadence.delayAfterPass(didWork: didWork)
                            do {
                                if worker == "resource_scan" {
                                    try await scanWake.wait(for: delay)
                                } else {
                                    try await sleep(for: delay)
                                }
                            } catch { break }
                        }
                    }
                }
                logger.notice("IM resource edge enabled")
            }
            VaporDeviceCredentialRoutes(assertionVerifier: assertionIssuer, issuer: credentials).register(on: app)
            VaporDeviceRevocationCapabilityRoutes(
                service: PostgresDeviceSessionService(database: database)
            ).register(on: app)
            VaporDeviceRegistrationCancellationRoutes(
                service: PostgresDeviceRegistrationCancellationService(database: database)
            ).register(on: app)
            let pushEndpoints = PostgresPushDeviceEndpointStore(database: database, envelopeKey: configuration.pushEndpointEnvelopeKey)
            VaporPushEndpointRoutes(authenticator: authenticator, store: pushEndpoints).register(on: authenticatedAccountRoutes)
            VaporPushIntentRoutes(authenticator: authenticator, store: pushEndpoints).register(on: authenticatedAccountRoutes)
            VaporPushNotificationResolveRoutes(
                authenticator: pushEndpoints,
                resolver: PostgresPushNotificationResolver(database: database)
            ).register(on: app)
            VaporDeviceSessionRoutes(
                authenticator: authenticator,
                sessions: PostgresDeviceSessionService(database: database)
            ).register(on: authenticatedAccountRoutes)
            VaporPublicIdentityRoutes(
                authenticator: authenticator,
                directory: PostgresPublicIdentityDirectory(
                    database: database,
                    policy: configuration.publicIdentityLookupRateLimit
                )
            ).register(on: authenticatedAccountRoutes)
            let profileUpdateStore = PostgresProfileUpdateStore(database: database)
            VaporPersonalPreferenceRecoveryRoutes(authenticator:authenticator,administration:RoomRefAdministrationClient(directory:actor.commands)).register(on:authenticatedAccountRoutes)
            VaporMessageMutationOperationRoutes(authenticator:authenticator,messages:RoomRefMessagingClient(directory:actor.commands,callTimeout:try .init(10_000))).register(on:authenticatedAccountRoutes)
            VaporGroupCapabilityRoutes(authenticator:authenticator,rooms:RoomRefAdministrationClient(directory:actor.commands)).register(on:authenticatedAccountRoutes)
            VaporMembershipOperationRoutes(authenticator:authenticator,rooms:RoomRefAdministrationClient(directory:actor.commands)).register(on:authenticatedAccountRoutes)
            VaporMemberAdministrationRoutes(authenticator:authenticator,rooms:RoomRefAdministrationClient(directory:actor.commands)).register(on:authenticatedAccountRoutes)
            VaporMessageModerationRoutes(authenticator:authenticator,rooms:RoomRefAdministrationClient(directory:actor.commands)).register(on:authenticatedAccountRoutes)
            VaporReadReceiptRecoveryRoutes(authenticator:authenticator,queries:RoomRefQueryClient(directory:actor.commands)).register(on:authenticatedAccountRoutes)
            VaporProfileUpdateRoutes(
                authenticator: authenticator,
                profiles: .init(store: profileUpdateStore, reader: profileUpdateStore)
            ).register(on: authenticatedAccountRoutes)
            VaporProfilePresentationRoutes(
                authenticator: authenticator,
                presentations: RoomRefProfilePresentationClient(
                    aliases: PostgresProfilePresentationStore(database: database),
                    directory: actor.commands
                ), authorizedProfiles: resourceProfileRuntime
            ).register(on: authenticatedAccountRoutes)
            let invitationOperations=RoomRefAdministrationClient(directory:actor.commands)
            let invitationCoordinator = ActorInvitationCoordinator(
                controlDatabase: database,
                room: .init(directory: actor.commands),
                operations:.init(baseline:{ input,deadline in try await invitationOperations.groupInvitationBaseline(input,deadline:deadline) },
                    admit:{ input,deadline in try await invitationOperations.admitGroupInvitation(input,deadline:deadline) },
                    submit:{ input,deadline in try await invitationOperations.submitGroupInvitation(input,deadline:deadline) },
                    recover:{ input,deadline in try await invitationOperations.recoverGroupInvitation(input,deadline:deadline) }),
                secretIssuer: try .init(rawKey: configuration.groupInviteTokenHMACKey))
            let inviteRecovery = GroupInviteCreationRecoveryWorker(
                jobs: PostgresGroupInviteDirectory(database: database),
                coordinator: invitationCoordinator,
                deadline: { .now + .seconds(10) })
            await runtimeTasks.start("invite_creation_recovery") {
                var cadence = AdaptiveWorkerCadence(
                    minimumIntervalMilliseconds: 1_000,
                    maximumIdleIntervalMilliseconds: 10_000
                )
                while !Task.isCancelled {
                    var didWork = false
                    do {
                        let report = try await inviteRecovery.runOnce(limit: cadence.claimLimit(configuredLimit: 8))
                        didWork = report.attempted > 0
                        if report.paused > 0 {
                            logger.error("IM invite creation recovery paused; inspect control recovery reasons", metadata: ["paused": "\(report.paused)"])
                        } else if report.deferred > 0 {
                            logger.warning("IM invite creation recovery deferred", metadata: ["deferred": "\(report.deferred)"])
                        }
                    } catch is CancellationError { break }
                    catch { ServiceLogging.logWorkerFailure(logger, worker: "invite_creation_recovery", error: error) }
                    do { try await sleep(for: cadence.delayAfterPass(didWork: didWork)) } catch { break }
                }
            }
            let joinQuotaRecovery = GroupJoinQuotaRecoveryWorker(
                controlDatabase: database, coordinator: invitationCoordinator,
                deadline: { .now + .seconds(10) })
            await runtimeTasks.start("join_quota_recovery") {
                var cadence = AdaptiveWorkerCadence(
                    minimumIntervalMilliseconds: 1_000,
                    maximumIdleIntervalMilliseconds: 10_000
                )
                while !Task.isCancelled {
                    var didWork = false
                    do {
                        let report = try await joinQuotaRecovery.runOnce(limit: cadence.claimLimit(configuredLimit: 8))
                        didWork = report.attempted > 0
                        if report.deferred > 0 {
                            logger.warning("IM join quota recovery deferred", metadata: ["deferred": "\(report.deferred)"])
                        }
                    } catch is CancellationError { break }
                    catch { ServiceLogging.logWorkerFailure(logger, worker: "join_quota_recovery", error: error) }
                    do { try await sleep(for: cadence.delayAfterPass(didWork: didWork)) } catch { break }
                }
            }
            VaporGroupInvitationOperationRoutes(authenticator:authenticator,coordinator:invitationCoordinator).register(on:authenticatedAccountRoutes)
            let groupInvitations = ActorGroupInvitationClient(coordinator: invitationCoordinator)
            VaporGroupInvitationRoutes(
                authenticator: authenticator,
                invitations: groupInvitations
            ).register(on: authenticatedAccountRoutes)
            PasswordLifecycleRoutes(service: PasswordLifecycleService(database: database, passwords: passwordWorker,
                limiter: passwordAttemptLimiter,
                recoveryKey: configuration.accessTokenKey)).register(on: app)
            PasswordAccountRoutes(
                store: PostgresPasswordAccountStore(database: database),
                assertionIssuer: assertionIssuer,
                passwords: passwordWorker,
                loginAttemptLimiter: passwordAttemptLimiter
            ).register(on: app)
            app.get("healthz") { _ -> Response in
                Response(status: .ok, headers: [.cacheControl: "no-store"], body: .init(string: "ok"))
            }
            stage = "account_http_runtime"
            try await HTTPService.withRunning(app, logger: logger,
                waitForShutdown: ProcessTerminationSignal.wait) { shutdown in
                logger.notice("IM account service bound", metadata: ["host": "\(configuration.listener.host)", "port": "\(configuration.listener.port)"])
                await shutdown.wait()
            }
            stage = "account_shutdown"
            await runtimeTasks.cancelAndWait(logger: logger)
            try await passwordWorker.shutdown()
            try await app.shutdown()
            await resourceProfileRuntime?.close()
            await resourceStorage?.shutdown()
            resourceStorage = nil
            UserSyncWakeBroadcaster.shared.bind(nil)
            await accountWakeFanout?.shutdown()
            await accountWakeShardService?.shutdown()
            guard try await actor.stop(deadline: .now + actor.configuration.drainTimeout.duration) else {
                logger.critical("IM account room actor drain exceeded its shutdown deadline",
                    metadata: SafeLogMetadata.drainTimeout(stage: "account_actor_shutdown"))
                exit(EXIT_FAILURE)
            }
            roomActor = nil
            try await resources.shutdown()
            if let ownedEventLoops {
                try await ownedEventLoops.shutdownGracefully()
            }
        } catch {
            if case RoomActorApplicationError.incompleteShutdown = error {
                logger.critical("IM account room actor startup drain incomplete; retaining shared resources",
                    metadata: SafeLogMetadata.failure(error, stage: "account_actor_startup_drain"))
                exit(EXIT_FAILURE)
            }
            logger.error("IM account lifecycle failed; cleaning up", metadata:
                SafeLogMetadata.failure(error, stage: stage))
            await runtimeTasks.cancelAndWait(logger: logger)
            try? await passwordWorker.shutdown()
            try? await app.shutdown()
            await resourceProfileRuntime?.close()
            await resourceStorage?.shutdown()
            resourceStorage = nil
            UserSyncWakeBroadcaster.shared.bind(nil)
            await accountWakeFanout?.shutdown()
            await accountWakeShardService?.shutdown()
            if let roomActor {
                do {
                    guard try await roomActor.stop(deadline: .now + roomActor.configuration.drainTimeout.duration) else {
                        logger.critical("IM account room actor drain incomplete; retaining database resources",
                            metadata: SafeLogMetadata.drainTimeout(stage: "account_actor_failure_drain"))
                        exit(EXIT_FAILURE)
                    }
                } catch {
                    logger.critical("IM account room actor shutdown failed; retaining database resources",
                        metadata: SafeLogMetadata.failure(error, stage: "account_actor_failure_drain"))
                    exit(EXIT_FAILURE)
                }
            }
            try? await resources.shutdown()
            try? await ownedEventLoops?.shutdownGracefully()
            throw StagedOperationalError(stage: stage, error: error)
        }
    }
}

private func postgresDatabaseConfiguration(
    url: String,
    policy: PostgresRuntimePolicy,
    connectionsPerEventLoop: Int? = nil
) throws -> DatabaseConfigurationFactory {
    let connections = connectionsPerEventLoop ?? policy.maximumConnectionsPerEventLoop
    guard (1...policy.maximumConnectionsPerEventLoop).contains(connections) else {
        throw GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP")
    }
    var configuration = try SQLPostgresConfiguration(url: url)
    configuration.coreConfiguration.options.preparedQuerySQLPrefixes += [
        "/* im_gateway_authenticate_session */",
        "/* im_gateway_touch_activity */",
        "/* im_push_resolve */",
        "SELECT ",
        "INSERT INTO im.account_operation_receipts",
        "UPDATE im.auth_devices",
    ]
    configuration.coreConfiguration.options.preparedQueryCacheCapacity = 32
    configuration.coreConfiguration.options.connectTimeout = .milliseconds(
        Int64(policy.connectTimeoutMilliseconds)
    )
    configuration.coreConfiguration.options.additionalStartupParameters.append(
        contentsOf: policy.startupParameters
    )
    return .postgres(
        configuration: configuration,
        maxConnectionsPerEventLoop: connections,
        connectionPoolTimeout: .milliseconds(Int64(policy.poolTimeoutMilliseconds))
    )
}

private struct ProcessRuntimeEnvironment: RuntimeEnvironment {
    func value(for key: String) -> String? { ProcessInfo.processInfo.environment[key] }
}


/// 持有服务运行期间的非结构化后台任务。
///
/// 无论正常退出还是异常退出，都会在开始关闭数据库与事件循环之前取消并等待这批任务收敛。
private actor RuntimeTaskSupervisor {
    private var tasks: [UUID: (task: Task<Void, Never>, name: String)] = [:]
    private var isShuttingDown = false

    func start(_ name: String, _ operation: @escaping @Sendable () async -> Void) {
        guard !isShuttingDown else { return }
        let id = UUID()
        let task = Task {
            defer { tasks.removeValue(forKey: id) }
            await operation()
        }
        tasks[id] = (task, name)
    }

    func cancelAndWait(logger: Logger) async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        let ownedTasks = tasks.values.map(\.task)
        for task in ownedTasks { task.cancel() }
        guard await waitForTaskDrain(ownedTasks, timeout: .seconds(30)) else {
            var metadata = SafeLogMetadata.drainTimeout(stage: "account_worker_shutdown")
            metadata["unfinished_workers"] = .array(tasks.values.map(\.name).sorted().map { .string($0) })
            logger.critical("IM account task drain exceeded its shutdown deadline", metadata: metadata)
            exit(EXIT_FAILURE)
        }
    }
}

/// 上传 finalize 提交后立即唤醒 `resource_scan`，避免空闲退避带来最多 5 秒延迟。
private actor ResourceScanWakeSignal {
    private var pending = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func signal() {
        if waiters.isEmpty {
            pending = true
            return
        }
        let current = waiters
        waiters.removeAll()
        for continuation in current.values {
            continuation.resume()
        }
    }

    func wait(for duration: Duration) async throws {
        try Task.checkCancellation()
        if pending {
            pending = false
            return
        }
        let waiterID = UUID()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await sleep(for: duration)
            }
            group.addTask {
                await self.awaitSignal(id: waiterID)
            }
            defer {
                group.cancelAll()
            }
            _ = try await group.next()
            group.cancelAll()
            self.cancelWaiter(id: waiterID)
            try Task.checkCancellation()
        }
    }

    private func awaitSignal(id: UUID) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if pending {
                    pending = false
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume()
        }
    }
}
