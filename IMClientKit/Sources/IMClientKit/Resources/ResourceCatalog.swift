import Foundation
import IMCore

public struct LocalResourceFileID: Hashable, Codable, Sendable {
    public let value: UUID
    public init(_ value: UUID = UUID()) { self.value = value }
}

/// Retention is not authorization. Even retained bytes require current access.
public enum ResourceFileRetention: String, Codable, CaseIterable, Sendable {
    case cache, retained, original
}

public enum ResourceFileStorage: String, Codable, CaseIterable, Sendable {
    case persistent, cache
}

struct ResourceFileRelocation: Equatable, Sendable {
    let fileID: LocalResourceFileID
    let source: ResourceFileStorage
    let target: ResourceFileStorage
}

public enum ResourceFileState: String, Codable, Sendable {
    case publishing, published, retiring, missing, invalid
}

public struct ResourceFileRecord: Equatable, Sendable {
    public let id: LocalResourceFileID
    public let checksum: ResourceChecksum
    public let byteCount: Int64
    public let allocatedBytes: Int64
    public let retention: ResourceFileRetention
    public let storage: ResourceFileStorage
    public let isPinned: Bool
    public let state: ResourceFileState
    public let lastAccessAt: Date
}

public enum ResourceStorageError: Error, Equatable, Sendable {
    case invalidRecord, unavailable, closed, capacityExceeded, fileInUse
    case integrityMismatch, unsafeFile, conflict, expiredCleanupPlan
}

public struct ResourceCleanupPlan: Equatable, Sendable {
    public let id: UUID
    public let fileIDs: [LocalResourceFileID]
    public let transferStagingIDs: [UUID]
    public let estimatedBytes: Int64
    public let skippedCount: Int
    public let expiresAt: Date
}

/// Selection is logical; the enclosed cleanup capability targets only its
/// published physical files, never the account-wide cache or staging area.
public struct ResourceSelectionCleanupPlan: Equatable, Sendable {
    public let plan: ResourceCleanupPlan
    public let resourceCount: Int
    public let unavailableResourceCount: Int
    public let absentResourceCount: Int
}

public struct ResourceCleanupResult: Equatable, Sendable {
    public let deletedCount: Int
    public let releasedBytes: Int64
    public let skippedCount: Int
    public let failedCount: Int
}

/// Paths are deliberately absent from directory snapshots.
public struct ResourceStorageSnapshot: Equatable, Sendable {
    public let files: [ResourceFileRecord]
    public let avatarOnlyCacheFileIDs: Set<LocalResourceFileID>
    /// Outstanding temporary capacity, including future publication credit;
    /// this is not the physical allocated-byte total below.
    public let transferReservedBytes: Int64
    public let transferAllocatedBytes: Int64
    public let backgroundReservedBytes: Int64
    public let backgroundAllocatedBytes: Int64
    public let quota: ResourceQuotaSnapshot
    /// SQLite pages used by the resource catalog, jobs and their indexes.
    /// File-only snapshots and SQLite builds without dbstat leave this unknown.
    public internal(set) var indexBytes: Int64?
    public init(files: [ResourceFileRecord], avatarOnlyCacheFileIDs: Set<LocalResourceFileID>, transferReservedBytes: Int64 = 0, transferAllocatedBytes: Int64 = 0,
                backgroundReservedBytes: Int64 = 0, backgroundAllocatedBytes: Int64 = 0, quota: ResourceQuotaSnapshot) {
        self.files = files; self.transferReservedBytes = transferReservedBytes; self.transferAllocatedBytes = transferAllocatedBytes
        self.avatarOnlyCacheFileIDs = avatarOnlyCacheFileIDs
        self.quota = quota
        self.backgroundReservedBytes = backgroundReservedBytes; self.backgroundAllocatedBytes = backgroundAllocatedBytes
    }
    /// File data and in-progress transfers, excluding all database pages.
    public var totalBytes: Int64 { files.reduce(transferAllocatedBytes + backgroundAllocatedBytes) { $0 + $1.allocatedBytes } }
    public var totalIncludingIndexBytes: Int64? { indexBytes.map { totalBytes + $0 } }
    public var avatarCacheBytes: Int64 {
        files.filter { $0.retention == .cache && avatarOnlyCacheFileIDs.contains($0.id) }.reduce(0) { $0 + $1.allocatedBytes }
    }
    public var otherCacheBytes: Int64 { bytes(for: .cache) - avatarCacheBytes }
    public func bytes(for retention: ResourceFileRetention) -> Int64 {
        files.filter { $0.retention == retention }.reduce(0) { $0 + $1.allocatedBytes }
    }
}
