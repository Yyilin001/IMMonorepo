import IMServerApplication
import IMServerContracts
import IMActorContracts
import FluentKit
import Foundation
import IMActorApplication
import IMServer
import IMServerInfrastructure

/// 按工作负载的连接池构造维护任务和指标来源。
struct GatewayOwnerMaintenanceAssembly {
    static let userStateWorkKey = "user-state-outbox"
    static func userShardWorkKey(index: Int) -> String { "user-shard:\(index)" }
    static func roomCDCWorkKey(databaseURL: String) -> String { "room-cdc:\(databaseURL)" }

    let personalEventGCWorker: PostgresUserStateEventGCWorker
    let messageProjectionStateBodyCompactionWorker: PostgresMessageProjectionStateBodyCompactionWorker
    let messageProjectionStateGCWorker: PostgresMessageProjectionStateGCWorker
    let durableWorkMetrics: AggregateDurableWorkMetricsSource
    let resourceStores: [ResourceMaintenanceStore]
    let userShardWorks: [GatewayUserShardWork]
    let userShardWorkKeys: [String]
    let userStateWorker: UserStateEventWorker?
    let roomCDCWorkers: [PostgresRoomCDCWorker]
    let roomCDCWorkKeys: [String]
    let workerLeaderGate: PostgresWorkerLeaderGate

    /// 将无归属的全局/物理用户库后台任务确定性地均摊到单个 Room Core 节点作为首选主节点，
    /// 避免多个 Core 节点在稳态下对同一物理用户库并发跑投影 Worker 引发死锁与行锁争抢。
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
        let uniqueHostCount = Set(hostServiceIDs).count
        let isMultiCore = uniqueHostCount > 1
        let localServiceID = actorConfiguration.signer.serviceID.rawValue

        var leaderWorkItems: [PostgresWorkerLeaderGate.WorkItem] = []
        var userShardWorks: [GatewayUserShardWork] = []
        var userShardWorkKeys: [String] = []
        for (index, pair) in zip(topology.projectionLocations, topology.maintenanceLocations).enumerated() {
            let workKey = Self.userShardWorkKey(index: index)
            let preferred = ownsWorkItem(index: index, localServiceID: localServiceID, hostServiceIDs: hostServiceIDs)
            userShardWorks.append(GatewayUserShardWork.build(
                configuration: configuration,
                projectionLocation: pair.0,
                maintenanceLocation: pair.1
            ))
            userShardWorkKeys.append(workKey)
            if isMultiCore {
                leaderWorkItems.append(.init(key: workKey, preferred: preferred))
            }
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
        let resourceStores = try ResourceMaintenanceStore.resolve(storage: configuration.fixedStorage,
            controlURL: configuration.databaseURL) { topology.database(forURL: $0, preferredRole: .maintenance) }
        // The control database already contributes its queues to the full snapshot.
        for store in resourceStores where store.id != configuration.databaseURL {
            metricSources.append(PostgresResourceQueueMetricsSource(database: store.database))
        }
        metricSources.append(contentsOf: userShardWorks.map(\.userShardMetricsSource))
        let durableWorkMetrics = AggregateDurableWorkMetricsSource(sources: metricSources)

        let userStateProjector = try RoutedUserStateEventProjector(
            routeFence: topology.userStateRouter,
            registry: topology.deliveryUserShardStorage
        )
        let userStateWorker: UserStateEventWorker? = UserStateEventWorker(
            outbox: try PostgresUserStateEventOutbox(database: topology.deliveryDatabase),
            projector: userStateProjector
        )
        if isMultiCore {
            leaderWorkItems.append(.init(
                key: Self.userStateWorkKey,
                preferred: ownsWorkItem(index: 0, localServiceID: localServiceID, hostServiceIDs: hostServiceIDs)
            ))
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
        var roomCDCWorkKeys: [String] = []
        let orderedBuckets = configuration.userShardRoutes.map(\.bucket)
        for roomShard in hostedRoomShards {
            let roomDBURL = roomShard.databaseURL
            guard seenRoomDBURLs.insert(roomDBURL).inserted else { continue }
            // In multi-Core deployments sharing a physical room DB, every Core instantiates
            // the CDC worker and coordinates exclusivity via PostgresWorkerLeaderGate so a
            // standby Core seamlessly takes over if the preferred Core crashes.
            let canonicalShardForURL = configuration.fixedStorage.rooms
                .filter { $0.databaseURL == roomDBURL }
                .map(\.shardID)
                .min()
            let isPreferredCDC = canonicalShardForURL.map { hostedShardIDs.contains($0) } ?? true
            let cdcWorkKey = Self.roomCDCWorkKey(databaseURL: roomDBURL)
            if isMultiCore {
                leaderWorkItems.append(.init(key: cdcWorkKey, preferred: isPreferredCDC))
            }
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
            roomCDCWorkKeys.append(cdcWorkKey)
        }

        let workerLeaderGate: PostgresWorkerLeaderGate
        if isMultiCore {
            workerLeaderGate = try PostgresWorkerLeaderGate.postgres(
                url: configuration.databaseURL,
                eventLoop: maintenanceDatabase.eventLoop,
                policy: configuration.databasePolicy,
                unixSocketPath: configuration.databasePoolUnixSocket,
                applicationName: actorConfiguration.hostIdentity.map(ActorPostgresSessionIdentity.applicationName),
                workItems: leaderWorkItems,
                logger: maintenanceDatabase.logger
            )
        } else {
            workerLeaderGate = .alwaysLeader()
        }

        return .init(
            personalEventGCWorker: personalEventGCWorker,
            messageProjectionStateBodyCompactionWorker: messageProjectionStateBodyCompactionWorker,
            messageProjectionStateGCWorker: messageProjectionStateGCWorker,
            durableWorkMetrics: durableWorkMetrics,
            resourceStores: resourceStores,
            userShardWorks: userShardWorks,
            userShardWorkKeys: userShardWorkKeys,
            userStateWorker: userStateWorker,
            roomCDCWorkers: roomCDCWorkers,
            roomCDCWorkKeys: roomCDCWorkKeys,
            workerLeaderGate: workerLeaderGate
        )
    }
}
