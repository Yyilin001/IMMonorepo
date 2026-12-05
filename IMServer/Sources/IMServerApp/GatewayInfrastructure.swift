import IMServer
import IMServerInfrastructure
import IMServerHTTP
import Logging
import Vapor

/// 按创建顺序持有网关的基础设施，按依赖顺序释放。
/// 只有请求、后台任务和房间 Actor 都已排空后才能调用 `shutdown`。
struct GatewayInfrastructure {
    let application: Application
    let databases: DatabaseWorkloadResources

    static func start(configuration: GatewayRuntimeConfiguration, ownsMessageWrites: Bool, logger: Logger) async throws -> Self {
        if ownsMessageWrites { try configuration.requirePersistentMessageWritePool() }
        let databases = DatabaseWorkloadResources(
            controlEventLoopThreads: configuration.databaseNonMessagePoolEventLoopThreads,
            messageEventLoopThreads: ownsMessageWrites ? configuration.databasePolicy.eventLoopThreads : nil,
            logger: logger)
        do {
            let application = try await HTTPService.makeApplication(
                host: configuration.metrics.host, port: configuration.metrics.port
            )
            RedactedHTTPMiddlewareConfiguration.install(on: application)
            return .init(application: application, databases: databases)
        } catch {
            try? await databases.shutdown()
            throw error
        }
    }

    func shutdown(logger: Logger) async throws {
        try await application.shutdown()
        logger.notice("IM Vapor application shut down")
        try await databases.shutdown()
    }

    func shutdownAfterFailure() async {
        try? await application.shutdown()
        try? await databases.shutdown()
    }
}
