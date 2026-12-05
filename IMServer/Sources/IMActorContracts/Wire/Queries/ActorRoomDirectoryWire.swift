import Foundation
import IMCore

public enum ActorRoomDirectoryWireError: Error, Equatable, Sendable {
    case invalidRequest
    case invalidCursor
    case invalidPage
    case invalidIdentity
}

/// 显式镜像，避免将自动生成的 PublicHandle 解码误当作校验。
public struct ActorPublicIdentityWire: Codable, Equatable, Sendable {
    public let userID: UserID
    public let handle: String
    public let displayName: String
    public let accountKind: AccountKind

    public init(userID: UserID, handle: String, displayName: String, accountKind: AccountKind) {
        self.userID = userID; self.handle = handle
        self.displayName = displayName; self.accountKind = accountKind
    }
}

public struct ActorMembershipDirectoryQueryWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public let cursor: String?
    public let pageSize: Int

    public init(roomID: RoomID, actorUserID: UserID, cursor: String?, pageSize: Int) throws {
        let trimmed = cursor?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...100).contains(pageSize),
              trimmed.map({ !$0.isEmpty && $0.utf8.count <= 512 }) ?? true,
              trimmed == cursor else { throw ActorRoomDirectoryWireError.invalidRequest }
        self.roomID = roomID; self.actorUserID = actorUserID
        self.cursor = cursor; self.pageSize = pageSize
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(roomID: values.decode(RoomID.self, forKey: .roomID),
                      actorUserID: values.decode(UserID.self, forKey: .actorUserID),
                      cursor: values.decodeIfPresent(String.self, forKey: .cursor),
                      pageSize: values.decode(Int.self, forKey: .pageSize))
    }

    private enum CodingKeys: String, CodingKey { case roomID, actorUserID, cursor, pageSize }
}

public struct ActorMembershipDirectoryEntryWire: Codable, Equatable, Sendable {
    public let userID: UserID
    public let role: RoomMembershipRole
    public let publicIdentity: ActorPublicIdentityWire
    public init(userID: UserID, role: RoomMembershipRole,
                publicIdentity: ActorPublicIdentityWire) {
        self.userID = userID; self.role = role; self.publicIdentity = publicIdentity
    }
}

public struct ActorMembershipDirectoryPageWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let membershipRevision: UInt64
    public let actorRole: RoomMembershipRole
    public let entries: [ActorMembershipDirectoryEntryWire]
    public let nextCursor: String?

    public init(roomID: RoomID, membershipRevision: UInt64, actorRole: RoomMembershipRole,
                entries: [ActorMembershipDirectoryEntryWire], nextCursor: String?) {
        self.roomID = roomID; self.membershipRevision = membershipRevision
        self.actorRole = actorRole; self.entries = entries; self.nextCursor = nextCursor
    }
}

public struct ActorRoleBaselineQueryWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public init(roomID: RoomID, actorUserID: UserID) {
        self.roomID = roomID; self.actorUserID = actorUserID
    }
}

public struct ActorRoleBaselineWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let permissionRevision: UInt64
    public let membershipRevision: UInt64
    public let roomSequence: UInt64
    public let adminPermissions: [GroupPermission]
    public let memberPermissions: [GroupPermission]

    public init(roomID: RoomID, permissionRevision: UInt64, membershipRevision: UInt64,
                roomSequence: UInt64, adminPermissions: [GroupPermission],
                memberPermissions: [GroupPermission]) {
        self.roomID = roomID; self.permissionRevision = permissionRevision
        self.membershipRevision = membershipRevision; self.roomSequence = roomSequence
        self.adminPermissions = adminPermissions; self.memberPermissions = memberPermissions
    }
}

public enum RoomDirectoryQuery: Codable, Equatable, Sendable {
    case membership(ActorMembershipDirectoryQueryWire)
    case roleBaseline(ActorRoleBaselineQueryWire)

    public var roomID: RoomID {
        switch self {
        case .membership(let value): value.roomID
        case .roleBaseline(let value): value.roomID
        }
    }
    public var actorUserID: UserID {
        switch self {
        case .membership(let value): value.actorUserID
        case .roleBaseline(let value): value.actorUserID
        }
    }
    public var replayPolicy: RoomReplayPolicy { .readOnly }
}

public enum ActorMembershipDirectoryErrorWire: Codable, Equatable, Sendable {
    case invalidRequest
    case roomNotFound
    case actorNotMember
    case invalidCursor
    case revisionConflict(currentRevision: UInt64)
    case ownerChanged
    case corruptPersistenceState
}

public enum ActorRoleBaselineErrorWire: String, Codable, Equatable, Sendable {
    case roomNotFound, actorNotMember, corruptPersistenceState
}

public enum RoomDirectoryResult: Codable, Equatable, Sendable {
    case membershipFailure(ActorMembershipDirectoryErrorWire)
    case roleBaselineFailure(ActorRoleBaselineErrorWire)
    case membership(ActorMembershipDirectoryPageWire)
    case roleBaseline(ActorRoleBaselineWire)
}

public enum ActorRoomKindWire: String, Codable, Equatable, Sendable {
    case group
    case direct
}

public struct ActorUserRoomDirectoryEntryWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let roomKind: ActorRoomKindWire
    public let viewerMembershipRevision: UInt64
    public let ownerEpoch: UInt64
    public init(roomID: RoomID, roomKind: ActorRoomKindWire,
                viewerMembershipRevision: UInt64, ownerEpoch: UInt64) {
        self.roomID = roomID; self.roomKind = roomKind
        self.viewerMembershipRevision = viewerMembershipRevision; self.ownerEpoch = ownerEpoch
    }
}

public struct ActorUserRoomDirectoryPageWire: Codable, Equatable, Sendable {
    public let rooms: [ActorUserRoomDirectoryEntryWire]
    public let nextCursor: String?
    public let topologyGeneration: String
    public init(rooms: [ActorUserRoomDirectoryEntryWire], nextCursor: String?,
                topologyGeneration: String) {
        self.rooms = rooms; self.nextCursor = nextCursor
        self.topologyGeneration = topologyGeneration
    }
}

/// 物理存储的扫描进度与可见条目分别记录。
public struct ActorUserRoomDirectorySliceWire: Codable, Equatable, Sendable {
    public let entries: [ActorUserRoomDirectoryEntryWire]
    public let scannedThrough: RoomID?
    public let hasMore: Bool
    public init(entries: [ActorUserRoomDirectoryEntryWire], scannedThrough: RoomID?, hasMore: Bool) {
        self.entries = entries; self.scannedThrough = scannedThrough; self.hasMore = hasMore
    }
}
