import Foundation
import IMV2ActorApplication
import IMV2ServerApplication
import IMV2ServerContracts
import FluentKit
import FluentPostgresDriver
import IMV2Server
import IMV2ServerInfrastructure
import Logging

/// 网关使用的数据库句柄和物理拓扑。构建完成后，所有连接池与 Schema 均已验证。
/// 连接池本身由调用方持有的 `V2DatabaseResources` 负责关闭。
struct GatewayDatabaseTopology {
    private let databaseURL: String
    var physicalDatabaseURLs: [String] { [databaseURL] }
    let workloadRoles: [V2PostgresWorkloadPoolBudget.Role]
    private let databasesByRole: [V2PostgresWorkloadPoolBudget.Role: V2EventLoopBalancedDatabase]
    let initializationControlDatabase: V2EventLoopBalancedDatabase
    let database: any Database
    let syncControlDatabase: any Database
    let deliveryDatabase: any Database
    let maintenanceDatabase: any Database
    let userStateRouter: V2PostgresUserShardRouter
    let directSendControlPool: V2EventLoopDatabasePool
    let roomIdentityControlDatabase: any Database
    let projectionShardLocations: [V2UserShardStorageLocation]
    let maintenanceShardLocations: [V2UserShardStorageLocation]
    let roomShardDatabases: [String: any Database]
    let syncUserShardStorage: V2StaticUserShardStorageRegistry
    let deliveryUserShardStorage: V2StaticUserShardStorageRegistry
    let maintenanceUserShardStorage: V2StaticUserShardStorageRegistry

    func databaseForRole(for role: V2PostgresWorkloadPoolBudget.Role, url: String) -> (any Database)? {
        guard url == databaseURL else { return nil }
        if role == .messageWrite { return databasesByRole[role] }
        return databasesByRole[role] ?? databasesByRole[.foreground]
    }

    func initializationDatabase(for url: String) -> (any Database)? {
        url == databaseURL ? initializationControlDatabase : nil
    }

    /// Counts each actual composed pool once; facades share the same gates.
    /// Physical addresses and schemas never enter the exported snapshot.
    private var physicalLoanDatabases: [V2EventLoopBalancedDatabase] {
        V2PostgresWorkloadPoolBudget.Role.allCases.compactMap { databasesByRole[$0] }
            + [initializationControlDatabase, directSendControlPool.database]
    }

    func loanMetricsSnapshot() -> V2PhysicalDatabaseLoanMetricsSnapshot {
        var total = V2PhysicalDatabaseLoanMetricsSnapshot()
        for database in physicalLoanDatabases {
            let snapshot = database.loanMetricsSnapshot()
            for loanClass in V2PhysicalDatabaseLoanClass.allCases {
                let value = snapshot.classes[loanClass, default: .init()]
                var aggregate = total.classes[loanClass, default: .init()]
                aggregate.inFlight += value.inFlight
                aggregate.queued += value.queued
                let granted = aggregate.granted.addingReportingOverflow(value.granted)
                let rejected = aggregate.rejected.addingReportingOverflow(value.rejected)
                aggregate.granted = granted.overflow ? .max : granted.partialValue
                aggregate.rejected = rejected.overflow ? .max : rejected.partialValue
                for (reason, count) in value.rejections {
                    let sum = aggregate.rejections[reason, default: 0].addingReportingOverflow(count)
                    aggregate.rejections[reason] = sum.overflow ? .max : sum.partialValue
                }
                total.classes[loanClass] = aggregate
            }
            for source in V2DatabaseLoanSource.allCases {
                total.observations[source, default: .init()].merge(
                    snapshot.observations[source, default: .init()])
            }
        }
        return total
    }

