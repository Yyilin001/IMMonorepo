import Foundation
import IMActorContracts

public struct RealtimeJournalEntry: Codable, Equatable, Sendable {
    public let partitionID: Int
    public let sequence: Int64
    public let sourceEventID: UUID
    public let topicKind: String
    public let topicID: String
    public let changeKind: String
    public let ownerEpoch: Int64?
    public let roomSequence: Int64?
    public let roomControlVersion: Int64?
    public let userControlVersion: Int64?
    public let deviceID: UUID?
    /// Target of a user membership invalidation; never itself an authorization grant.
    public let membershipRoomID: UUID?
    public init(partitionID: Int, sequence: Int64, sourceEventID: UUID, topicKind: String,
                topicID: String, changeKind: String, roomSequence: Int64? = nil, ownerEpoch: Int64? = nil,
                roomControlVersion: Int64? = nil, userControlVersion: Int64? = nil, deviceID: UUID? = nil, membershipRoomID: UUID? = nil) {
        self.partitionID = partitionID; self.sequence = sequence; self.sourceEventID = sourceEventID
        self.topicKind = topicKind; self.topicID = topicID; self.changeKind = changeKind
        self.ownerEpoch = ownerEpoch; self.roomSequence = roomSequence; self.roomControlVersion = roomControlVersion
        self.userControlVersion = userControlVersion; self.deviceID = deviceID
        self.membershipRoomID = membershipRoomID
    }
}

/// A snapshot and its entries are read in one database statement. A trimmed
/// checkpoint requires an authorization snapshot before installing new coverage.
public struct RealtimeJournalBatch: Codable, Equatable, Sendable {
    public let partitionID: Int
    public let publishedThrough: Int64
    public let trimmedThrough: Int64
    public let requiresSnapshot: Bool
    public let entries: [RealtimeJournalEntry]
    public init(partitionID: Int, publishedThrough: Int64, trimmedThrough: Int64,
                requiresSnapshot: Bool, entries: [RealtimeJournalEntry]) {
        self.partitionID = partitionID; self.publishedThrough = publishedThrough
        self.trimmedThrough = trimmedThrough; self.requiresSnapshot = requiresSnapshot; self.entries = entries
    }
}

public enum RealtimeJournalError: Error, Equatable, Sendable {
    case invalidInput, authorityLost, corruptPersistenceState
}

public protocol RealtimeChangeJournalStore: RealtimePartitionLeaseStore {
    func pendingPartitions(partitionIDs: [Int], limit: Int) async throws -> [Int]
    func publishPending(lease: RealtimePartitionLease, limit: Int) async throws -> RealtimeJournalBatch
    func replay(partitionID: Int, after: Int64, limit: Int) async throws -> RealtimeJournalBatch
    func trim(lease: RealtimePartitionLease, through: Int64) async throws
}

/// Returned only after the local shared projection or authorization snapshot has
/// actually been installed. RPC acceptance and queue admission cannot produce it.
public struct RealtimeJournalApplyResult: Equatable, Sendable {
    public let sourceID: String
    public let partitionID: Int
    public let appliedThrough: Int64
    public let snapshotInstalled: Bool
    public init(sourceID: String, partitionID: Int, appliedThrough: Int64, snapshotInstalled: Bool = false) {
        self.sourceID = sourceID; self.partitionID = partitionID
        self.appliedThrough = appliedThrough; self.snapshotInstalled = snapshotInstalled
    }
}

