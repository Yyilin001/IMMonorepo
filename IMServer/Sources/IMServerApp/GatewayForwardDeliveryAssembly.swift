import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMServer
import IMServerInfrastructure
import Logging

/// 为本节点托管的每个房间分片组装转发导入端点和重试工作器。
enum GatewayForwardDeliveryAssembly {
    static func build(
        configuration: GatewayRuntimeConfiguration,
        resourceConfiguration: ResourceRuntimeConfiguration?,
        storageAssembly: ResourceStorageAssembly?,
        prepared: GatewayPreparedAssembly,
        roomServices: GatewayRoomServicesAssembly,
        logger: Logger
    ) async throws -> [ForwardDeliveryRuntime] {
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

        // Verify resource storage readiness once per distinct physical room database.
        if let registry, resourceConfiguration != nil, storageAssembly != nil, resourceScanner != nil {
            var verifiedURLs: Set<String> = []
            for roomShard in configuration.fixedStorage.rooms {
                guard verifiedURLs.insert(roomShard.databaseURL).inserted else { continue }
                let db = topology.roomDatabase(for: roomShard, preferredRole: .delivery)
                try await ResourceStorageReadiness.verify(database: db, registry: registry)
            }
        }

        // Build import endpoints for every configured room shard so cross-shard exports can deliver to any target shard.
        var endpointsByShard: [String: any ForwardExportDelivering] = [:]
        for roomShard in configuration.fixedStorage.rooms {
            let targetDatabase = topology.roomDatabase(for: roomShard, preferredRole: .delivery)
            let mediaWorker: ForwardMediaImportWorker?
            if let resourceConfiguration, let registry, let storageAssembly, let resourceScanner {
                let store = try PostgresForwardMediaImportStore(database: targetDatabase)
                let allocate: @Sendable (StorageBinding) throws -> StoredObjectReference = { binding in
                    try storageAssembly.allocate(binding: binding)
                }
                let variants = transformer.map {
                    ResourceVariantProcessor(database: targetDatabase, registry: registry, transformer: $0, allocate: allocate)
                }
                mediaWorker = try .init(store: store,
                    copier: ResourceForwardMediaCopier(shardID: roomShard.shardID, database: targetDatabase, target: store,
                        registry: registry, maximumBytes: resourceConfiguration.maximumBytes, allocate: allocate),
                    scanner: PlacementMediaScanner(database: targetDatabase, registry: registry,
                        scanner: resourceScanner,
                        variants: variants, mediaProbe: mediaProbe))
            } else { mediaWorker = nil }
            endpointsByShard[roomShard.shardID] = ActorForwardImportEndpoint(
                inbox: PostgresForwardInboxStore(database: targetDatabase), media: mediaWorker,
                roomCommand: { try await forwardPort.execute($0, deadline: $1) },
                deadline: { .now + callTimeout.duration })
        }
        let forwardTransport = try ConfiguredForwardExportDelivery(targets: endpointsByShard)

        let hostedShardIDs = prepared.roomOwners.actorConfiguration.allowedShards.isEmpty
            ? [configuration.fixedStorage.room.shardID]
            : prepared.roomOwners.actorConfiguration.allowedShards.sorted()
        var runtimes: [ForwardDeliveryRuntime] = []
        for shard in hostedShardIDs {
            let ownerDatabase = configuration.fixedStorage.roomsByID[shard].map {
                topology.roomDatabase(for: $0, preferredRole: .delivery)
            } ?? topology.deliveryDatabase
            let worker = try ForwardDeliveryWorker(
                store: .init(database: ownerDatabase),
                receipts: .init(database: ownerDatabase),
                target: forwardTransport,
                sourceCommand: { try await forwardPort.execute($0, deadline: $1) },
                deadline: { .now + callTimeout.duration })
            runtimes.append(try ForwardDeliveryRuntime(worker: worker, shardID: shard,
                minimumPollMilliseconds: configuration.workerPollIntervalMilliseconds,
                onFailure: { logger.error("IM forward delivery worker failed; retrying") }))
        }
        return runtimes
    }
}
