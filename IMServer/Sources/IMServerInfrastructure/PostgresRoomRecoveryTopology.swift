import IMServerContracts
import IMCore
import Crypto
import FluentKit
import Foundation

/// The configured store identities and PostgreSQL generations bind every page to the same directory across 1...N room shards.
public struct PostgresRoomRecoveryTopology: RoomRecoveryDirectoryReading {
    public struct PhysicalSource: Sendable {
        fileprivate let store: PostgresRoomRecoveryStore
        fileprivate let shardIDs: Set<String>
        fileprivate let storeIdentity: String

        package init(database: any Database, schema: String = "im", shardIDs: Set<String>, storeIdentity: String) throws {
            let normalized = Set(shardIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            guard !normalized.isEmpty, normalized.count == shardIDs.count,
                  normalized.allSatisfy({ !$0.isEmpty }), !storeIdentity.isEmpty else {
                throw RoomRecoveryReadError.invalidRequest
            }
            self.store = try .init(database: database, schema: schema)
            self.shardIDs = normalized
            self.storeIdentity = storeIdentity
        }
    }

    private let sources: [PhysicalSource]
    private let configurationDigest: String

    package init(database: any Database, schema: String = "im", shardID: String, storeIdentity: String) throws {
        try self.init(sources: [.init(database: database, schema: schema, shardIDs: [shardID], storeIdentity: storeIdentity)])
    }

    package init(sources: [PhysicalSource]) throws {
        guard !sources.isEmpty else { throw RoomRecoveryReadError.invalidRequest }
        var seenShards: Set<String> = []
        for source in sources {
            guard seenShards.isDisjoint(with: source.shardIDs) else {
                throw RoomRecoveryReadError.invalidRequest
            }
            seenShards.formUnion(source.shardIDs)
        }
        let ordered = sources.sorted { $0.storeIdentity < $1.storeIdentity }
        self.sources = ordered
        let encoded = try ServerJSON.encode(ordered.map(\.storeIdentity))
        self.configurationDigest = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }

    public func snapshot(actorUserID: UserID, after: RoomID?, limit: Int) async throws -> RoomRecoveryDirectorySnapshot {
        try Task.checkCancellation()
        if sources.count == 1 {
            let source = sources[0]
            let page = try await source.store.roomsWithTopology(
                actorUserID: actorUserID, after: after, limit: limit, shardIDs: source.shardIDs)
            return try .init(generation: configurationDigest + ":" + page.generation.uuidString.lowercased(), slice: page.slice)
        }
        let pages = try await withThrowingTaskGroup(
            of: (index: Int, slice: UserRoomDirectorySlice, generation: UUID).self,
            returning: [(index: Int, slice: UserRoomDirectorySlice, generation: UUID)].self
        ) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    let page = try await source.store.roomsWithTopology(
                        actorUserID: actorUserID, after: after, limit: limit, shardIDs: source.shardIDs)
                    return (index, page.slice, page.generation)
                }
            }
            var collected: [(index: Int, slice: UserRoomDirectorySlice, generation: UUID)] = []
            collected.reserveCapacity(sources.count)
            for try await item in group { collected.append(item) }
            return collected.sorted { $0.index < $1.index }
        }

        let generationPayload = try ServerJSON.encode(pages.map { $0.generation.uuidString.lowercased() })
        let generationDigest = SHA256.hash(data: generationPayload).map { String(format: "%02x", $0) }.joined()
        let merged = Self.mergeSlices(pages.map(\.slice), limit: limit)
        return try .init(
            generation: configurationDigest + ":" + generationDigest,
            slice: merged
        )
    }

    package static func mergeSlices(_ slices: [UserRoomDirectorySlice], limit: Int) -> UserRoomDirectorySlice {
        let anySliceHasMore = slices.contains { $0.hasMore }
        let minHasMoreWatermark = slices
            .filter(\.hasMore)
            .compactMap(\.scannedThrough)
            .min { $0.rawValue.lowercased() < $1.rawValue.lowercased() }
        let cutoffKey = minHasMoreWatermark?.rawValue.lowercased()

        var entriesByRoom: [String: UserRoomDirectoryEntry] = [:]
        var deferredEntryExists = false
        for slice in slices {
            for entry in slice.entries {
                let key = entry.roomID.rawValue.lowercased()
                if let cutoffKey, key > cutoffKey {
                    deferredEntryExists = true
                    continue
                }
                entriesByRoom[key] = entry
            }
        }

        let sortedEntries = entriesByRoom
            .sorted { $0.key < $1.key }
            .map(\.value)

        if sortedEntries.count > limit {
            let selected = Array(sortedEntries.prefix(limit))
            return .init(
                entries: selected,
                scannedThrough: selected.last?.roomID,
                hasMore: true
            )
        }

        if let minHasMoreWatermark {
            return .init(
                entries: sortedEntries,
                scannedThrough: minHasMoreWatermark,
                hasMore: true
            )
        }

        let maxScannedThrough = slices
            .compactMap(\.scannedThrough)
            .max { $0.rawValue.lowercased() < $1.rawValue.lowercased() }
        let maxEntryRoomID = sortedEntries.last?.roomID
        let scannedThrough: RoomID? = switch (maxScannedThrough, maxEntryRoomID) {
        case let (.some(a), .some(b)):
            a.rawValue.lowercased() >= b.rawValue.lowercased() ? a : b
        case let (.some(a), nil):
            a
        case let (nil, .some(b)):
            b
        case (nil, nil):
            nil
        }
        return .init(
            entries: sortedEntries,
            scannedThrough: scannedThrough,
            hasMore: anySliceHasMore || deferredEntryExists
        )
    }
}