    /// Call only after workers and actors have stopped issuing renewal/cleanup
    /// work. Closing the gates rejects pending loans and awaits actual borrowers.
    func loanMetricsByPool() -> [V2DatabasePoolLoanMetrics] {
        var pools: [(V2DatabasePoolMetricClass, [V2EventLoopBalancedDatabase])] =
            V2PostgresWorkloadPoolBudget.Role.allCases.map { role in
                (GatewayPoolMetricsTopology.metricClass(for: role),
                 databasesByRole[role].map { [$0] } ?? [])
            }
        pools.append((.initialization, [initializationControlDatabase]))
        pools.append((.directSendControl, [directSendControlPool.database]))
        return pools.compactMap { kind, databases in
            guard !databases.isEmpty else { return nil }
            var classes: [V2PhysicalDatabaseLoanClass: V2DatabaseLoanClassMetrics] = [:]
            let snapshots = databases.map { $0.loanMetricsSnapshot() }
            for loanClass in V2PhysicalDatabaseLoanClass.allCases {
                var inFlight = 0, queued = 0, granted: UInt64 = 0, rejected: UInt64 = 0
                var reasons: [V2DatabaseLoanRejectionReason: UInt64] = [:]
                for snapshot in snapshots {
                    let value = snapshot.classes[loanClass, default: .init()]
                    inFlight += value.inFlight; queued += value.queued
                    granted += value.granted; rejected += value.rejected
                    for (reason, count) in value.rejections { reasons[reason, default: 0] += count }
                }
                classes[loanClass] = .init(inFlight: inFlight, queued: queued, granted: granted,
                    rejected: rejected, rejections: reasons)
            }
            return .init(poolClass: kind, ordinary: classes[.ordinary]!, activation: classes[.activation]!,
                         sync: classes[.sync]!, renewal: classes[.renewal]!)
        }
    }

    func shutdownLoans() async {
        for database in physicalLoanDatabases { await database.shutdownLoans() }
    }

