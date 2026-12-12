import FluentKit
import Foundation
import IMCore
import IMServerApplication
import IMServerContracts

/// Each queue belongs to the physical store that committed the resource. A
/// logical room shard may share that store with other shards or with control.
package struct ResourceMaintenanceStore: Sendable {
    /// Used only for provider and import lookups. Never log the connection URL.
    package let id: String
    package let database: any Database
    package let label: String

    package static func resolve(storage: FixedShardSources, controlURL: String,
                                database: (String) -> (any Database)?) throws -> [Self] {
        var seen = Set<String>()
        var stores: [Self] = []
        for url in [controlURL] + storage.rooms.map(\.databaseURL) where seen.insert(url).inserted {
            guard let connection = database(url) else { throw ResourceProviderError.configurationInvalid }
            stores.append(.init(id: url, database: connection, label: stores.isEmpty ? "control" : "room_\(stores.count)"))
        }
        return stores
    }

    package func scanWorker(registry: ResourceStorageRegistry, scanner: any ResourceScanner,
                            transformer: (any ResourceTransformer)?, mediaProbe: (any ResourceMediaProbing)?,
                            allocate: @escaping @Sendable (StorageBinding) throws -> StoredObjectReference) throws -> MediaScanWorker {
        let variants = ResourceVariantProcessor(database: database, registry: registry, transformer: transformer,
            allocate: allocate)
        let provider = PlacementMediaScanner(database: database, registry: registry, scanner: scanner,
            variants: variants, mediaProbe: mediaProbe)
        return try MediaScanWorker(store: PostgresMediaScanStore(database: database), provider: provider,
            leaseDuration: 300)
    }

    package func purgeWorker(registry: ResourceStorageRegistry, uploads: any MediaPurgeProvider) throws -> MediaPurgeWorker {
        try MediaPurgeWorker(store: PostgresMediaPurgeStore(database: database),
            provider: PlacementMediaPurger(database: database, registry: registry, uploads: uploads))
    }
}
