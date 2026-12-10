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
import IMServer
import IMServerInfrastructure
import IMActorApplication
import IMServerHTTP
import NIOPosix
import Vapor

/// 仅面向运维的独立进程。
///
/// 它刻意不提供公网 TLS 网关监听、账号认证因子路由、媒体边缘或指标端点。
@main
enum IMOperatorServerApp {
    static func main() async {
        do { try ServiceLogging.bootstrap() }
        catch {
            FileHandle.standardError.write(Data("Invalid IM_LOG_LEVEL; expected a swift-log level.\n".utf8))
            exit(EXIT_FAILURE)
        }
        let logger = Logger(label: "im.operator")
        do {
            try await withLogger(logger) { scopedLogger in
                try await run(logger: scopedLogger)
            }
        } catch {
            logger.error("IM operator startup or shutdown failed", metadata:
                SafeLogMetadata.failure(error, stage: "operator_lifecycle"))
            exit(EXIT_FAILURE)
        }
    }

    private static func run(logger: Logger) async throws {
        ProcessTerminationSignal.install()
        let storage: FixedShardSources
        let configuration: OperatorReplayRuntimeConfiguration
        let policyConfiguration: RoomActorApplicationConfiguration
        do {
            let environment = ProcessRuntimeEnvironment()
            configuration = try OperatorReplayRuntimeConfiguration(environment: environment)
            storage = configuration.fixedStorage
            policyConfiguration = try RoomActorApplicationConfiguration(environment: environment, hostsRooms: false,
                configuredShardIDs: storage.roomShardIDs)
            guard policyConfiguration.policyPlacement != nil else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
        } catch {
            throw StagedOperationalError(stage: "operator_configuration", error: error)
        }
        let applicationEventLoops = MultiThreadedEventLoopGroup(
            numberOfThreads: configuration.databasePolicy.eventLoopThreads
        )
        let resources = DatabaseResources(eventLoopGroup: applicationEventLoops, logger: logger)
        let app: Application
        do {
            app = try await HTTPService.makeApplication(host: configuration.listener.host, port: configuration.listener.port)
        } catch {
            try? await resources.shutdown()
            try? await applicationEventLoops.shutdownGracefully()
            throw StagedOperationalError(stage: "operator_http_application", error: error)
        }
        RedactedHTTPMiddlewareConfiguration.install(on: app)
        var stage = "operator_composition"
        var policyCaller: RoomActorApplication?
        do {
            resources.databases.use(
                try postgresDatabaseConfiguration(
                    url: configuration.databaseURL,
                    policy: configuration.databasePolicy
                ),
                as: .psql
            )
            let databaseEventLoops = Array(applicationEventLoops.makeIterator())
            guard databaseEventLoops.count == configuration.databasePolicy.eventLoopThreads else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let controlPool = try EventLoopDatabasePool(
                databases: resources.databases, logger: logger,
                identifier: .psql,
                eventLoops: databaseEventLoops
            )
            for eventLoopDatabase in controlPool.eventLoopDatabases {
                try await PostgresSessionReadiness.verify(
                    database: eventLoopDatabase,
                    policy: configuration.databasePolicy
                )
            }
            let database: any Database = controlPool.database
            try await SchemaReadiness.verify(database: database)
            let deployment = PostgresPolicyDeploymentPlacementStore(database: database)
            guard let placement = policyConfiguration.policyPlacement else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            try await deployment.require(PolicyOwnerPlacement(placement))
            var databasesByURL: [String: any Database] = [configuration.databaseURL: database]
            let allExternalURLs = Set(storage.rooms.map(\.databaseURL) + storage.users.map(\.databaseURL))
                .subtracting([configuration.databaseURL])
                .sorted()
            for (index, externalURL) in allExternalURLs.enumerated() {
                let externalID = DatabaseID(string: "operator-shard-pool-\(index)")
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
            var userStateReplayStores: [String: any DurableWorkReplayStore] = [:]
            var forwardReplayStores: [String: any ForwardWorkReplayStore] = [:]
            var shardRouterEntries: [(shardID: String, databaseKey: String, database: any Database)] = []
            for roomShard in storage.rooms {
                guard let shardDB = databasesByURL[roomShard.databaseURL] else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                userStateReplayStores[roomShard.shardID] = PostgresDurableWorkReplayStore(database: shardDB)
                forwardReplayStores[roomShard.shardID] = PostgresForwardWorkReplayStore(database: shardDB)
                shardRouterEntries.append((roomShard.shardID, roomShard.databaseURL, shardDB))
            }
            let roomRouter = PostgresRoomShardRouter(controlDatabase: database, shardDatabases: shardRouterEntries)
            let userShardStorage = try StaticUserShardStorageRegistry(locations: storage.users.map { userShard in
                guard let userDB = databasesByURL[userShard.databaseURL] else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                return try .init(bucket: userShard.bucket, database: userDB, schema: userShard.schema)
            })
            // Queue replay remains local; policy changes use the authenticated
            // caller only when owner authorization is configured.
            stage = "operator_policy_caller"
            let caller = try await RoomActorApplication.start(
                configuration: policyConfiguration,
                roomShardResolver: { try await roomRouter.route(for: $0).shardID }
            )
            policyCaller = caller
            let forwardReplay = try ForwardWorkOperatorReplayService(stores: forwardReplayStores,
                operatorPrincipal: configuration.operatorPrincipal)
            let coLocatedControlBuckets = Set(storage.users.filter { $0.databaseURL == configuration.databaseURL }.map(\.bucket))
            app.serverConfiguration.hostname = configuration.listener.host
            app.serverConfiguration.port = configuration.listener.port
            VaporDurableWorkOperatorReplayRoutes(
                authenticator: configuration.authenticator,
                service: .init(
                    store: PostgresDurableWorkReplayStore(database: database),
                    roomOwnerStores: userStateReplayStores,
                    operatorPrincipal: configuration.operatorPrincipal
                )
            ).register(on: app)
            VaporForwardWorkOperatorReplayRoutes(authenticator: configuration.authenticator, service: forwardReplay).register(on: app)
            let disableService = try PostgresAccountDisableService(
                operatorPrincipal: configuration.accountDisableOperatorPrincipal,
                policyOwners: try await caller.policyMutationExecutor())
            VaporAccountDisableOperatorRoutes(authenticator: configuration.accountDisableAuthenticator,
                service: disableService).register(on: app)
            VaporDeviceSnapshotResetOperatorRoutes(
                authenticator: configuration.authenticator,
                service: try PostgresDeviceSnapshotResetService(
                    registry: userShardStorage,
                    deviceAvailability: PostgresDeviceAvailabilityChecker(
                        database: database
                    ),
                    routeFence: try PostgresUserShardRouter(database: database, buckets: storage.userBuckets),
                    coLocatedControlBuckets: coLocatedControlBuckets,
                    capabilityProfile: configuration.capabilityProfile
                )
            ).register(on: app)
            stage = "operator_http_runtime"
            try await HTTPService.withRunning(app, logger: logger,
                waitForShutdown: ProcessTerminationSignal.wait) { shutdown in
            logger.notice("IM durable-work operator service bound", metadata: [
                "host": "\(configuration.listener.host)",
                "port": "\(configuration.listener.port)",
            ])
                await shutdown.wait()
            }
            stage = "operator_shutdown"
            try await app.shutdown()
            await stopPolicyCaller(policyCaller, logger: logger)
            policyCaller = nil
            try await resources.shutdown()
            try await applicationEventLoops.shutdownGracefully()
        } catch {
            if case RoomActorApplicationError.incompleteShutdown = error {
                logger.critical("IM operator policy caller startup drain incomplete; retaining shared resources",
                    metadata: SafeLogMetadata.failure(error, stage: "operator_policy_startup_drain"))
                exit(EXIT_FAILURE)
            }
            try? await app.shutdown()
            await stopPolicyCaller(policyCaller, logger: logger)
            try? await resources.shutdown()
            try? await applicationEventLoops.shutdownGracefully()
            throw StagedOperationalError(stage: stage, error: error)
        }
    }

    private static func stopPolicyCaller(_ caller: RoomActorApplication?, logger: Logger) async {
        guard let caller else { return }
        do {
            guard try await caller.stop(deadline: .now + caller.configuration.drainTimeout.duration) else {
                logger.critical("IM operator policy caller drain incomplete; retaining database resources",
                    metadata: SafeLogMetadata.drainTimeout(stage: "operator_policy_shutdown"))
                exit(EXIT_FAILURE)
            }
        } catch {
            logger.critical("IM operator policy caller shutdown failed; retaining database resources",
                metadata: SafeLogMetadata.failure(error, stage: "operator_policy_shutdown"))
            exit(EXIT_FAILURE)
        }
    }
}

private func postgresDatabaseConfiguration(
    url: String,
    policy: PostgresRuntimePolicy,
    maximumConnectionsPerEventLoop: Int? = nil
) throws -> DatabaseConfigurationFactory {
    var configuration = try SQLPostgresConfiguration(url: url)
    configuration.coreConfiguration.options.connectTimeout = .milliseconds(
        Int64(policy.connectTimeoutMilliseconds)
    )
    configuration.coreConfiguration.options.additionalStartupParameters.append(
        contentsOf: policy.startupParameters
    )
    return .postgres(
        configuration: configuration,
        maxConnectionsPerEventLoop: maximumConnectionsPerEventLoop ?? policy.maximumConnectionsPerEventLoop,
        connectionPoolTimeout: .milliseconds(Int64(policy.poolTimeoutMilliseconds))
    )
}

private struct ProcessRuntimeEnvironment: RuntimeEnvironment {
    func value(for key: String) -> String? { ProcessInfo.processInfo.environment[key] }
}
