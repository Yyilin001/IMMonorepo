import IMCore

/// Deterministic in-memory user shard router across `1...64` configured user buckets.
public struct StaticUserShardRouter: UserShardRouter {
    public let configuredRoutes: [UserShardRoute]
    public var defaultRoute: UserShardRoute { configuredRoutes[0] }

    public init(defaultRoute: UserShardRoute) {
        self.configuredRoutes = [defaultRoute]
    }

    public init(routes: [UserShardRoute]) throws {
        guard (1...64).contains(routes.count),
              Set(routes.map(\.bucket)).count == routes.count
        else {
            throw UserShardRouterError.invalidRoute
        }
        self.configuredRoutes = routes
    }

    public init(buckets: [String], observedRouterEpoch: Int64 = 1) throws {
        let mapped = try buckets.map { try UserShardRoute(bucket: $0, observedRouterEpoch: observedRouterEpoch) }
        try self.init(routes: mapped)
    }

    public init(bucket: String, observedRouterEpoch: Int64 = 1) throws {
        try self.init(buckets: [bucket], observedRouterEpoch: observedRouterEpoch)
    }

    public static func deterministicBucket(for userID: UserID, buckets: [String]) throws -> String {
        try PostgresUserShardRouter.deterministicBucket(for: userID, buckets: buckets)
    }

    public func routes(for users: [UserID]) async throws -> [UserShardRoute] {
        try users.map { try PostgresUserShardRouter.deterministicRoute(for: $0, routes: configuredRoutes) }
    }
}
