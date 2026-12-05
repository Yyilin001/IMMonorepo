import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMServer
import IMServerInfrastructure
import Logging

/// 为固定房间库组装转发导入端点和重试工作器。
enum GatewayForwardDeliveryAssembly {
    static func build(
        configuration: GatewayRuntimeConfiguration,
        resourceConfiguration: ResourceRuntimeConfiguration?,
        storageAssembly: ResourceStorageAssembly?,
        prepared: GatewayPreparedAssembly,
        roomServices: GatewayRoomServicesAssembly,
        logger: Logger
    ) async throws -> ForwardDeliveryRuntime {
        let topology = prepared.topology
        let forwardPort = roomServices.forwardPort
        let callTimeout = roomServices.callTimeout
        let registry = storageAssembly?.registry
        let transformer: LocalResourceTransformer?
        let mediaProbe: LocalResourceMediaProbe?
        let resourceScanner: (any ResourceScanner)?
        if let resourceConfiguration {
            resourceScanner = try await ResourceScannerAssembly.build(configuration: resourceConfiguration)
            mediaProbe = try .init(
                executable: ProcessInfo.processInfo.environment["IM_RESOURCE_FFPROBE"].map { URL(fileURLWithPath: $0) } ?? LocalResourceMediaProbe.defaultExecutable,
                temporaryDirectory: resourceConfiguration.rootDirectory.appendingPathComponent("forward-media-processing"), maximumBytes: resourceConfiguration.maximumBytes)
            try await mediaProbe?.verifyReadiness()
            let path = ProcessInfo.processInfo.environment["IM_RESOURCE_IMAGE_WORKER"]
                ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                    .appendingPathComponent("IMResourceImageWorker").path
            if FileManager.default.isExecutableFile(atPath: path) {
                transformer = try .init(executable: URL(fileURLWithPath: path),
                    temporaryDirectory: resourceConfiguration.rootDirectory.appendingPathComponent("forward-processing"))
                try await transformer?.verifyReadiness()
            } else { transformer = nil }
        } else { transformer = nil; mediaProbe = nil; resourceScanner = nil }
        let shard = configuration.fixedStorage.room.shardID
        let ownerDatabase = topology.deliveryDatabase
        let mediaWorker: ForwardMediaImportWorker?
        if let resourceConfiguration, let registry, let storageAssembly, let resourceScanner {
            try await ResourceStorageReadiness.verify(database: ownerDatabase, registry: registry)
            let store = try PostgresForwardMediaImportStore(database: ownerDatabase)
            let allocate: @Sendable (StorageBinding) throws -> StoredObjectReference = { binding in
                try storageAssembly.allocate(binding: binding)
            }
            let variants = transformer.map {
                ResourceVariantProcessor(database: ownerDatabase, registry: registry, transformer: $0, allocate: allocate)
            }
            mediaWorker = try .init(store: store,
                copier: ResourceForwardMediaCopier(shardID: shard, database: ownerDatabase, target: store,
                    registry: registry, maximumBytes: resourceConfiguration.maximumBytes, allocate: allocate),
                scanner: PlacementMediaScanner(database: ownerDatabase, registry: registry,
                    scanner: resourceScanner,
                    variants: variants, mediaProbe: mediaProbe))
        } else { mediaWorker = nil }
        let endpoint = ActorForwardImportEndpoint(
            inbox: PostgresForwardInboxStore(database: ownerDatabase), media: mediaWorker,
            roomCommand: { try await forwardPort.execute($0, deadline: $1) },
            deadline: { .now + callTimeout.duration })
        let forwardTransport = try ConfiguredForwardExportDelivery(shardID: shard, target: endpoint)
        let worker = try ForwardDeliveryWorker(store: .init(database: ownerDatabase), receipts: .init(database: ownerDatabase), target: forwardTransport,
                sourceCommand: { try await forwardPort.execute($0, deadline: $1) },
                deadline: { .now + callTimeout.duration })
        return try ForwardDeliveryRuntime(worker: worker, shardID: shard,
            minimumPollMilliseconds: configuration.workerPollIntervalMilliseconds,
            onFailure: { logger.error("IM forward delivery worker failed; retrying") })
    }
}
