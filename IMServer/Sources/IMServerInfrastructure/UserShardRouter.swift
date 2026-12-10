import IMServerApplication
import Foundation
import FluentKit
import IMCore

/// 用户写入归属的逻辑桶、观察到的路由代次。
///
/// 不包含物理数据库地址。投递持久化桶与代次用于后续一致性检查。
public struct UserShardRoute: Equatable, Sendable {
    /// 规范化后的非空逻辑写入桶。
    public let bucket: String
    /// 本次解析观察到的非负路由代次。
    public let observedRouterEpoch: Int64
    public init(bucket: String, observedRouterEpoch: Int64) throws {
        let normalizedBucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedBucket.isEmpty,
              observedRouterEpoch >= 0
        else {
            throw UserShardRouterError.invalidRoute
        }
        self.bucket = normalizedBucket
        self.observedRouterEpoch = observedRouterEpoch
    }
}

/// 可注入且带代次的用户归属解析边界。
///
/// 个人状态投递通过此接口获取归属，不在本地自行哈希标识推导目标桶。
public protocol UserShardRouter: Sendable {
    /// 按输入顺序为每个用户返回一个路由。
    ///
    /// - Parameter users: 有界批次中的用户列表，调用方负责选择合适批次规模。
    /// - Returns: 与输入数量和顺序相同的路由数组。
    /// - Throws: 配置缺失、结果不完整、路由无效或底层查询错误。
    func routes(for users: [UserID]) async throws -> [UserShardRoute]
}

/// 解析控制面用户路由后执行归属存储操作，复用控制面事务。
///
/// 回调可在控制事务仍打开时执行有界的跨库存储操作；部署期间路由配置保持固定，回调不提供跨库原子提交。
public protocol UserShardRouteFencing: Sendable {
    /// 在控制面事务内调用业务操作。
    ///
    /// - Parameters:
    ///   - userID: 单个用户。
    ///   - operation: 接收当前路由和控制事务的有界操作。
    /// - Returns: 操作返回的业务结果。
    /// - Throws: 保护获取、路由读取或业务回调错误。
    func withCurrentRoute<Result: Sendable>(
        for userID: UserID,
        _ operation: @escaping @Sendable (UserShardRoute, any Database) async throws -> Result
    ) async throws -> Result
}

/// 为有界用户集合在同一控制事务内读取路由。
///
/// 部署期间保持路由配置固定。
/// 批量接口减少控制面往返，保留每个用户的路由结果。
public protocol UserShardRouteBatchFencing: Sendable {
    /// 在控制面事务内调用业务操作。
    ///
    /// - Parameters:
    ///   - userIDs: 用户列表。
    ///   - operation: 接收当前路由和控制事务的有界操作。
    /// - Returns: 操作返回的业务结果。
    /// - Throws: 保护获取、路由读取或业务回调错误。
    func withCurrentRoutes<Result: Sendable>(
        for userIDs: [UserID],
        _ operation: @escaping @Sendable ([UserShardRoute], any Database) async throws -> Result
    ) async throws -> Result
}

/// 用户路由值或批量解析结果不满足契约时的错误。
public enum UserShardRouterError: Error, Equatable, Sendable {
    /// 桶、代次或批量受保护请求参数无效。
    case invalidRoute
    /// 路由查询行数不等于请求用户数，例如默认配置缺失。
    case resultCountMismatch
}

/// Deterministically maps each `UserID` across configured user shard buckets while
/// preserving control transaction ownership for fenced callers.
public struct PostgresUserShardRouter: UserShardRouter {
    private let database: any Database
    public let configuredRoutes: [UserShardRoute]

    public init(database: any Database, route: UserShardRoute) {
        self.database = database
        self.configuredRoutes = [route]
    }

    public init(database: any Database, routes: [UserShardRoute]) throws {
        guard (1...64).contains(routes.count),
              Set(routes.map(\.bucket)).count == routes.count
        else {
            throw UserShardRouterError.invalidRoute
        }
        self.database = database
        self.configuredRoutes = routes
    }

    public init(database: any Database, buckets: [String], observedRouterEpoch: Int64 = 1) throws {
        let mapped = try buckets.map { try UserShardRoute(bucket: $0, observedRouterEpoch: observedRouterEpoch) }
        try self.init(database: database, routes: mapped)
    }

    public init(database: any Database, bucket: String, observedRouterEpoch: Int64 = 1) throws {
        try self.init(database: database, buckets: [bucket], observedRouterEpoch: observedRouterEpoch)
    }

    public static func deterministicBucket(for userID: UserID, buckets: [String]) throws -> String {
        guard !buckets.isEmpty, let uuid = userID.uuidValue else {
            throw UserShardRouterError.invalidRoute
        }
        if buckets.count == 1 { return buckets[0] }
        let hash = FixedShardSources.sha256BigEndianUInt64("im-user-shard-bucket-v1\0" + uuid.uuidString.lowercased())
        return buckets[Int(hash % UInt64(buckets.count))]
    }

    public static func deterministicRoute(for userID: UserID, routes: [UserShardRoute]) throws -> UserShardRoute {
        guard !routes.isEmpty, let uuid = userID.uuidValue else {
            throw UserShardRouterError.invalidRoute
        }
        if routes.count == 1 { return routes[0] }
        let hash = FixedShardSources.sha256BigEndianUInt64("im-user-shard-bucket-v1\0" + uuid.uuidString.lowercased())
        return routes[Int(hash % UInt64(routes.count))]
    }

    public func routes(for users: [UserID]) async throws -> [UserShardRoute] {
        try users.map { try Self.deterministicRoute(for: $0, routes: configuredRoutes) }
    }
}

extension PostgresUserShardRouter: UserShardRouteFencing {
    public func withCurrentRoute<Result: Sendable>(
        for userID: UserID,
        _ operation: @escaping @Sendable (UserShardRoute, any Database) async throws -> Result
    ) async throws -> Result {
        try await withCurrentRoutes(for: [userID]) { routes, transaction in
            guard let route = routes.first else { throw UserShardRouterError.resultCountMismatch }
            return try await operation(route, transaction)
        }
    }
}

extension PostgresUserShardRouter: UserShardRouteBatchFencing {
    public func withCurrentRoutes<Result: Sendable>(
        for userIDs: [UserID],
        _ operation: @escaping @Sendable ([UserShardRoute], any Database) async throws -> Result
    ) async throws -> Result {
        try await withCurrentRoutes(for: userIDs, deadline: nil, operation)
    }

    func withCurrentRoutes<Result: Sendable>(
        for userIDs: [UserID], deadline: ContinuousClock.Instant?,
        _ operation: @escaping @Sendable ([UserShardRoute], any Database) async throws -> Result
    ) async throws -> Result {
        let uniqueUserIDs = Array(Set(userIDs.map(\.rawValue))).sorted()
        guard uniqueUserIDs.count <= 1_024,
              uniqueUserIDs.allSatisfy({ UUID(uuidString: $0) != nil })
        else { throw UserShardRouterError.invalidRoute }

        let resolvedRoutes = try userIDs.map { try Self.deterministicRoute(for: $0, routes: configuredRoutes) }
        let readAndApply: @Sendable (any Database) async throws -> Result = { transaction in
            try await operation(resolvedRoutes, transaction)
        }
        if let deadline {
            return try await withRoomActivationTransaction(database: database, deadline: deadline, readAndApply)
        }
        return try await database.transaction(readAndApply)
    }
}