    static func build(
        configuration: V2GatewayRuntimeConfiguration,
        resources: V2DatabaseWorkloadResources,
        logger: Logger,
        actorConfiguration: V2RoomActorApplicationConfiguration
    ) async throws -> Self {
        if !actorConfiguration.isSingleCoreIngress { try configuration.requirePersistentMessageWritePool() }
        let applicationName = actorConfiguration.hostIdentity.map(V2ActorPostgresSessionIdentity.applicationName)
        let workloads = resources
        // Routing, policy and room identity are foreground control dependencies.
        // Their independent pools must not inherit the background EventLoop either.
        let resources = workloads.resources(for: .foreground)
        let allControlEventLoops = Array(resources.eventLoopGroup.makeIterator())
        let controlEventLoops = Array(allControlEventLoops.prefix(configuration.databaseNonMessagePoolEventLoopThreads))
        let expectedControlLoops = configuration.databaseWorkloadPoolIsolationEnabled
            ? configuration.databaseNonMessagePoolEventLoopThreads : configuration.databasePolicy.eventLoopThreads
        guard allControlEventLoops.count == expectedControlLoops,
              !configuration.databaseWorkloadPoolIsolationEnabled || actorConfiguration.isSingleCoreIngress || workloads.messageWrite != nil else {
            throw V2RoomWriteStoreError.corruptPersistenceState
        }
        let url = configuration.databaseURL
        var databasesByRole: [V2PostgresWorkloadPoolBudget.Role: V2EventLoopBalancedDatabase] = [:]
        let databaseRoles: [V2PostgresWorkloadPoolBudget.Role] =
            configuration.databaseWorkloadPoolIsolationEnabled
                ? V2PostgresWorkloadPoolBudget.Role.allCases.filter {
                    configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: $0) > 0
                        && !(actorConfiguration.isSingleCoreIngress && ($0 == .messageWrite || $0 == .projection))
                }
                : [.foreground]
        for role in databaseRoles {
            let roleResources = workloads.resources(for: role)
            let roleEventLoops = Array(roleResources.eventLoopGroup.makeIterator()).prefix(configuration.databasePoolEventLoopCount(for: role))
            guard roleEventLoops.count == configuration.databasePoolEventLoopCount(for: role) ||
                !configuration.databaseWorkloadPoolIsolationEnabled else {
                throw V2RoomWriteStoreError.corruptPersistenceState
            }
            let identifier: DatabaseID = role == .foreground
                ? .psql
                : DatabaseID(string: "gateway-\(role.rawValue)-pool-0")
            let capacity = configuration.databaseWorkloadPoolIsolationEnabled
                ? configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: role)
                : configuration.databasePolicy.maximumConnectionsPerEventLoop
            let loanPolicy = try V2PhysicalDatabaseLoanPolicy(
                maximumConnections: capacity,
                reservedRenewalConnections: role == .foreground ? min(2, max(0, capacity - 1)) :
                    (role == .maintenance ? min(1, max(0, capacity - 1)) : 0),
                maximumQueued: configuration.foregroundWriteDatabaseWorkMaximumQueued,
                maximumWait: .milliseconds(configuration.databasePolicy.poolTimeoutMilliseconds),
                lendsIdleRenewalConnections: role == .foreground)
            roleResources.databases.use(
                try postgresDatabaseConfiguration(
                    url: url,
                    policy: configuration.databasePolicy,
                    applicationName: applicationName,
                    maximumConnectionsPerEventLoop: capacity,
                    sessionTimeouts: role == .foreground || role == .messageWrite ? .default : nil,
                    unixSocketPath: role == .messageWrite ? configuration.messageWriteUnixSockets[url] : nil,
                    prepareRoomQueries: (role == .messageWrite || role == .foreground)
                        && ProcessInfo.processInfo.environment["IM_V2_MESSAGE_WRITE_PREPARED_QUERIES_ENABLED"] != "false",
                    prepareSyncQueries: role == .sync ||
                        (role == .foreground && !configuration.databaseWorkloadPoolIsolationEnabled)
                ),
                as: identifier
            )
            let eventLoopPool = try V2EventLoopDatabasePool(
                databases: roleResources.databases, logger: logger,
                identifier: identifier,
                eventLoops: Array(roleEventLoops), loanPolicy: loanPolicy,
                sessionTimeouts: role == .foreground || role == .messageWrite ? .default : nil
            )
            // 逐一验证每个 EventLoop 所属连接池的会话 GUC。
            // 若只使用一个长期存活的 `app.db(identifier)` 句柄，所有 Store
            // 都会绑定到同一个连接池，配置的逐 EventLoop 连接数便无法生效。
            for eventLoopDatabase in eventLoopPool.eventLoopDatabases {
                if role == .foreground || role == .messageWrite {
                    try await V2PostgresSessionReadiness.verify(database: eventLoopDatabase, timeouts: .default, applicationName: applicationName)
                } else {
                    try await V2PostgresSessionReadiness.verify(database: eventLoopDatabase, policy: configuration.databasePolicy, applicationName: applicationName)
                }
            }
            databasesByRole[role] = eventLoopPool.database
        }
        let initializationResources = workloads.initialization
        let initializationLoops = Array(initializationResources.eventLoopGroup.makeIterator())
        let initializationID = DatabaseID(string: "gateway-initialization-pool-0")
        initializationResources.databases.use(try postgresDatabaseConfiguration(url: url,
            policy: configuration.databasePolicy, applicationName: applicationName,
            maximumConnectionsPerEventLoop: configuration.initializationConnectionsPerEventLoop), as: initializationID)
        let initializationPool = try V2EventLoopDatabasePool(databases: initializationResources.databases, logger: logger,
            identifier: initializationID, eventLoops: initializationLoops,
            loanPolicy: .init(maximumConnections: configuration.initializationConnectionsPerEventLoop,
                reservedRenewalConnections: 0, maximumQueued: configuration.interactiveReadDatabaseWorkMaximumQueued,
                maximumWait: .milliseconds(configuration.databasePolicy.poolTimeoutMilliseconds)))
        for database in initializationPool.eventLoopDatabases {
            try await V2PostgresSessionReadiness.verify(database: database, policy: configuration.databasePolicy,
                applicationName: applicationName)
        }
        let initializationControlDatabase = initializationPool.database
        func databaseForRole(
            for role: V2PostgresWorkloadPoolBudget.Role,
            url: String
        ) -> (any Database)? {
            guard url == configuration.databaseURL else { return nil }
            return databasesByRole[role] ?? databasesByRole[.foreground]
        }
        guard let database = databaseForRole(for: .foreground, url: configuration.databaseURL),
              let syncControlDatabase = databaseForRole(for: .sync, url: configuration.databaseURL),
              let deliveryDatabase = databaseForRole(for: .delivery, url: configuration.databaseURL),
              let maintenanceDatabase = databaseForRole(for: .maintenance, url: configuration.databaseURL)
        else { throw V2RoomWriteStoreError.corruptPersistenceState }

        // 独立控制连接持有路由围栏，数据连接先提交源端再投递到当前归属。
        // 即使关闭工作类别隔离也不能合并这两个池；总连接数已在配置阶段计入预算。
        let userStateRouteDatabaseID = DatabaseID(string: "gateway-user-state-route")
        resources.databases.use(try postgresDatabaseConfiguration(
            url: configuration.databaseURL,
            policy: configuration.databasePolicy,
            applicationName: applicationName,
            maximumConnectionsPerEventLoop: 1
        ), as: userStateRouteDatabaseID)
        let userStateRoutePool = try V2EventLoopDatabasePool(
            databases: resources.databases, logger: logger, identifier: userStateRouteDatabaseID, eventLoops: controlEventLoops
        )
        for routeDatabase in userStateRoutePool.eventLoopDatabases {
            try await V2PostgresSessionReadiness.verify(database: routeDatabase, policy: configuration.databasePolicy, applicationName: applicationName)
        }
        let userStateRouter = V2PostgresUserShardRouter(database: userStateRoutePool.database, route: configuration.userShardRoute)

        let directSendControlID = DatabaseID(string: "gateway-direct-send-control")
        resources.databases.use(try postgresDatabaseConfiguration(url: configuration.databaseURL,
            policy: configuration.databasePolicy,
            applicationName: applicationName,
            maximumConnectionsPerEventLoop: configuration.directSendControlConnectionsPerEventLoop),
            as: directSendControlID)
        let directSendControlPool = try V2EventLoopDatabasePool(databases: resources.databases, logger: logger,
            identifier: directSendControlID, eventLoops: controlEventLoops,
            loanPolicy: try .init(maximumConnections: configuration.directSendControlConnectionsPerEventLoop,
                reservedRenewalConnections: 0,
                maximumQueued: configuration.interactiveReadDatabaseWorkMaximumQueued,
                maximumWait: .milliseconds(configuration.databasePolicy.poolTimeoutMilliseconds)))
        for policyDatabase in directSendControlPool.eventLoopDatabases {
            try await V2PostgresSessionReadiness.verify(database: policyDatabase, policy: configuration.databasePolicy, applicationName: applicationName)
        }

        // Room identity initialization has a control-only read pool. Message
        // Owner databases no longer allocate authorization resolution pools.
        let identityID = DatabaseID(string: "gateway-room-identity-control")
        resources.databases.use(try postgresDatabaseConfiguration(url: configuration.databaseURL,
            policy: configuration.databasePolicy, applicationName: applicationName, maximumConnectionsPerEventLoop: 1), as: identityID)
        let identityPool = try V2EventLoopDatabasePool(databases: resources.databases, logger: logger,
            identifier: identityID, eventLoops: controlEventLoops)
        for member in identityPool.eventLoopDatabases {
            try await V2PostgresSessionReadiness.verify(database: member, policy: configuration.databasePolicy, applicationName: applicationName)
        }
        let roomIdentityControlDatabase: any Database = identityPool.database

        try await V2SchemaReadiness.verify(database: database)
        try await V2RealtimeJournalSchemaReadiness.verify(database: database)
        try await V2CapacityProfileReadiness.verify(database: database, schema: "im_v2",
            profile: configuration.capacityProfile)
        func shardLocations(
            for role: V2PostgresWorkloadPoolBudget.Role
        ) throws -> [V2UserShardStorageLocation] {
            try configuration.userShardStorage.map { storage in
                guard let shardDatabase = databaseForRole(for: role, url: storage.databaseURL)
                else { throw V2RoomWriteStoreError.corruptPersistenceState }
                return try .init(
                    bucket: storage.bucket,
                    database: shardDatabase,
                    schema: storage.schema
                )
            }
        }
        let syncShardLocations = try shardLocations(for: .sync)
        let deliveryShardLocations = try shardLocations(for: .delivery)
        let projectionShardLocations = try shardLocations(for: .projection)
        let maintenanceShardLocations = try shardLocations(for: .maintenance)
        var roomShardDatabases: [String: any Database] = [:]
        for storage in configuration.roomShardStorage {
            guard let shardDatabase = databaseForRole(
                for: .foreground, url: storage.databaseURL
            ) else { throw V2RoomWriteStoreError.corruptPersistenceState }
            roomShardDatabases[storage.shardID] = shardDatabase
        }
        let syncUserShardStorage = try V2StaticUserShardStorageRegistry(
            locations: syncShardLocations
        )
        let deliveryUserShardStorage = try V2StaticUserShardStorageRegistry(
            locations: deliveryShardLocations
        )
        let maintenanceUserShardStorage = try V2StaticUserShardStorageRegistry(
            locations: maintenanceShardLocations
        )
        return .init(
            databaseURL: url,
            workloadRoles: databaseRoles,
            databasesByRole: databasesByRole,
            initializationControlDatabase: initializationControlDatabase,
            database: database,
            syncControlDatabase: syncControlDatabase,
            deliveryDatabase: deliveryDatabase,
            maintenanceDatabase: maintenanceDatabase,
            userStateRouter: userStateRouter,
            directSendControlPool: directSendControlPool,
            roomIdentityControlDatabase: roomIdentityControlDatabase,
            projectionShardLocations: projectionShardLocations,
            maintenanceShardLocations: maintenanceShardLocations,
            roomShardDatabases: roomShardDatabases,
            syncUserShardStorage: syncUserShardStorage,
            deliveryUserShardStorage: deliveryUserShardStorage,
            maintenanceUserShardStorage: maintenanceUserShardStorage
        )
    }
}

