import Foundation
import IMCore

public enum ActorRoomRecoveryWireError: Error, Equatable, Sendable {
    case invalidBatch
    case invalidResult
}

/// 一次有界集合读取，保持既有 SQL 批次边界。
public struct ActorRoomRecoveryBatchQueryWire: Codable, Equatable, Sendable {
    public static let maximumRoomCount = 100
    public let roomIDs: [RoomID]
    public let actorUserID: UserID

    public init(roomIDs: [RoomID], actorUserID: UserID) throws {
        guard (1...Self.maximumRoomCount).contains(roomIDs.count),
              Set(roomIDs).count == roomIDs.count else { throw ActorRoomRecoveryWireError.invalidBatch }
        self.roomIDs = roomIDs
        self.actorUserID = actorUserID
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(roomIDs: values.decode([RoomID].self, forKey: .roomIDs),
                      actorUserID: values.decode(UserID.self, forKey: .actorUserID))
    }

    private enum CodingKeys: String, CodingKey { case roomIDs, actorUserID }
}

/// 所有字段来自同一个已授权房间快照；所有者纪元为零仍是有效值。
public struct ActorRoomSynchronizationStateWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let ownerEpoch: UInt64
    public let viewerMembershipRevision: UInt64
    public let head: UInt64
    public let trimmedThrough: UInt64
    public let readThrough: UInt64
    public let latestOwnMessageSequence: UInt64
    public let unreadCount: UInt64

    public init(roomID: RoomID, ownerEpoch: UInt64, viewerMembershipRevision: UInt64,
                head: UInt64, trimmedThrough: UInt64, readThrough: UInt64,
                latestOwnMessageSequence: UInt64, unreadCount: UInt64) {
        self.roomID = roomID; self.ownerEpoch = ownerEpoch
        self.viewerMembershipRevision = viewerMembershipRevision
        self.head = head; self.trimmedThrough = trimmedThrough
        self.readThrough = readThrough; self.latestOwnMessageSequence = latestOwnMessageSequence
        self.unreadCount = unreadCount
    }
}

public enum ActorRoomStateReadWire: Codable, Equatable, Sendable {
    case state(ActorRoomSynchronizationStateWire)
    case unavailable
    case retry
}

public struct ActorRoomStateItemWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let result: ActorRoomStateReadWire
    public init(roomID: RoomID, result: ActorRoomStateReadWire) {
        self.roomID = roomID; self.result = result
    }
}

public struct ActorRoomStateBatchWire: Codable, Equatable, Sendable {
    public let items: [ActorRoomStateItemWire]
    public init(items: [ActorRoomStateItemWire]) { self.items = items }
}

public struct ActorRoomLatestMessageWire: Codable, Equatable, Sendable {
    public let id: MessageID
    public let senderID: UserID
    public let sequence: UInt64
    public let revision: UInt64
    public let preview: String
    public let mediaCount: Int
    public let createdAt: Date

    public init(id: MessageID, senderID: UserID, sequence: UInt64, revision: UInt64,
                preview: String, mediaCount: Int, createdAt: Date) {
        self.id = id; self.senderID = senderID; self.sequence = sequence
        self.revision = revision; self.preview = preview
        self.mediaCount = mediaCount; self.createdAt = createdAt
    }
}

public struct ActorRoomLatestVisibleWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let ownerEpoch: UInt64
    public let membershipRevision: UInt64
    public let head: UInt64
    public let latest: ActorRoomLatestMessageWire?

    public init(roomID: RoomID, ownerEpoch: UInt64, membershipRevision: UInt64,
                head: UInt64, latest: ActorRoomLatestMessageWire?) {
        self.roomID = roomID; self.ownerEpoch = ownerEpoch
        self.membershipRevision = membershipRevision; self.head = head; self.latest = latest
    }
}

public enum ActorRoomLatestVisibleReadWire: Codable, Equatable, Sendable {
    case snapshot(ActorRoomLatestVisibleWire)
    case unavailable
    case retry
}

public struct ActorRoomLatestVisibleItemWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let result: ActorRoomLatestVisibleReadWire
    public init(roomID: RoomID, result: ActorRoomLatestVisibleReadWire) {
        self.roomID = roomID; self.result = result
    }
}

public struct ActorRoomLatestVisibleBatchWire: Codable, Equatable, Sendable {
    public let items: [ActorRoomLatestVisibleItemWire]
    public init(items: [ActorRoomLatestVisibleItemWire]) { self.items = items }
}

public enum RoomRecoveryQuery: Codable, Equatable, Sendable {
    case states(ActorRoomRecoveryBatchQueryWire)
    case latestVisible(ActorRoomRecoveryBatchQueryWire)

    public var roomIDs: [RoomID] {
        switch self {
        case .states(let query), .latestVisible(let query): query.roomIDs
        }
    }
    public var actorUserID: UserID {
        switch self {
        case .states(let query), .latestVisible(let query): query.actorUserID
        }
    }
    public var replayPolicy: RoomReplayPolicy { .readOnly }
}

public enum ActorRoomRecoveryReadErrorWire: String, Codable, Equatable, Sendable {
    case invalidRequest, corruptPersistence, invalidCursor, topologyChanged
}

public enum RoomRecoveryResult: Codable, Equatable, Sendable {
    case failure(ActorRoomRecoveryReadErrorWire)
    case states(ActorRoomStateBatchWire)
    case latestVisible(ActorRoomLatestVisibleBatchWire)
}
