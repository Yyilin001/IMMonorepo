import Foundation
import IMActorApplication
import IMServerContracts
import FluentKit
import FluentPostgresDriver
import IMServer
import IMServerInfrastructure
import Logging

/// 网关使用的数据库句柄和物理拓扑。构建完成后，所有连接池与 Schema 均已验证。
/// 连接池本身由调用方持有的 `DatabaseResources` 负责关闭。
struct GatewayDatabaseTopology {
    let workloadRoles: [PostgresWorkloadPoolBudget.Role]
    private let databasesByRole: [PostgresWorkloadPoolBudget.Role: EventLoopBalancedDatabase]
    let initializationControlDatabase: EventLoopBalancedDatabase
    let database: any Database
    let syncControlDatabase: any Database
    let deliveryDatabase: any Database
    let maintenanceDatabase: any Database
    let userStateRouter: PostgresUserShardRouter
    let directSendControlPool: EventLoopDatabasePool
    let roomIdentityControlDatabase: any Database
    let projectionLocation: UserShardStorageLocation
    let maintenanceLocation: UserShardStorageLocation
    let syncUserShardStorage: StaticUserShardStorageRegistry
    let deliveryUserShardStorage: StaticUserShardStorageRegistry
    let maintenanceUserShardStorage: StaticUserShardStorageRegistry

    var messageWriteDatabase: (any Database)? { databasesByRole[.messageWrite] }

    /// Counts each actual composed pool once; facades share the same gates.
    /// Physical addresses and schemas never enter the exported snapshot.
    private var physicalLoanDatabases: [EventLoopBalancedDatabase] {
        PostgresWorkloadPoolBudget.Role.allCases.compactMap { databasesByRole[$0] }
            + [initializationControlDatabase, directSendControlPool.database]
    }

