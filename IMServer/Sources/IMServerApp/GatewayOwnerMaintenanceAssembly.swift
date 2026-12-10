import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorApplication
import IMServer
import IMServerInfrastructure

/// 按工作负载的连接池构造维护任务和指标来源。
struct GatewayOwnerMaintenanceAssembly {
    let personalEventGCWorker: PostgresUserStateEventGCWorker
    let messageProjectionStateBodyCompactionWorker: PostgresMessageProjectionStateBodyCompactionWorker
    let messageProjectionStateGCWorker: PostgresMessageProjectionStateGCWorker
    let durableWorkMetrics: AggregateDurableWorkMetricsSource
    let userShardWorks: [GatewayUserShardWork]
    let userStateWorker: UserStateEventWorker?
    let roomCDCWorkers: [PostgresRoomCDCWorker]

    /// 将无归属的全局/物理用户库后台任务确定性地均摊到单个 Room Core 节点，
    /// 避免多个 Core 节点对同一物理用户库并发跑投影 Worker 引发死锁与行锁争抢。
    package static func ownsWorkItem(index: Int, localServiceID: String, hostServiceIDs: [String]) -> Bool {
        let ordered = Array(Set(hostServiceIDs)).sorted()
        guard !ordered.isEmpty else { return true }
        return ordered[index % ordered.count] == localServiceID
    }