public struct RealtimeJournalSourceIdentity: Codable, Equatable, Sendable {
    public let sourceID: UUID
    public let databaseIncarnation: UUID
    public init(sourceID: UUID, databaseIncarnation: UUID) {
        self.sourceID = sourceID; self.databaseIncarnation = databaseIncarnation
    }
}
public struct RealtimeJournalViewerKey: Codable, Hashable, Sendable {
    public let roomID: UUID
    public let userID: UUID
    public init(roomID: UUID, userID: UUID) { self.roomID = roomID; self.userID = userID }
}
public struct RealtimeJournalRoomProjection: Codable, Equatable, Sendable {
    public let roomID: UUID
    public let roomSequence: Int64
    public let ownerEpoch: Int64
    public let roomControlVersion: Int64
    public let frozen: Bool
    public let exists: Bool
    public init(roomID: UUID, roomSequence: Int64, ownerEpoch: Int64, roomControlVersion: Int64, frozen: Bool, exists: Bool = true) {
        self.roomID = roomID; self.roomSequence = roomSequence; self.ownerEpoch = ownerEpoch
        self.roomControlVersion = roomControlVersion; self.frozen = frozen; self.exists = exists
    }
}
public struct RealtimeJournalViewerProjection: Codable, Equatable, Sendable {
    public let roomID: UUID
    public let userID: UUID
    public let active: Bool
    public let joinedRevision: Int64?
    public let role: String?
    public let roomControlVersion: Int64
    public init(roomID: UUID, userID: UUID, active: Bool, joinedRevision: Int64?, role: String?, roomControlVersion: Int64) {
        self.roomID = roomID; self.userID = userID; self.active = active
        self.joinedRevision = joinedRevision; self.role = role; self.roomControlVersion = roomControlVersion
    }
}
public struct RealtimeJournalPartitionCut: Codable, Equatable, Sendable {
    public let partitionID: Int
    public let publishedThrough: Int64
    public let trimmedThrough: Int64
    public init(partitionID: Int, publishedThrough: Int64, trimmedThrough: Int64) {
        self.partitionID = partitionID; self.publishedThrough = publishedThrough; self.trimmedThrough = trimmedThrough
    }
}
/// Current authoritative state and journal cuts share one REPEATABLE READ MVCC
/// snapshot. Committed control outbox rows can be ahead of the published cut.
/// Install each room's control-version floor atomically with its grants/head;
/// subsequent controls <= that floor cannot replace grants. Newer controls must
/// refresh authoritative state before grants become Ready. This is a proved
/// current-state snapshot, never a claimed historical snapshot at an old cut.
public struct RealtimeJournalProjectionSnapshot: Codable, Equatable, Sendable {
    public let identity: RealtimeJournalSourceIdentity
    public let cuts: [RealtimeJournalPartitionCut]
    public let rooms: [RealtimeJournalRoomProjection]
    public let viewers: [RealtimeJournalViewerProjection]
    public init(identity: RealtimeJournalSourceIdentity, cuts: [RealtimeJournalPartitionCut],
                rooms: [RealtimeJournalRoomProjection], viewers: [RealtimeJournalViewerProjection]) {
        self.identity = identity; self.cuts = cuts; self.rooms = rooms; self.viewers = viewers
    }
}
public protocol RealtimeJournalProjectionStore: RealtimeChangeJournalStore {
    func sourceIdentity() async throws -> RealtimeJournalSourceIdentity
    func projectionSnapshot(roomIDs: [UUID], viewerKeys: [RealtimeJournalViewerKey], partitionIDs: [Int],
                            minimumPublishedThrough: [Int: Int64]) async throws -> RealtimeJournalProjectionSnapshot
}

/// A reliable, coalescible room head hint. This is not a client/user ACK and
/// contains no message body. Revision protects ACK from a concurrently dirtied H.
public struct RealtimeRoomHeadChange: Codable, Equatable, Sendable {
    public let partitionID: Int
    public let roomID: UUID
    public let roomSequence: Int64
    public let ownerEpoch: Int64
    public let roomControlVersion: Int64
    public let revision: Int64
    public var topic: RealtimeTopicKey { .init(kind: .roomEvents, id: roomID.uuidString.lowercased()) }
    public init(partitionID: Int, roomID: UUID, roomSequence: Int64, ownerEpoch: Int64,
                roomControlVersion: Int64, revision: Int64) {
        self.partitionID = partitionID; self.roomID = roomID; self.roomSequence = roomSequence
        self.ownerEpoch = ownerEpoch; self.roomControlVersion = roomControlVersion; self.revision = revision
    }
}
/// Shared source-partition reconciliation. No viewer grants or recipient queue
/// are implied. Callers page actual room interests in batches of at most 256.
public struct RealtimeRoomHeadSnapshot: Codable, Equatable, Sendable {
    public let identity: RealtimeJournalSourceIdentity
    public let partitionID: Int
    public let cut: RealtimeJournalPartitionCut
    public let rooms: [RealtimeJournalRoomProjection]
    public init(identity: RealtimeJournalSourceIdentity, partitionID: Int,
                cut: RealtimeJournalPartitionCut, rooms: [RealtimeJournalRoomProjection]) {
        self.identity = identity; self.partitionID = partitionID; self.cut = cut; self.rooms = rooms
    }
}
public protocol RealtimeRoomHeadAntiEntropyStore: Sendable {
    func roomHeadSnapshot(roomIDs: [UUID], partitionID: Int) async throws -> RealtimeRoomHeadSnapshot
}
