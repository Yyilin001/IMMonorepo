import IMCore

/// The configured logical destination for all users in a single-store deployment.
public struct StaticUserShardRouter: UserShardRouter {
    public let defaultRoute: UserShardRoute

    public init(defaultRoute: UserShardRoute) {
        self.defaultRoute = defaultRoute
    }

    public func routes(for users: [UserID]) async throws -> [UserShardRoute] {
        Array(repeating: defaultRoute, count: users.count)
    }
}
