import IMServer
import Logging
import NIOPosix

/// Explicit resources for PostgreSQL tests that do not start an HTTP server.
func makeDatabaseTestResources(eventLoopThreads: Int = 1) -> DatabaseResources {
    DatabaseResources(
        eventLoopGroup: MultiThreadedEventLoopGroup(numberOfThreads: eventLoopThreads),
        logger: Logger(label: "im.database.tests"),
        ownsEventLoopGroup: true,
        threadPoolThreads: 1
    )
}

func withDatabaseTestResources<T>(eventLoopThreads: Int = 1,
    _ body: (DatabaseResources) async throws -> T) async throws -> T {
    let resources = makeDatabaseTestResources(eventLoopThreads: eventLoopThreads)
    let value: T
    do {
        value = try await body(resources)
    } catch {
        try? await resources.shutdown()
        throw error
    }
    try await resources.shutdown()
    return value
}
