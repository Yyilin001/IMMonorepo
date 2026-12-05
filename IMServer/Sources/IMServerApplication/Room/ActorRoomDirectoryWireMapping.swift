import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

private func validateDirectoryPage(_ count: Int, ids: [UserID], cursor: String?) throws {
    guard count <= RoomMembershipDirectoryRequest.maximumPageSize,
          Set(ids).count == count,
          cursor.map({ !$0.isEmpty && $0.utf8.count <= RoomMembershipDirectoryRequest.maximumCursorBytes }) ?? true
    else { throw ActorRoomDirectoryWireError.invalidPage }
}

public extension ActorPublicIdentityWire {
    init(_ value: PublicIdentity) {
        self.init(userID: value.userID, handle: value.handle.rawValue,
                  displayName: value.displayName, accountKind: value.accountKind)
    }

    func domainValue() throws -> PublicIdentity {
        let validatedHandle = try PublicHandle(handle)
        guard validatedHandle.rawValue.utf8.elementsEqual(handle.utf8) else {
            throw ActorRoomDirectoryWireError.invalidIdentity
        }
        let identity = try PublicIdentity(userID: userID, handle: validatedHandle,
                                            displayName: displayName, accountKind: accountKind)
        guard identity.displayName.utf8.elementsEqual(displayName.utf8) else {
            throw ActorRoomDirectoryWireError.invalidIdentity
        }
        return identity
    }
}

public extension ActorMembershipDirectoryQueryWire {
    init(_ value: RoomMembershipDirectoryRequest) throws {
        try self.init(roomID: value.roomID, actorUserID: value.actorUserID,
                      cursor: value.cursor, pageSize: value.pageSize)
    }
    func domainValue() throws -> RoomMembershipDirectoryRequest {
        try .init(roomID: roomID, actorUserID: actorUserID,
                  cursor: cursor, pageSize: pageSize)
    }
}

public extension ActorMembershipDirectoryEntryWire {
    init(_ value: RoomMembershipDirectoryEntry) {
        self.init(userID: value.userID, role: value.role,
                  publicIdentity: .init(value.publicIdentity))
    }
    func domainValue() throws -> RoomMembershipDirectoryEntry {
        let identity = try publicIdentity.domainValue()
        guard identity.userID == userID else { throw ActorRoomDirectoryWireError.invalidIdentity }
        return .init(userID: userID, role: role, publicIdentity: identity)
    }
}

public extension ActorMembershipDirectoryPageWire {
    init(_ value: RoomMembershipDirectoryPage) {
        self.init(roomID: value.roomID, membershipRevision: value.membershipRevision,
                  actorRole: value.actorRole,
                  entries: value.entries.map(ActorMembershipDirectoryEntryWire.init),
                  nextCursor: value.nextCursor)
    }
    func domainValue() throws -> RoomMembershipDirectoryPage {
        guard membershipRevision <= UInt64(Int64.max) else {
            throw RoomMembershipDirectoryError.corruptPersistenceState
        }
        try validateDirectoryPage(entries.count, ids: entries.map(\.userID), cursor: nextCursor)
        return .init(roomID: roomID, membershipRevision: membershipRevision,
                     actorRole: actorRole, entries: try entries.map { try $0.domainValue() },
                     nextCursor: nextCursor)
    }
}

public extension ActorRoleBaselineWire {
    init(_ value: GroupRolePolicyBaseline) {
        self.init(roomID: value.roomID, permissionRevision: value.permissionRevision,
                  membershipRevision: value.membershipRevision, roomSequence: value.roomSequence,
                  adminPermissions: value.adminPermissions.sorted { $0.rawValue < $1.rawValue },
                  memberPermissions: value.memberPermissions.sorted { $0.rawValue < $1.rawValue })
    }
    func domainValue() throws -> GroupRolePolicyBaseline {
        guard Set(adminPermissions).count == adminPermissions.count,
              Set(memberPermissions).count == memberPermissions.count else {
            throw ActorRoomDirectoryWireError.invalidPage
        }
        return try .init(roomID: roomID, permissionRevision: permissionRevision,
                         membershipRevision: membershipRevision, roomSequence: roomSequence,
                         adminPermissions: Set(adminPermissions), memberPermissions: Set(memberPermissions))
    }
}