private func postgresDatabaseConfiguration(
    url: String,
    policy: V2PostgresRuntimePolicy,
    applicationName: String?,
    maximumConnectionsPerEventLoop: Int,
    sessionTimeouts: V2RoomActivationSQLTimeouts? = nil,
    unixSocketPath: String? = nil,
    prepareRoomQueries: Bool = false,
    prepareSyncQueries: Bool = false
) throws -> DatabaseConfigurationFactory {
    var configuration = try SQLPostgresConfiguration(url: url)
    if let unixSocketPath {
        configuration.coreConfiguration = .init(unixSocketPath: unixSocketPath,
            username: configuration.coreConfiguration.username,
            password: configuration.coreConfiguration.password,
            database: configuration.coreConfiguration.database)
    }
    if let applicationName {
        configuration.coreConfiguration.options.additionalStartupParameters.removeAll { $0.0 == "application_name" }
        configuration.coreConfiguration.options.additionalStartupParameters.append(("application_name", applicationName))
    }
    if prepareRoomQueries {
        configuration.coreConfiguration.options.preparedQuerySQLPrefixes += [
            "/* imv2_plain_direct_append */", "/* imv2_room_pull_snapshot */"
        ]
    }
    if prepareSyncQueries {
        configuration.coreConfiguration.options.preparedQuerySQLPrefixes += PostgresV2SyncStore.preparedSQLPrefixes
    }
    if prepareRoomQueries || prepareSyncQueries {
        configuration.coreConfiguration.options.preparedQueryCacheCapacity = 16
    }
    configuration.coreConfiguration.options.connectTimeout = .milliseconds(
        Int64(policy.connectTimeoutMilliseconds)
    )
    configuration.coreConfiguration.options.additionalStartupParameters.append(
        contentsOf: sessionTimeouts?.startupParameters ?? policy.startupParameters
    )
    return .postgres(
        configuration: configuration,
        maxConnectionsPerEventLoop: maximumConnectionsPerEventLoop,
        connectionPoolTimeout: .milliseconds(Int64(policy.poolTimeoutMilliseconds))
    )
}
