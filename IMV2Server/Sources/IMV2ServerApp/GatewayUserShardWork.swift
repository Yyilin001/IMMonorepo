import IMV2ServerApplication
import IMV2ServerContracts
import Foundation
import IMV2Server
import IMV2ServerInfrastructure

/// 同一物理用户分片上的投影、维护与指标来源只组装一次。
struct GatewayUserShardWork {
    let snapshotArtifactBuilder: PostgresV2SnapshotArtifactBuilder
    let userProjectionWorker: PostgresV2UserProjectionWorker
    let projectionVersionGCWorker: PostgresV2ProjectionVersionGCWorker
    let syncLogCompactionWorker: PostgresV2UserSyncLogCompactionWorker
    let userShardMetricsSource: any V2DurableWorkMetricsSource
    let syncHousekeepingWorker: V2SyncHousekeepingWorker

    static func build(
        configuration: V2GatewayRuntimeConfiguration,
        projectionLocation: V2UserShardStorageLocation,
        maintenanceLocation: V2UserShardStorageLocation
    ) -> Self {
        let maintenance = maintenanceLocation.database
        let schema = maintenanceLocation.schema
        return .init(snapshotArtifactBuilder: .init(database: projectionLocation.database, schema: projectionLocation.schema),
            userProjectionWorker: .init(database: projectionLocation.database, schema: projectionLocation.schema,
                batchSize: configuration.workerBatchSize, retryPolicy: configuration.durableRetryPolicy),
            projectionVersionGCWorker: .init(database: maintenance, schema: schema),
            syncLogCompactionWorker: .init(database: maintenance, schema: schema),
            userShardMetricsSource: PostgresV2UserShardDurableWorkMetricsSource(database: maintenance, schema: schema),
            syncHousekeepingWorker: .init(store: PostgresV2SyncHousekeepingStore(database: maintenance, schema: schema),
                projectionEffectRetention: TimeInterval(configuration.idempotencyRetentionSeconds)))
    }
}
