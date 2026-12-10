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
    let projectionLocations: [UserShardStorageLocation]
    let maintenanceLocations: [UserShardStorageLocation]
    let syncUserShardStorage: StaticUserShardStorageRegistry
    let deliveryUserShardStorage: StaticUserShardStorageRegistry
    let maintenanceUserShardStorage: StaticUserShardStorageRegistry
    private let externalForegroundByURL: [String: EventLoopBalancedDatabase]
    private let externalMessageWriteByURL: [String: EventLoopBalancedDatabase]

    var messageWriteDatabase: (any Database)? { databasesByRole[.messageWrite] }

    func database(forURL targetURL: String, preferredRole: PostgresWorkloadPoolBudget.Role = .foreground) -> any Database {
        if let external = externalForegroundByURL[targetURL] {
            if preferredRole == .messageWrite, let writeDB = externalMessageWriteByURL[targetURL] {
                return writeDB
            }
            return external
        }
        return databasesByRole[preferredRole] ?? database
    }

    func roomDatabase(for shard: RoomShardStorageConfiguration, preferredRole: PostgresWorkloadPoolBudget.Role = .foreground) -> any Database {
        database(forURL: shard.databaseURL, preferredRole: preferredRole)
    }

    func roomInitializationDatabase(for shard: RoomShardStorageConfiguration) -> any Database {
        if let external = externalForegroundByURL[shard.databaseURL] {
            return external
        }
        return initializationControlDatabase
    }

    func roomMessageWriteDatabase(for shard: RoomShardStorageConfiguration) -> (any Database)? {
        if let externalWrite = externalMessageWriteByURL[shard.databaseURL] {
            return externalWrite
        }
        if let external = externalForegroundByURL[shard.databaseURL] {
            return external
        }
        return messageWriteDatabase
    }

    /// Counts each actual composed pool once; facades share the same gates.
    /// Physical addresses and schemas never enter the exported snapshot.
    private var physicalLoanDatabases: [EventLoopBalancedDatabase] {
        PostgresWorkloadPoolBudget.Role.allCases.compactMap { databasesByRole[$0] }
            + [initializationControlDatabase, directSendControlPool.database]
            + externalForegroundByURL.keys.sorted().compactMap { externalForegroundByURL[$0] }
            + externalMessageWriteByURL.keys.sorted().compactMap { externalMessageWriteByURL[$0] }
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
        let expectedControlLoops = configuration.databaseNonMessagePoolEventLoopThreads
        guard allControlEventLoops.count == expectedControlLoops,
              actorConfiguration.isSingleCoreIngress || workloads.messageWrite != nil else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let url = configuration.databaseURL
        var databasesByRole: [PostgresWorkloadPoolBudget.Role: EventLoopBalancedDatabase] = [:]
        let databaseRoles: [PostgresWorkloadPoolBudget.Role] =
            PostgresWorkloadPoolBudget.Role.allCases.filter {
                configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: $0) > 0
                    && !(actorConfiguration.isSingleCoreIngress && ($0 == .messageWrite || $0 == .projection))
            }
        for role in databaseRoles {
            let roleResources = workloads.resources(for: role)
            let roleEventLoops = Array(roleResources.eventLoopGroup.makeIterator()).prefix(configuration.databasePoolEventLoopCount(for: role))
            guard roleEventLoops.count == configuration.databasePoolEventLoopCount(for: role) else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            let identifier: DatabaseID = role == .foreground
                ? .psql
                : DatabaseID(string: "gateway-\(role.rawValue)-pool-0")
            let capacity = configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: role)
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
                    prepareRoomQueries: role == .messageWrite || role == .foreground,
                    prepareSyncQueries: role == .sync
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
        let userStateRouter = try PostgresUserShardRouter(database: userStateRoutePool.database, routes: configuration.userShardRoutes)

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

        let hostedShardURLs = Set(
            actorConfiguration.allowedShards.compactMap { configuration.fixedStorage.roomsByID[$0]?.databaseURL }
        )
        let externalURLs = Set(
            configuration.fixedStorage.rooms.map(\.databaseURL)
                + configuration.fixedStorage.users.map(\.databaseURL)
        ).subtracting([url]).sorted()
        var externalForegroundByURL: [String: EventLoopBalancedDatabase] = [:]
        var externalMessageWriteByURL: [String: EventLoopBalancedDatabase] = [:]
        let foregroundCapacity = max(1, configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: .foreground))
        for (index, externalURL) in externalURLs.enumerated() {
            let externalID = DatabaseID(string: "gateway-external-foreground-\(index)")
            let externalLoan = try PhysicalDatabaseLoanPolicy(
                maximumConnections: foregroundCapacity,
                reservedRenewalConnections: min(1, max(0, foregroundCapacity - 1)),
                maximumQueued: configuration.foregroundWriteDatabaseWorkMaximumQueued,
                maximumWait: .milliseconds(configuration.databasePolicy.poolTimeoutMilliseconds),
                lendsIdleRenewalConnections: true
            )
            resources.databases.use(
                try postgresDatabaseConfiguration(
                    url: externalURL,
                    policy: configuration.databasePolicy,
                    applicationName: applicationName,
                    maximumConnectionsPerEventLoop: foregroundCapacity,
                    sessionTimeouts: .default,
                    unixSocketPath: configuration.databasePoolUnixSocket,
                    prepareRoomQueries: true,
                    prepareSyncQueries: true
                ),
                as: externalID
            )
            let externalPool = try EventLoopDatabasePool(
                databases: resources.databases,
                logger: logger,
                identifier: externalID,
                eventLoops: controlEventLoops,
                loanPolicy: externalLoan,
                sessionTimeouts: .default
            )
            for member in externalPool.eventLoopDatabases {
                try await PostgresSessionReadiness.verify(
                    database: member,
                    timeouts: .default,
                    applicationName: applicationName
                )
            }
            try await SchemaReadiness.verify(database: externalPool.database)
            try await RealtimeJournalSchemaReadiness.verify(database: externalPool.database)
            externalForegroundByURL[externalURL] = externalPool.database

            if !actorConfiguration.isSingleCoreIngress, hostedShardURLs.contains(externalURL) {
                let writeCapacity = configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: .messageWrite)
                if writeCapacity > 0 {
                    let writeResources = workloads.resources(for: .messageWrite)
                    let writeLoops = Array(writeResources.eventLoopGroup.makeIterator())
                        .prefix(configuration.databasePoolEventLoopCount(for: .messageWrite))
                    let writeID = DatabaseID(string: "gateway-external-message-write-\(index)")
                    let writeLoan = try PhysicalDatabaseLoanPolicy(
                        maximumConnections: writeCapacity,
                        reservedRenewalConnections: 0,
                        maximumQueued: configuration.foregroundWriteDatabaseWorkMaximumQueued,
                        maximumWait: .milliseconds(configuration.databasePolicy.poolTimeoutMilliseconds),
                        lendsIdleRenewalConnections: false
                    )
                    writeResources.databases.use(
                        try postgresDatabaseConfiguration(
                            url: externalURL,
                            policy: configuration.databasePolicy,
                            applicationName: applicationName,
                            maximumConnectionsPerEventLoop: writeCapacity,
                            sessionTimeouts: .default,
                            unixSocketPath: configuration.databasePoolUnixSocket ?? configuration.messageWriteUnixSockets[externalURL],
                            prepareRoomQueries: true,
                            prepareSyncQueries: false
                        ),
                        as: writeID
                    )
                    let writePool = try EventLoopDatabasePool(
                        databases: writeResources.databases,
                        logger: logger,
                        identifier: writeID,
                        eventLoops: Array(writeLoops),
                        loanPolicy: writeLoan,
                        sessionTimeouts: .default
                    )
                    for member in writePool.eventLoopDatabases {
                        try await PostgresSessionReadiness.verify(
                            database: member,
                            timeouts: .default,
                            applicationName: applicationName
                        )
                    }
                    externalMessageWriteByURL[externalURL] = writePool.database
                }
            }
        }

        func userDB(_ userShard: UserShardStorageConfiguration, localRoleDB: any Database) -> any Database {
            externalForegroundByURL[userShard.databaseURL] ?? localRoleDB
        }
        let primaryUser = configuration.fixedStorage.user
        let projectionLocation = try UserShardStorageLocation(
            bucket: primaryUser.bucket,
            database: userDB(primaryUser, localRoleDB: databasesByRole[.projection] ?? database),
            schema: primaryUser.schema
        )
        let maintenanceLocation = try UserShardStorageLocation(
            bucket: primaryUser.bucket,
            database: userDB(primaryUser, localRoleDB: maintenanceDatabase),
            schema: primaryUser.schema
        )
        var seenUserPhysicalKeys: Set<String> = []
        var projectionLocations: [UserShardStorageLocation] = []
        var maintenanceLocations: [UserShardStorageLocation] = []
        for userShard in configuration.fixedStorage.users {
            let physicalKey = "\(userShard.databaseURL)\u{0}\(userShard.schema)"
            guard seenUserPhysicalKeys.insert(physicalKey).inserted else { continue }
            projectionLocations.append(try UserShardStorageLocation(
                bucket: userShard.bucket,
                database: userDB(userShard, localRoleDB: databasesByRole[.projection] ?? database),
                schema: userShard.schema
            ))
            maintenanceLocations.append(try UserShardStorageLocation(
                bucket: userShard.bucket,
                database: userDB(userShard, localRoleDB: maintenanceDatabase),
                schema: userShard.schema
            ))
        }
        let syncUserShardStorage = try StaticUserShardStorageRegistry(
            locations: configuration.fixedStorage.users.map {
                try .init(bucket: $0.bucket, database: userDB($0, localRoleDB: syncControlDatabase), schema: $0.schema)
            }
        )
        let deliveryUserShardStorage = try StaticUserShardStorageRegistry(
            locations: configuration.fixedStorage.users.map {
                try .init(bucket: $0.bucket, database: userDB($0, localRoleDB: deliveryDatabase), schema: $0.schema)
            }
        )
        let maintenanceUserShardStorage = try StaticUserShardStorageRegistry(
            locations: configuration.fixedStorage.users.map {
                try .init(bucket: $0.bucket, database: userDB($0, localRoleDB: maintenanceDatabase), schema: $0.schema)
            }
        )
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
            projectionLocations: projectionLocations,
            maintenanceLocations: maintenanceLocations,
            syncUserShardStorage: syncUserShardStorage,
            deliveryUserShardStorage: deliveryUserShardStorage,
            maintenanceUserShardStorage: maintenanceUserShardStorage,
            externalForegroundByURL: externalForegroundByURL,
            externalMessageWriteByURL: externalMessageWriteByURL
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
            "/* im_plain_direct_append */",
            "/* im_plain_group_append */",
            "/* im_room_send_initialization */",
            "/* im_room_pull_snapshot */",
            "/* im_room_cdc_audiences */",
            "/* im_account_journal_append */",
            "/* im_user_projection_room_head_states */",
            "/* im_user_projection_close_room_heads */",
            "/* im_user_projection_insert_room_heads */",
            "/* im_gateway_authenticate_session */",
            "/* im_gateway_touch_activity */",
            "/* im_push_resolve */"
        ]
    }
    if prepareSyncQueries {
        configuration.coreConfiguration.options.preparedQuerySQLPrefixes += PostgresSyncStore.preparedSQLPrefixes
    }
    if prepareRoomQueries || prepareSyncQueries {
        configuration.coreConfiguration.options.preparedQueryCacheCapacity = 48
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
