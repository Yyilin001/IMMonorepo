import IMServerApplication
import IMServerContracts
import Foundation
import IMServer
import IMServerInfrastructure

/// 同一物理用户分片上的投影、维护与指标来源只组装一次。
struct GatewayUserShardWork {
    let snapshotArtifactBuilder: PostgresSnapshotArtifactBuilder
    let userProjectionWorker: PostgresUserProjectionWorker
    let projectionVersionGCWorker: PostgresProjectionVersionGCWorker
    let syncLogCompactionWorker: PostgresUserSyncLogCompactionWorker
    let userShardMetricsSource: any DurableWorkMetricsSource
    let syncHousekeepingWorker: SyncHousekeepingWorker

    static func build(
        configuration: GatewayRuntimeConfiguration,
        projectionLocation: UserShardStorageLocation,
        maintenanceLocation: UserShardStorageLocation
    ) -> Self {
        let maintenance = maintenanceLocation.database
        let schema = maintenanceLocation.schema
        return .init(snapshotArtifactBuilder: .init(database: projectionLocation.database, schema: projectionLocation.schema),
            userProjectionWorker: .init(database: projectionLocation.database, schema: projectionLocation.schema,
                batchSize: configuration.workerBatchSize, retryPolicy: configuration.durableRetryPolicy),
            projectionVersionGCWorker: .init(database: maintenance, schema: schema),
            syncLogCompactionWorker: .init(database: maintenance, schema: schema),
            userShardMetricsSource: PostgresUserShardDurableWorkMetricsSource(database: maintenance, schema: schema),
            syncHousekeepingWorker: .init(store: PostgresSyncHousekeepingStore(database: maintenance, schema: schema),
                projectionEffectRetention: TimeInterval(configuration.idempotencyRetentionSeconds)))
    }
}
