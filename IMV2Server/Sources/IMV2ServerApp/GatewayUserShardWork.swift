import IMV2ServerApplication
import IMV2ServerContracts
import Foundation
import IMV2Server
import IMV2ServerInfrastructure

/// 同一物理用户分片上的投影、维护与指标来源只组装一次。
struct GatewayUserShardWork {
    let snapshotArtifactBuilders: [PostgresV2SnapshotArtifactBuilder]
    let userProjectionWorkers: [PostgresV2UserProjectionWorker]
    let projectionVersionGCWorkers: [PostgresV2ProjectionVersionGCWorker]
    let syncLogCompactionWorkers: [PostgresV2UserSyncLogCompactionWorker]
    let userShardMetricsSources: [any V2DurableWorkMetricsSource]
    let syncHousekeepingWorkers: [V2SyncHousekeepingWorker]

    static func build(
        configuration: V2GatewayRuntimeConfiguration,
        projectionLocation: V2UserShardStorageLocation,
        maintenanceLocation: V2UserShardStorageLocation
    ) -> Self {
        let maintenance = maintenanceLocation.database
        let schema = maintenanceLocation.schema
        return .init(snapshotArtifactBuilders: [.init(database: projectionLocation.database, schema: projectionLocation.schema)],
            userProjectionWorkers: [.init(database: projectionLocation.database, schema: projectionLocation.schema,
                batchSize: configuration.workerBatchSize, retryPolicy: configuration.durableRetryPolicy)],
            projectionVersionGCWorkers: [.init(database: maintenance, schema: schema)],
            syncLogCompactionWorkers: [.init(database: maintenance, schema: schema)],
            userShardMetricsSources: [PostgresV2UserShardDurableWorkMetricsSource(database: maintenance, schema: schema)],
            syncHousekeepingWorkers: [.init(store: PostgresV2SyncHousekeepingStore(database: maintenance, schema: schema),
                projectionEffectRetention: TimeInterval(configuration.idempotencyRetentionSeconds))])
    }
}