    func loanMetricsSnapshot() -> PhysicalDatabaseLoanMetricsSnapshot {
        var total = PhysicalDatabaseLoanMetricsSnapshot()
        for database in physicalLoanDatabases {
            let snapshot = database.loanMetricsSnapshot()
            for loanClass in PhysicalDatabaseLoanClass.allCases {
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
            for source in DatabaseLoanSource.allCases {
                total.observations[source, default: .init()].merge(
                    snapshot.observations[source, default: .init()])
            }
        }
        return total
    }

    func loanMetricsByPool() -> [DatabasePoolLoanMetrics] {
        var pools = PostgresWorkloadPoolBudget.Role.allCases.compactMap { role in
            databasesByRole[role].map { (GatewayPoolMetricsTopology.metricClass(for: role), $0) }
        }
        pools.append((.initialization, initializationControlDatabase))
        pools.append((.directSendControl, directSendControlPool.database))
        return pools.map { kind, database in
            let classes = database.loanMetricsSnapshot().classes
            func metrics(_ loanClass: PhysicalDatabaseLoanClass) -> DatabaseLoanClassMetrics {
                let value = classes[loanClass, default: .init()]
                return .init(inFlight: value.inFlight, queued: value.queued, granted: value.granted,
                    rejected: value.rejected, rejections: value.rejections)
            }
            return .init(poolClass: kind, ordinary: metrics(.ordinary), activation: metrics(.activation),
                sync: metrics(.sync), renewal: metrics(.renewal))
        }
    }

    /// Stop workers and actors before closing the gates and awaiting actual borrowers.
    func shutdownLoans() async {
        for database in physicalLoanDatabases { await database.shutdownLoans() }
    }

    static func build(
        configuration: GatewayRuntimeConfiguration,
        resources: DatabaseWorkloadResources,
        logger: Logger,
        actorConfiguration: RoomActorApplicationConfiguration
    ) async throws -> Self {
        if !actorConfiguration.isSingleCoreIngress { try configuration.requirePersistentMessageWritePool() }
        let applicationName = actorConfiguration.hostIdentity.map(ActorPostgresSessionIdentity.applicationName)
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
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let url = configuration.databaseURL
        var databasesByRole: [PostgresWorkloadPoolBudget.Role: EventLoopBalancedDatabase] = [:]
        let databaseRoles: [PostgresWorkloadPoolBudget.Role] =
            configuration.databaseWorkloadPoolIsolationEnabled
                ? PostgresWorkloadPoolBudget.Role.allCases.filter {
                    configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: $0) > 0
                        && !(actorConfiguration.isSingleCoreIngress && ($0 == .messageWrite || $0 == .projection))
                }
                : [.foreground]
        for role in databaseRoles {
            let roleResources = workloads.resources(for: role)
            let roleEventLoops = Array(roleResources.eventLoopGroup.makeIterator()).prefix(configuration.databasePoolEventLoopCount(for: role))
            guard roleEventLoops.count == configuration.databasePoolEventLoopCount(for: role) ||
                !configuration.databaseWorkloadPoolIsolationEnabled else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let identifier: DatabaseID = role == .foreground
                ? .psql
                : DatabaseID(string: "gateway-\(role.rawValue)-pool-0")
            let capacity = configuration.databaseWorkloadPoolIsolationEnabled
                ? configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: role)
                : configuration.databasePolicy.maximumConnectionsPerEventLoop
            let loanPolicy = try PhysicalDatabaseLoanPolicy(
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
                    unixSocketPath: configuration.databasePoolUnixSocket ?? (role == .messageWrite ? configuration.messageWriteUnixSockets[url] : nil),
                    prepareRoomQueries: (role == .messageWrite || role == .foreground)
                        && ProcessInfo.processInfo.environment["IM_MESSAGE_WRITE_PREPARED_QUERIES_ENABLED"] != "false",
                    prepareSyncQueries: role == .sync ||
                        (role == .foreground && !configuration.databaseWorkloadPoolIsolationEnabled)
                ),
                as: identifier
            )
            let eventLoopPool = try EventLoopDatabasePool(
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
                    try await PostgresSessionReadiness.verify(database: eventLoopDatabase, timeouts: .default, applicationName: applicationName)
                } else {
                    try await PostgresSessionReadiness.verify(database: eventLoopDatabase, policy: configuration.databasePolicy, applicationName: applicationName)
                }
            }
            databasesByRole[role] = eventLoopPool.database
        }
        let initializationResources = workloads.initialization
        let initializationLoops = Array(initializationResources.eventLoopGroup.makeIterator())
        let initializationID = DatabaseID(string: "gateway-initialization-pool-0")
        initializationResources.databases.use(try postgresDatabaseConfiguration(url: url,
            policy: configuration.databasePolicy, applicationName: applicationName,
            maximumConnectionsPerEventLoop: configuration.initializationConnectionsPerEventLoop,
            unixSocketPath: configuration.databasePoolUnixSocket), as: initializationID)
        let initializationPool = try EventLoopDatabasePool(databases: initializationResources.databases, logger: logger,
            identifier: initializationID, eventLoops: initializationLoops,
            loanPolicy: .init(maximumConnections: configuration.initializationConnectionsPerEventLoop,
                reservedRenewalConnections: 0, maximumQueued: configuration.interactiveReadDatabaseWorkMaximumQueued,
                maximumWait: .milliseconds(configuration.databasePolicy.poolTimeoutMilliseconds)))
        for database in initializationPool.eventLoopDatabases {
            try await PostgresSessionReadiness.verify(database: database, policy: configuration.databasePolicy,
                applicationName: applicationName)
        }
        let initializationControlDatabase = initializationPool.database
        guard let database = databasesByRole[.foreground] else { throw RoomWriteStoreError.corruptPersistenceState }
        let syncControlDatabase = databasesByRole[.sync] ?? database
        let deliveryDatabase = databasesByRole[.delivery] ?? database
        let maintenanceDatabase = databasesByRole[.maintenance] ?? database

        // 独立控制连接持有路由围栏，数据连接先提交源端再投递到当前归属。
        // 即使关闭工作类别隔离也不能合并这两个池；总连接数已在配置阶段计入预算。
        let userStateRouteDatabaseID = DatabaseID(string: "gateway-user-state-route")
        resources.databases.use(try postgresDatabaseConfiguration(
            url: configuration.databaseURL,
            policy: configuration.databasePolicy,
            applicationName: applicationName,
            maximumConnectionsPerEventLoop: 1, unixSocketPath: configuration.databasePoolUnixSocket
        ), as: userStateRouteDatabaseID)
        let userStateRoutePool = try EventLoopDatabasePool(
            databases: resources.databases, logger: logger, identifier: userStateRouteDatabaseID, eventLoops: controlEventLoops
        )
        for routeDatabase in userStateRoutePool.eventLoopDatabases {
            try await PostgresSessionReadiness.verify(database: routeDatabase, policy: configuration.databasePolicy, applicationName: applicationName)
        }
        let userStateRouter = PostgresUserShardRouter(database: userStateRoutePool.database, route: configuration.userShardRoute)

        let directSendControlID = DatabaseID(string: "gateway-direct-send-control")
        resources.databases.use(try postgresDatabaseConfiguration(url: configuration.databaseURL,
            policy: configuration.databasePolicy,
            applicationName: applicationName,
            maximumConnectionsPerEventLoop: configuration.directSendControlConnectionsPerEventLoop,
            unixSocketPath: configuration.databasePoolUnixSocket),
            as: directSendControlID)
        let directSendControlPool = try EventLoopDatabasePool(databases: resources.databases, logger: logger,
            identifier: directSendControlID, eventLoops: controlEventLoops,
            loanPolicy: try .init(maximumConnections: configuration.directSendControlConnectionsPerEventLoop,
                reservedRenewalConnections: 0,
                maximumQueued: configuration.interactiveReadDatabaseWorkMaximumQueued,
                maximumWait: .milliseconds(configuration.databasePolicy.poolTimeoutMilliseconds)))
        for policyDatabase in directSendControlPool.eventLoopDatabases {
            try await PostgresSessionReadiness.verify(database: policyDatabase, policy: configuration.databasePolicy, applicationName: applicationName)
        }

        // Room identity initialization has a control-only read pool. Message
        // Owner databases no longer allocate authorization resolution pools.
        let identityID = DatabaseID(string: "gateway-room-identity-control")
        resources.databases.use(try postgresDatabaseConfiguration(url: configuration.databaseURL,
            policy: configuration.databasePolicy, applicationName: applicationName, maximumConnectionsPerEventLoop: 1,
            unixSocketPath: configuration.databasePoolUnixSocket), as: identityID)
        let identityPool = try EventLoopDatabasePool(databases: resources.databases, logger: logger,
            identifier: identityID, eventLoops: controlEventLoops)
        for member in identityPool.eventLoopDatabases {
            try await PostgresSessionReadiness.verify(database: member, policy: configuration.databasePolicy, applicationName: applicationName)
        }
        let roomIdentityControlDatabase: any Database = identityPool.database

        try await SchemaReadiness.verify(database: database)
        try await RealtimeJournalSchemaReadiness.verify(database: database)
        try await CapacityProfileReadiness.verify(database: database, schema: "im",
            profile: configuration.capacityProfile)
        let user = configuration.fixedStorage.user
        func location(_ database: any Database) throws -> UserShardStorageLocation {
            try .init(bucket: user.bucket, database: database, schema: user.schema)
        }
        let projectionLocation = try location(databasesByRole[.projection] ?? database)
        let maintenanceLocation = try location(maintenanceDatabase)
        let syncUserShardStorage = try StaticUserShardStorageRegistry(locations: [location(syncControlDatabase)])
        let deliveryUserShardStorage = try StaticUserShardStorageRegistry(locations: [location(deliveryDatabase)])
        let maintenanceUserShardStorage = try StaticUserShardStorageRegistry(locations: [maintenanceLocation])
        return .init(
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
            projectionLocation: projectionLocation,
            maintenanceLocation: maintenanceLocation,
            syncUserShardStorage: syncUserShardStorage,
            deliveryUserShardStorage: deliveryUserShardStorage,
            maintenanceUserShardStorage: maintenanceUserShardStorage
        )
    }
}

private func postgresDatabaseConfiguration(
    url: String,
    policy: PostgresRuntimePolicy,
    applicationName: String?,
    maximumConnectionsPerEventLoop: Int,
    sessionTimeouts: RoomActivationSQLTimeouts? = nil,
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
            "/* im_plain_direct_append */", "/* im_room_pull_snapshot */"
        ]
    }
    if prepareSyncQueries {
        configuration.coreConfiguration.options.preparedQuerySQLPrefixes += PostgresSyncStore.preparedSQLPrefixes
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