public extension ActorRoomKindWire {
    init(_ value: RoomKind) {
        switch value {
        case .group: self = .group
        case .direct: self = .direct
        }
    }
    func domainValue() -> RoomKind {
        switch self {
        case .group: .group
        case .direct: .direct
        }
    }
}

public extension ActorUserRoomDirectoryEntryWire {
    init(_ value: UserRoomDirectoryEntry) {
        self.init(roomID: value.roomID, roomKind: .init(value.roomKind),
                  viewerMembershipRevision: value.viewerMembershipRevision,
                  ownerEpoch: value.ownerEpoch)
    }
    func domainValue() throws -> UserRoomDirectoryEntry {
        try .init(roomID: roomID, roomKind: roomKind.domainValue(),
                  viewerMembershipRevision: viewerMembershipRevision, ownerEpoch: ownerEpoch)
    }
}

private func validateUserDirectory(_ entries: [ActorUserRoomDirectoryEntryWire]) throws {
    guard entries.count <= 100, Set(entries.map(\.roomID)).count == entries.count else {
        throw ActorRoomDirectoryWireError.invalidPage
    }
}

public extension ActorUserRoomDirectoryPageWire {
    init(_ value: UserRoomDirectoryPage) {
        self.init(rooms: value.rooms.map(ActorUserRoomDirectoryEntryWire.init),
                  nextCursor: value.nextCursor, topologyGeneration: value.topologyGeneration)
    }
    func domainValue() throws -> UserRoomDirectoryPage {
        try validateUserDirectory(rooms)
        guard !topologyGeneration.isEmpty, topologyGeneration.utf8.count <= 128,
              nextCursor.map({ !$0.isEmpty && $0.utf8.count <= UserRoomDirectoryCursorCodec.maximumBytes }) ?? true else {
            throw ActorRoomDirectoryWireError.invalidPage
        }
        return .init(rooms: try rooms.map { try $0.domainValue() },
                     nextCursor: nextCursor, topologyGeneration: topologyGeneration)
    }
}

public extension ActorUserRoomDirectorySliceWire {
    init(_ value: UserRoomDirectorySlice) {
        self.init(entries: value.entries.map(ActorUserRoomDirectoryEntryWire.init),
                  scannedThrough: value.scannedThrough, hasMore: value.hasMore)
    }
    func domainValue() throws -> UserRoomDirectorySlice {
        try validateUserDirectory(entries)
        guard !hasMore || scannedThrough != nil else {
            throw ActorRoomDirectoryWireError.invalidPage
        }
        return .init(entries: try entries.map { try $0.domainValue() },
                     scannedThrough: scannedThrough, hasMore: hasMore)
    }
}

public extension ActorMembershipDirectoryErrorWire {
    init(_ value: RoomMembershipDirectoryError) {
        switch value {
        case .invalidRequest: self = .invalidRequest
        case .roomNotFound: self = .roomNotFound
        case .actorNotMember: self = .actorNotMember
        case .invalidCursor: self = .invalidCursor
        case .revisionConflict(let current): self = .revisionConflict(currentRevision: current)
        case .ownerChanged: self = .ownerChanged
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }
    func domainValue() -> RoomMembershipDirectoryError {
        switch self {
        case .invalidRequest: .invalidRequest
        case .roomNotFound: .roomNotFound
        case .actorNotMember: .actorNotMember
        case .invalidCursor: .invalidCursor
        case .revisionConflict(let current): .revisionConflict(currentRevision: current)
        case .ownerChanged: .ownerChanged
        case .corruptPersistenceState: .corruptPersistenceState
        }
    }
}

public extension ActorRoleBaselineErrorWire {
    init(_ value: GroupRolePolicyBaselineError) {
        switch value {
        case .roomNotFound: self = .roomNotFound
        case .actorNotMember: self = .actorNotMember
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }
    func domainValue() -> GroupRolePolicyBaselineError {
        switch self {
        case .roomNotFound: .roomNotFound
        case .actorNotMember: .actorNotMember
        case .corruptPersistenceState: .corruptPersistenceState
        }
    }
}
