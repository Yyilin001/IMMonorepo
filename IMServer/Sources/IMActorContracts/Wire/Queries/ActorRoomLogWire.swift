import Foundation
import IMCore

public enum ActorRoomLogWireError: Error, Equatable, Sendable {
    case invalidPageSize
    case invalidSequence
}

public struct ActorRoomLogPullWire: Equatable, Codable, Sendable {
    public static let maximumPageSize = 500
    public let roomID: RoomID
    public let actorUserID: UserID
    public let afterRoomSequence: UInt64
    public let pageSize: Int

    public init(roomID: RoomID, actorUserID: UserID, afterRoomSequence: UInt64, pageSize: Int) throws {
        guard (1...Self.maximumPageSize).contains(pageSize) else {
            throw ActorRoomLogWireError.invalidPageSize
        }
        _ = try RoomCursor(afterRoomSequence)
        self.roomID = roomID
        self.actorUserID = actorUserID
        self.afterRoomSequence = afterRoomSequence
        self.pageSize = pageSize
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            roomID: values.decode(RoomID.self, forKey: .roomID),
            actorUserID: values.decode(UserID.self, forKey: .actorUserID),
            afterRoomSequence: values.decode(UInt64.self, forKey: .afterRoomSequence),
            pageSize: values.decode(Int.self, forKey: .pageSize)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case roomID, actorUserID, afterRoomSequence, pageSize
    }
}

public struct ActorRoomLogSubscribeWire: Equatable, Codable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID

    public init(roomID: RoomID, actorUserID: UserID) {
        self.roomID = roomID
        self.actorUserID = actorUserID
    }
}

/// 载荷是现有的规范编码房间事件，不是任意 RPC 操作。
/// 事件身份、顺序和投影类型均保持显式。
public struct ActorRoomLogEntryWire: Equatable, Codable, Sendable {
    public let sourceEventID: EventID
    public let roomSequence: UInt64
    public let projectionKind: String
    public let payload: Data

    public init(sourceEventID: EventID, roomSequence: UInt64, projectionKind: String, payload: Data) throws {
        guard roomSequence > 0 else { throw ActorRoomLogWireError.invalidSequence }
        _ = try RoomCursor(roomSequence)
        self.sourceEventID = sourceEventID
        self.roomSequence = roomSequence
        self.projectionKind = projectionKind
        self.payload = payload
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            sourceEventID: values.decode(EventID.self, forKey: .sourceEventID),
            roomSequence: values.decode(UInt64.self, forKey: .roomSequence),
            projectionKind: values.decode(String.self, forKey: .projectionKind),
            payload: values.decode(Data.self, forKey: .payload)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case sourceEventID, roomSequence, projectionKind, payload
    }
}

public struct ActorRoomLogPageWire: Equatable, Codable, Sendable {
    public let roomID: RoomID
    public let events: [ActorRoomLogEntryWire]
    public let nextRoomSequence: UInt64
    public let hasMore: Bool
    public let logTrimmedThroughRoomSequence: UInt64

    public init(
        roomID: RoomID, events: [ActorRoomLogEntryWire], nextRoomSequence: UInt64,
        hasMore: Bool, logTrimmedThroughRoomSequence: UInt64
    ) throws {
        _ = try RoomCursor(nextRoomSequence)
        _ = try RoomCursor(logTrimmedThroughRoomSequence)
        guard events.count <= ActorRoomLogPullWire.maximumPageSize else {
            throw ActorRoomLogWireError.invalidPageSize
        }
        self.roomID = roomID
        self.events = events
        self.nextRoomSequence = nextRoomSequence
        self.hasMore = hasMore
        self.logTrimmedThroughRoomSequence = logTrimmedThroughRoomSequence
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            roomID: values.decode(RoomID.self, forKey: .roomID),
            events: values.decode([ActorRoomLogEntryWire].self, forKey: .events),
            nextRoomSequence: values.decode(UInt64.self, forKey: .nextRoomSequence),
            hasMore: values.decode(Bool.self, forKey: .hasMore),
            logTrimmedThroughRoomSequence: values.decode(UInt64.self, forKey: .logTrimmedThroughRoomSequence)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case roomID, events, nextRoomSequence, hasMore, logTrimmedThroughRoomSequence
    }
}

public struct ActorRoomLogSubscriptionWire: Equatable, Codable, Sendable {
    public let roomID: RoomID
    public let highWatermark: UInt64
    public let membershipRevision: UInt64

    public init(roomID: RoomID, highWatermark: UInt64, membershipRevision: UInt64) throws {
        _ = try RoomCursor(highWatermark)
        _ = try MembershipRevision(membershipRevision)
        self.roomID = roomID
        self.highWatermark = highWatermark
        self.membershipRevision = membershipRevision
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            roomID: values.decode(RoomID.self, forKey: .roomID),
            highWatermark: values.decode(UInt64.self, forKey: .highWatermark),
            membershipRevision: values.decode(UInt64.self, forKey: .membershipRevision)
        )
    }

    private enum CodingKeys: String, CodingKey { case roomID, highWatermark, membershipRevision }
}

public enum RoomLogQuery: Equatable, Codable, Sendable {
    case pull(ActorRoomLogPullWire)
    case subscribe(ActorRoomLogSubscribeWire)

    public var roomID: RoomID {
        switch self {
        case .pull(let request): request.roomID
        case .subscribe(let request): request.roomID
        }
    }

    public var actorUserID: UserID {
        switch self {
        case .pull(let request): request.actorUserID
        case .subscribe(let request): request.actorUserID
        }
    }

    /// 此处订阅只观察资格与水位。宿主关注注册是单独
    /// 版本化的生命周期操作。
    public var replayPolicy: RoomReplayPolicy { .readOnly }
}

public enum RoomLogQueryResult: Equatable, Codable, Sendable {
    case failure(ActorRoomLogFailureWire)
    case page(ActorRoomLogPageWire)
    case subscription(ActorRoomLogSubscriptionWire)
}

public enum ActorRoomLogFailureWire: String, Equatable, Codable, Sendable {
    case invalidRequest, roomNotFound, actorNotMember, corruptPersistenceState
}
