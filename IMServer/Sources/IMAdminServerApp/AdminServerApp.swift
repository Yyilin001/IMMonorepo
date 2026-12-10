import AsyncHTTPClient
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
enum IMAdminServerApp {
    static func main() async {
        if CommandLine.arguments.dropFirst() == ["--local-demo"] {
            do { try await AdminLocalDemo.run() }
            catch {
                FileHandle.standardError.write(Data("Local admin demo failed; check isolated database and configuration.\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }

        if CommandLine.arguments.dropFirst() == ["--hash-password"] {
            let worker = PasswordHashWorker()
            do {
                guard let password = readLine(strippingNewline: true) else { throw AdminError.invalidInput }
                let digest = try await worker.hash(password)
                try await worker.shutdown()
                print(digest)
                return
            } catch {
                try? await worker.shutdown()
                FileHandle.standardError.write(Data("Password must contain 12–1024 UTF-8 bytes and no NUL.\n".utf8))
                exit(EXIT_FAILURE)
            }
        }

        do { try ServiceLogging.bootstrap() }
        catch {
            FileHandle.standardError.write(Data("Invalid IM_LOG_LEVEL; expected a swift-log level.\n".utf8))
            exit(EXIT_FAILURE)
        }
        let logger = Logger(label: "im.admin")
        do {
            try await withLogger(logger) { scopedLogger in
                try await run(logger: scopedLogger)
            }
        } catch {
            logger.error("IM admin startup or shutdown failed", metadata:
                SafeLogMetadata.failure(error, stage: "admin_lifecycle"))
            exit(EXIT_FAILURE)
        }
    }

    private static func run(logger: Logger) async throws {
        ProcessTerminationSignal.install()
        let storage: RoomShardStorageConfiguration
        let configuration: AdminRuntimeConfiguration
        let policyConfiguration: RoomActorApplicationConfiguration
        do {
            let environment = ProcessRuntimeEnvironment()
            configuration = try AdminRuntimeConfiguration(environment: environment)
            storage = configuration.roomStore
            policyConfiguration = try RoomActorApplicationConfiguration(environment: environment, hostsRooms: false,
                configuredShardIDs: configuration.roomShardIDs)
            guard policyConfiguration.policyPlacement != nil else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
        } catch {
            throw StagedOperationalError(stage: "admin_configuration", error: error)
        }
        let applicationEventLoops = MultiThreadedEventLoopGroup(
            numberOfThreads: configuration.databasePolicy.eventLoopThreads
        )
        let passwords = PasswordHashWorker()
        let resources = DatabaseResources(eventLoopGroup: applicationEventLoops, logger: logger)
        let app: Application
        do {
            app = try await HTTPService.makeApplication(host: "127.0.0.1", port: configuration.port)
        } catch {
            try? await passwords.shutdown()
            try? await resources.shutdown()
            try? await applicationEventLoops.shutdownGracefully()
            throw StagedOperationalError(stage: "admin_http_application", error: error)
        }
        RedactedHTTPMiddlewareConfiguration.install(on: app)
        let http = HTTPClient(eventLoopGroupProvider: .shared(applicationEventLoops),
            configuration: .init(redirectConfiguration: .disallow))
        var stage = "admin_composition"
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
            try await deployment.verifyExisting(PolicyOwnerPlacement(placement))
            // 独立管理身份只调用受权 Policy Owner，保持原有禁用事务边界。
            stage = "admin_policy_caller"
            let caller = try await RoomActorApplication.start(configuration: policyConfiguration)
            policyCaller = caller
            let store = PostgresAdminStore(database: database)
            try await store.verifySchema()
            let accountData = try Data(contentsOf: URL(fileURLWithPath: configuration.accountsFile))
            guard accountData.count <= 65_536 else { throw AdminError.invalidInput }
            let accounts = try ServerJSON.decode([AdminAccount].self, from: accountData)
            let policyOwners = try await caller.policyMutationExecutor()
            let service = try AdminService(accounts: accounts, store: store, passwords: passwords) { principal, command in
                try await PostgresAccountDisableService(operatorPrincipal: principal, policyOwners: policyOwners).disable(command)
            }
            let databaseMonitor = PostgresAdminMonitoring(database: database)
            let monitoring = try AdminMonitoringService(local: false, database: { try await databaseMonitor.observe() },
                remote: AdminRemoteProbes.make(configuration: configuration, caller: caller, http: http, group: applicationEventLoops))
            try AdminRoutes(service: service, origin: configuration.origin, monitoring: monitoring).register(on: app)
            stage = "admin_http_runtime"
            try await HTTPService.withRunning(app, logger: logger,
                waitForShutdown: ProcessTerminationSignal.wait) { shutdown in
            logger.notice("IM admin service bound", metadata: [
                "host": "127.0.0.1",
                "port": "\(configuration.port)",
            ])
                await shutdown.wait()
            }
            stage = "admin_shutdown"
            try await http.shutdown()
            try await app.shutdown()
            await stopPolicyCaller(policyCaller, logger: logger)
            policyCaller = nil
            try await passwords.shutdown()
            try await resources.shutdown()
            try await applicationEventLoops.shutdownGracefully()
        } catch {
            if case RoomActorApplicationError.incompleteShutdown = error {
                logger.critical("IM admin policy caller startup drain incomplete; retaining shared resources",
                    metadata: SafeLogMetadata.failure(error, stage: "admin_policy_startup_drain"))
                exit(EXIT_FAILURE)
            }
            try? await http.shutdown()
            try? await app.shutdown()
            await stopPolicyCaller(policyCaller, logger: logger)
            try? await passwords.shutdown()
            try? await resources.shutdown()
            try? await applicationEventLoops.shutdownGracefully()
            throw StagedOperationalError(stage: stage, error: error)
        }
    }

    private static func stopPolicyCaller(_ caller: RoomActorApplication?, logger: Logger) async {
        guard let caller else { return }
        do {
            guard try await caller.stop(deadline: .now + caller.configuration.drainTimeout.duration) else {
                logger.critical("IM admin policy caller drain incomplete; retaining database resources",
                    metadata: SafeLogMetadata.drainTimeout(stage: "admin_policy_shutdown"))
                exit(EXIT_FAILURE)
            }
        } catch {
            logger.critical("IM admin policy caller shutdown failed; retaining database resources",
                metadata: SafeLogMetadata.failure(error, stage: "admin_policy_shutdown"))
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