    /// 汇总控制库、用户分片和房间归属库的指标，并准备持久投递 Worker。
    /// 此阶段只创建 Worker 和指标源，轮询由 `GatewayBackgroundWorkers.start` 启动。
    static func build(
        configuration: GatewayRuntimeConfiguration,
        actorConfiguration: RoomActorApplicationConfiguration,
        topology: GatewayDatabaseTopology
    ) throws -> Self {
        let hostServiceIDs = actorConfiguration.discovery.peers.map(\.serviceID.rawValue)
        let localServiceID = actorConfiguration.signer.serviceID.rawValue
        let userShardWorks = zip(topology.projectionLocations, topology.maintenanceLocations)
            .enumerated()
            .compactMap { index, pair -> GatewayUserShardWork? in
                guard ownsWorkItem(index: index, localServiceID: localServiceID, hostServiceIDs: hostServiceIDs) else {
                    return nil
                }
                return GatewayUserShardWork.build(
                    configuration: configuration,
                    projectionLocation: pair.0,
                    maintenanceLocation: pair.1
                )
            }

        let maintenanceDatabase = topology.maintenanceDatabase
        let personalEventGCWorker = PostgresUserStateEventGCWorker(database: maintenanceDatabase)
        let messageProjectionStateBodyCompactionWorker = PostgresMessageProjectionStateBodyCompactionWorker(database: maintenanceDatabase)
        let messageProjectionStateGCWorker = PostgresMessageProjectionStateGCWorker(database: maintenanceDatabase,
            retention: TimeInterval(configuration.messageProjectionStateRetentionSeconds))
        var metricSources: [any DurableWorkMetricsSource] = [
            PostgresDurableWorkMetricsSource(database: maintenanceDatabase,
                gatewayNodeID: configuration.gatewayNodeID, includesUserShardMetrics: false),
            PostgresUserStateEventMetricsSource(database: maintenanceDatabase),
            PostgresRoomMessageStateMetricsSource(database: maintenanceDatabase),
            PostgresSendCompletionMetricsSource(database: maintenanceDatabase)
        ]
        metricSources.append(contentsOf: userShardWorks.map(\.userShardMetricsSource))
        let durableWorkMetrics = AggregateDurableWorkMetricsSource(sources: metricSources)
        let userStateWorker: UserStateEventWorker?
        if ownsWorkItem(index: 0, localServiceID: localServiceID, hostServiceIDs: hostServiceIDs) {
            let userStateProjector = try RoutedUserStateEventProjector(
                routeFence: topology.userStateRouter,
                registry: topology.deliveryUserShardStorage
            )
            userStateWorker = UserStateEventWorker(
                outbox: try PostgresUserStateEventOutbox(database: topology.deliveryDatabase), projector: userStateProjector)
        } else {
            userStateWorker = nil
        }

        let concurrentWriters = min(ProcessInfo.processInfo.activeProcessorCount,
            max(1, configuration.databaseWorkloadPoolBudget.connectionsPerEventLoop(for: .delivery)
                * configuration.databasePoolEventLoopCount(for: .delivery) - 1))
        let hostedShardIDs = actorConfiguration.allowedShards.isEmpty
            ? Set([configuration.fixedStorage.room.shardID])
            : actorConfiguration.allowedShards
        let hostedRoomShards = configuration.fixedStorage.rooms.filter { hostedShardIDs.contains($0.shardID) }
        var seenRoomDBURLs: Set<String> = []
        var roomCDCWorkers: [PostgresRoomCDCWorker] = []
        let orderedBuckets = configuration.userShardRoutes.map(\.bucket)
        for roomShard in hostedRoomShards {
            let roomDBURL = roomShard.databaseURL
            guard seenRoomDBURLs.insert(roomDBURL).inserted else { continue }
            // Only the Core hosting the lexicographically first shard on a physical DB runs CDC for that DB,
            // preventing replication slot contention when multiple Cores share one physical PostgreSQL database.
            let canonicalShardForURL = configuration.fixedStorage.rooms
                .filter { $0.databaseURL == roomDBURL }
                .map(\.shardID)
                .min()
            guard let canonicalShardForURL, hostedShardIDs.contains(canonicalShardForURL) else { continue }
            let cdcURL = roomDBURL == configuration.databaseURL ? configuration.roomCDCDatabaseURL : roomDBURL
            let roomMaintenanceDB = topology.database(forURL: roomDBURL, preferredRole: .maintenance)
            let roomDeliveryDB = topology.database(forURL: roomDBURL, preferredRole: .delivery)
            let allUsersCoLocated = configuration.fixedStorage.users.allSatisfy {
                $0.databaseURL == roomDBURL && $0.schema == "im"
            }
            let routedProjector: (@Sendable ([RoomDispatchFactTarget]) async throws -> [UserSyncWake])?
            if allUsersCoLocated {
                routedProjector = nil
            } else {
                var projectorsByBucket: [String: PostgresUserStateEventProjector] = [:]
                for userShard in configuration.fixedStorage.users {
                    let location = try topology.deliveryUserShardStorage.location(for: userShard.bucket)
                    projectorsByBucket[userShard.bucket] = try PostgresUserStateEventProjector(
                        database: location.database,
                        schema: location.schema,
                        wakePublisher: UserSyncWakeBroadcaster.shared
                    )
                }
                let capturedProjectors = projectorsByBucket
                routedProjector = { targets in
                    var grouped: [String: [RoomDispatchFactTarget]] = [:]
                    for target in targets {
                        let bucket = try PostgresUserShardRouter.deterministicBucket(for: target.userID, buckets: orderedBuckets)
                        grouped[bucket, default: []].append(target)
                    }
                    var wakes: [UserSyncWake] = []
                    for (bucket, bucketTargets) in grouped {
                        guard let projector = capturedProjectors[bucket] else {
                            throw UserShardStorageRegistryError.unknownBucket
                        }
                        wakes.append(contentsOf: try await projector.appendRoomFactsReturningWakes(bucketTargets))
                    }
                    return wakes
                }
            }
            roomCDCWorkers.append(try PostgresRoomCDCWorker(
                databaseURL: cdcURL,
                maintenanceDatabase: roomMaintenanceDB,
                deliveryDatabase: roomDeliveryDB,
                concurrentWriters: concurrentWriters,
                routedProjector: routedProjector
            ))
        }
        return .init(
            personalEventGCWorker: personalEventGCWorker,
            messageProjectionStateBodyCompactionWorker: messageProjectionStateBodyCompactionWorker,
            messageProjectionStateGCWorker: messageProjectionStateGCWorker,
            durableWorkMetrics: durableWorkMetrics,
            userShardWorks: userShardWorks,
            userStateWorker: userStateWorker,
            roomCDCWorkers: roomCDCWorkers
        )
    }
}
