import IMV2ServerApplication
import IMV2ServerContracts
import Foundation
import FluentKit
import IMV2Core

/// 用户写入归属的逻辑桶、观察到的路由代次。
///
/// 不包含物理数据库地址。投递持久化桶与代次用于后续一致性检查。
public struct V2UserShardRoute: Equatable, Sendable {
    /// 规范化后的非空逻辑写入桶。
    public let bucket: String
    /// 本次解析观察到的非负路由代次。
    public let observedRouterEpoch: Int64
    public init(bucket: String, observedRouterEpoch: Int64) throws {
        let normalizedBucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedBucket.isEmpty,
              observedRouterEpoch >= 0
        else {
            throw V2UserShardRouterError.invalidRoute
        }
        self.bucket = normalizedBucket
        self.observedRouterEpoch = observedRouterEpoch
    }

}

/// 可注入且带代次的用户归属解析边界。
///
/// 个人状态投递通过此接口获取归属，不在本地自行哈希标识推导目标桶。
public protocol V2UserShardRouter: Sendable {
    /// 按输入顺序为每个用户返回一个路由。
    ///
    /// - Parameter users: 有界批次中的用户列表，调用方负责选择合适批次规模。
    /// - Returns: 与输入数量和顺序相同的路由数组。
    /// - Throws: 配置缺失、结果不完整、路由无效或底层查询错误。
    func routes(for users: [UserID]) async throws -> [V2UserShardRoute]
}

/// 解析控制面用户路由后执行归属存储操作，复用控制面事务。
///
/// 回调可在控制事务仍打开时执行有界的跨库存储操作；部署期间路由配置保持固定，回调不提供跨库原子提交。
public protocol V2UserShardRouteFencing: Sendable {
    /// 在控制面事务内调用业务操作。
    ///
    /// - Parameters:
    ///   - userID: 单个用户。
    ///   - operation: 接收当前路由和控制事务的有界操作。
    /// - Returns: 操作返回的业务结果。
    /// - Throws: 保护获取、路由读取或业务回调错误。
    func withCurrentRoute<Result: Sendable>(
        for userID: UserID,
        _ operation: @escaping @Sendable (V2UserShardRoute, any Database) async throws -> Result
    ) async throws -> Result
}

/// 为有界用户集合在同一控制事务内读取路由。
///
/// 部署期间保持路由配置固定。
/// 批量接口减少控制面往返，保留每个用户的路由结果。
public protocol V2UserShardRouteBatchFencing: Sendable {
    /// 在控制面事务内调用业务操作。
    ///
    /// - Parameters:
    ///   - userIDs: 用户列表。
    ///   - operation: 接收当前路由和控制事务的有界操作。
    /// - Returns: 操作返回的业务结果。
    /// - Throws: 保护获取、路由读取或业务回调错误。
    func withCurrentRoutes<Result: Sendable>(
        for userIDs: [UserID],
        _ operation: @escaping @Sendable ([V2UserShardRoute], any Database) async throws -> Result
    ) async throws -> Result
}

/// 用户路由值或批量解析结果不满足契约时的错误。
public enum V2UserShardRouterError: Error, Equatable, Sendable {
    /// 桶、代次或批量受保护请求参数无效。
    case invalidRoute
    /// 路由查询行数不等于请求用户数，例如默认配置缺失。
    case resultCountMismatch
}

/// Supplies the single configured route while preserving transaction ownership for callers.
public struct V2PostgresUserShardRouter: V2UserShardRouter {
    private let database: any Database
    private let route: V2UserShardRoute

    public init(database: any Database, route: V2UserShardRoute) {
        self.database = database
        self.route = route
    }

    public func routes(for users: [UserID]) async throws -> [V2UserShardRoute] {
        guard users.allSatisfy({ $0.uuidValue != nil }) else { throw V2UserShardRouterError.invalidRoute }
        return Array(repeating: route, count: users.count)
    }
}

extension V2PostgresUserShardRouter: V2UserShardRouteFencing {
    /// 在控制事务内读取默认与覆盖配置并执行业务回调。
    ///
    /// - Parameters:
    ///   - userID: 可转换为 UUID 的用户标识。
    ///   - operation: 在控制事务内执行的操作，可复用提供的控制事务。
    /// - Returns: 回调结果，事务成功后返回。
    /// - Throws: 配置缺失、标识或路由无效、数据库及回调错误。
    ///
    /// 不为外部数据库的已提交操作提供分布式回滚。
    public func withCurrentRoute<Result: Sendable>(
        for userID: UserID,
        _ operation: @escaping @Sendable (V2UserShardRoute, any Database) async throws -> Result
    ) async throws -> Result {
        try await withCurrentRoutes(for: [userID]) { routes, transaction in
            guard let route = routes.first else { throw V2UserShardRouterError.resultCountMismatch }
            return try await operation(route, transaction)
        }
    }
}

extension V2PostgresUserShardRouter: V2UserShardRouteBatchFencing {
    /// 校验用户集合，按原始请求顺序解析路由并执行回调。
    ///
    /// - Parameters:
    ///   - userIDs: 原始用户列表，最多允许 1,024 个不同 UUID；重复项仍保留在返回路由中。
    ///   - operation: 接收同序路由和控制事务的有界操作。
    /// - Returns: 回调结果。空列表也会打开事务并调用回调。
    /// - Throws: 不同用户超限或无效时抛出 `invalidRoute`；查询、配置、路由及回调错误传播。
    public func withCurrentRoutes<Result: Sendable>(
        for userIDs: [UserID],
        _ operation: @escaping @Sendable ([V2UserShardRoute], any Database) async throws -> Result
    ) async throws -> Result {
        try await withCurrentRoutes(for: userIDs, deadline: nil, operation)
    }

    func withCurrentRoutes<Result: Sendable>(
        for userIDs: [UserID], deadline: ContinuousClock.Instant?,
        _ operation: @escaping @Sendable ([V2UserShardRoute], any Database) async throws -> Result
    ) async throws -> Result {
        let uniqueUserIDs = Array(Set(userIDs.map(\.rawValue))).sorted()
        guard uniqueUserIDs.count <= 1_024,
              uniqueUserIDs.allSatisfy({ UUID(uuidString: $0) != nil })
        else { throw V2UserShardRouterError.invalidRoute }

        let readAndApply: @Sendable (any Database) async throws -> Result = { transaction in
            try await operation(Array(repeating: route, count: userIDs.count), transaction)
        }
        if let deadline {
            return try await v2WithRoomActivationTransaction(database: database, deadline: deadline, readAndApply)
        }
        return try await database.transaction(readAndApply)
    }
}
