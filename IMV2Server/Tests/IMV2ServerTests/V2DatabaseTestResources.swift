import IMV2Server
import Logging
import NIOPosix

/// Explicit resources for PostgreSQL tests that do not start an HTTP server.
func makeV2DatabaseTestResources(eventLoopThreads: Int = 1) -> V2DatabaseResources {
    V2DatabaseResources(
        eventLoopGroup: MultiThreadedEventLoopGroup(numberOfThreads: eventLoopThreads),
        logger: Logger(label: "imv2.database.tests"),
        ownsEventLoopGroup: true,
        threadPoolThreads: 1
    )
}

func withV2DatabaseTestResources<T>(eventLoopThreads: Int = 1,
    _ body: (V2DatabaseResources) async throws -> T) async throws -> T {
    let resources = makeV2DatabaseTestResources(eventLoopThreads: eventLoopThreads)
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
