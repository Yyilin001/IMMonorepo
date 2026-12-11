import Foundation
import IMServer
import IMServerInfrastructure
import IMServerGateway

/// 初始化用户分片路由栅栏、提交后投影投递器和有界读缓存。
/// 同一用户路由由前台、投递、维护各自的数据库角色访问。
struct GatewayProjectionAssembly {
    let userShardRouter: StaticUserShardRouter
    let maintenanceUserShardRouter: PostgresUserShardRouter
    let userShardProjectionDelivery: PostgresUserShardProjectionDelivery
    let maintenanceUserShardProjectionDelivery: PostgresUserShardProjectionDelivery
    let preparedGroupEventPageCache: PreparedGroupEventPageCache?
    let roomShardRouter: PostgresRoomShardRouter

    /// 先建立默认用户路由，再为各数据库角色构造独立路由句柄。
    static func build(
        configuration: GatewayRuntimeConfiguration,
        topology: GatewayDatabaseTopology,
        coLocatedControlBuckets: Set<String>
    ) async throws -> Self {
        let database = topology.database
        let deliveryDatabase = topology.deliveryDatabase
        let maintenanceDatabase = topology.maintenanceDatabase
        let deliveryUserShardStorage = topology.deliveryUserShardStorage
        let maintenanceUserShardStorage = topology.maintenanceUserShardStorage
        let deploymentUserRouter = try StaticUserShardRouter(routes: configuration.userShardRoutes)
        let deliveryUserShardRouter = try PostgresUserShardRouter(database: deliveryDatabase, routes: configuration.userShardRoutes)
        let maintenanceUserShardRouter = try PostgresUserShardRouter(database: maintenanceDatabase, routes: configuration.userShardRoutes)
        // 控制投影属于提交后的跨存储投递工作。
        // 若从前台连接池获取路由栅栏，首条消息突发时可能发生连接池自我饥饿：
        // 每次追加都等待路由栅栏，而前台连接又被同一批请求占满。
        // 咨询锁在数据库内全局有效，因此投递连接池既能保持当前路由栅栏，
        // 又能将有界后续工作与消息持久化隔离。
        let userShardProjectionDelivery = PostgresUserShardProjectionDelivery(
            registry: deliveryUserShardStorage,
            routeFence: deliveryUserShardRouter,
            batchRouteFence: deliveryUserShardRouter,
            coLocatedControlBuckets: coLocatedControlBuckets
        )
        let maintenanceUserShardProjectionDelivery =
            PostgresUserShardProjectionDelivery(
                registry: maintenanceUserShardStorage,
                routeFence: maintenanceUserShardRouter,
                batchRouteFence: maintenanceUserShardRouter,
                coLocatedControlBuckets: coLocatedControlBuckets
            )
        let preparedGroupEventPageCache: PreparedGroupEventPageCache? =
            configuration.preparedGroupEventPageCacheMaximumEntries > 0
            ? .init(configuration: .init(
                maximumEntries: configuration.preparedGroupEventPageCacheMaximumEntries,
                maximumBytes: configuration.preparedGroupEventPageCacheMaximumBytes,
                shardCount: configuration.preparedGroupEventPageCacheShardCount
            ))
            : nil
        let roomShardRouter = PostgresRoomShardRouter(
            controlDatabase: database,
            shardDatabases: configuration.fixedStorage.rooms.map {
                ($0.shardID, $0.databaseURL, topology.roomDatabase(for: $0))
            },
            routeCacheTTL: .seconds(30)
        )
        return .init(
            userShardRouter: deploymentUserRouter,
            maintenanceUserShardRouter: maintenanceUserShardRouter,
            userShardProjectionDelivery: userShardProjectionDelivery,
            maintenanceUserShardProjectionDelivery: maintenanceUserShardProjectionDelivery,
            preparedGroupEventPageCache: preparedGroupEventPageCache,
            roomShardRouter: roomShardRouter
        )
    }
}
