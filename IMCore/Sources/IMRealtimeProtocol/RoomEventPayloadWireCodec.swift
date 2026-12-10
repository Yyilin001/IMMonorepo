import Foundation
import IMCore

public extension IMRoomEventPayload {
    /// Canonical room-log `projection_kind` category derived directly from the typed `oneof kind`.
    var projectionKind: String? {
        switch kind {
        case .messageAccepted?, .messageEdited?, .messageTombstone?:
            return "message"
        case .memberMuted?, .roomFreezeChanged?:
            return "moderation"
        case .pinnedMessageChanged?, .announcementChanged?, .rolePermissionsChanged?,
             .memberRoleChanged?, .groupAvatarChanged?, .groupNicknameChanged?:
            return "group_capability"
        case .groupCreated?:
            return "room"
        case .membershipChanged?, .ownershipTransferred?, .groupDissolved?:
            return "membership"
        case nil:
            return nil
        }
    }

    /// Canonical room-log `event_type` string matching `im.room_events.event_type`.
    var eventType: String? {
        switch kind {
        case .messageAccepted?:
            return "message.accepted"
        case .messageEdited?:
            return "message.edited"
        case .messageTombstone(let tombstone)?:
            switch tombstone.kind {
            case .withdrawn: return "message.withdrawn"
            case .redacted: return "message.redacted"
            case .unspecified, .UNRECOGNIZED: return nil
            }
        case .memberMuted?:
            return "member.muted"
        case .roomFreezeChanged(let freeze)?:
            return freeze.isFrozen ? "room.frozen" : "room.unfrozen"
        case .pinnedMessageChanged?:
            return "message.pinned_changed"
        case .announcementChanged?:
            return "group.announcement_changed"
        case .rolePermissionsChanged?:
            return "group.role_permissions_changed"
        case .memberRoleChanged?:
            return "group.member_role_changed"
        case .groupAvatarChanged?:
            return "group.avatar_changed"
        case .groupNicknameChanged?:
            return "group.nickname_changed"
        case .groupCreated?:
            return "room.created"
        case .membershipChanged?:
            return "membership_changed"
        case .ownershipTransferred?:
            return "group.ownership_transferred"
        case .groupDissolved?:
            return "group.dissolved"
        case nil:
            return nil
        }
    }

    /// 16-byte binary room UUID contained in the inner variant.
    var roomIDBytes: Data? {
        switch kind {
        case .messageAccepted(let v)?: v.roomID
        case .messageEdited(let v)?: v.roomID
        case .messageTombstone(let v)?: v.roomID
        case .memberMuted(let v)?: v.roomID
        case .roomFreezeChanged(let v)?: v.roomID
        case .pinnedMessageChanged(let v)?: v.roomID
        case .announcementChanged(let v)?: v.roomID
        case .rolePermissionsChanged(let v)?: v.roomID
        case .memberRoleChanged(let v)?: v.roomID
        case .groupAvatarChanged(let v)?: v.roomID
        case .groupNicknameChanged(let v)?: v.roomID
        case .groupCreated(let v)?: v.roomID
        case .membershipChanged(let v)?: v.roomID
        case .ownershipTransferred(let v)?: v.roomID
        case .groupDissolved(let v)?: v.roomID
        case nil: nil
        }
    }

    func requireRoomID() throws -> RoomID {
        guard let bytes = roomIDBytes else { throw RealtimeWireCodecError.invalidPayload }
        return try RoomID(wireBytes: bytes)
    }

    /// Extracts `(messageID, messageRevision)` for message events (`accepted`, `edited`, `withdrawn`, `redacted`).
    func messageIdentity() throws -> (messageID: UUID, revision: UInt64)? {
        switch kind {
        case .messageAccepted(let v)?:
            return (try UUID(wireBytes: v.messageID), v.messageRevision)
        case .messageEdited(let v)?:
            return (try UUID(wireBytes: v.messageID), v.messageRevision)
        case .messageTombstone(let v)?:
            return (try UUID(wireBytes: v.messageID), v.messageRevision)
        default:
            return nil
        }
    }

    /// Effective post-commit membership revision for live group subscription routing.
    var postCommitMembershipRevision: UInt64? {
        switch kind {
        case .groupCreated(let v)?: v.membershipRevision
        case .membershipChanged(let v)?: v.membershipRevision
        case .ownershipTransferred(let v)?: v.membershipRevision
        case .groupDissolved(let v)?: v.membershipRevision
        case .memberRoleChanged(let v)?: v.membershipRevision
        default: nil
        }
    }
}
