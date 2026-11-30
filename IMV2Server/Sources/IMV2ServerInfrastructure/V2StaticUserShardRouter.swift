import IMV2Core

/// The configured logical destination for all users in a single-store deployment.
public struct V2StaticUserShardRouter: V2UserShardRouter {
    public let defaultRoute: V2UserShardRoute

    public init(defaultRoute: V2UserShardRoute) {
        self.defaultRoute = defaultRoute
    }

    public func routes(for users: [UserID]) async throws -> [V2UserShardRoute] {
        Array(repeating: defaultRoute, count: users.count)
    }
}
