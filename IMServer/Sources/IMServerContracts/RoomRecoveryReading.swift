import Foundation
import IMCore

public enum RoomRecoveryReadError: Error, Equatable, Sendable {
    case invalidRequest
    case corruptPersistence
    case invalidCursor
    case topologyChanged
}

public enum RoomStateReadResult: Equatable, Sendable {
    case state(RoomSynchronizationState)
    case unavailable
    case retry
}

/// A viewer is part of the identity of an authorized state observation.
public struct RoomStateReadKey: Hashable, Codable, Sendable {
    public let roomID: RoomID
    public let viewerUserID: UserID
    public init(roomID: RoomID, viewerUserID: UserID) {
        self.roomID = roomID; self.viewerUserID = viewerUserID
    }
}

public protocol RoomStateReading: Sendable {
    /// 每个不同的请求房间都有明确结果；不可用结果不透露房间是否存在。
    func states(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomStateReadResult]
    /// At most 128 distinct viewer/room demands. Each physical host group
    /// settles independently; return waits for every actually submitted call.
    func states(keys: [RoomStateReadKey], deadline: ContinuousClock.Instant,
                onSettled: @escaping @Sendable ([RoomStateReadKey: Result<RoomStateReadResult, any Error>]) async -> Void)
        async throws -> [RoomStateReadKey: Result<RoomStateReadResult, any Error>]
}

public extension RoomStateReading {
    func states(keys: [RoomStateReadKey], deadline: ContinuousClock.Instant,
                onSettled: @escaping @Sendable ([RoomStateReadKey: Result<RoomStateReadResult, any Error>]) async -> Void)
        async throws -> [RoomStateReadKey: Result<RoomStateReadResult, any Error>] {
        throw RoomRecoveryReadError.invalidRequest
    }
}

public struct UserRoomDirectoryEntry: Equatable, Sendable {
    public let roomID: RoomID
    public let roomKind: RoomKind
    public let viewerMembershipRevision: UInt64
    public let ownerEpoch: UInt64

    public init(roomID: RoomID, roomKind: RoomKind, viewerMembershipRevision: UInt64, ownerEpoch: UInt64) throws {
        guard viewerMembershipRevision <= UInt64(Int64.max),
              ownerEpoch <= UInt64(Int64.max) else { throw RoomRecoveryReadError.corruptPersistence }
        self.roomID = roomID
        self.roomKind = roomKind
        self.viewerMembershipRevision = viewerMembershipRevision
        self.ownerEpoch = ownerEpoch
    }
}

/// 存储内部的扫描进度与可见条目分开。
public struct UserRoomDirectorySlice: Sendable {
    public let entries: [UserRoomDirectoryEntry]
    public let scannedThrough: RoomID?
    public let hasMore: Bool

    package init(entries: [UserRoomDirectoryEntry], scannedThrough: RoomID?, hasMore: Bool) {
        self.entries = entries
        self.scannedThrough = scannedThrough
        self.hasMore = hasMore
    }
}
