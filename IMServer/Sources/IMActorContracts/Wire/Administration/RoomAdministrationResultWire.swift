import Foundation
import IMCore

public struct ActorMembershipChangeResultWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let targetUserID: UserID
    public let action: RoomMembershipAction
    public let membershipRevision: UInt64
    public let roomSequence: UInt64
    public let eventID: EventID
    public let createdAt: Date

    public init(roomID: RoomID, targetUserID: UserID, action: RoomMembershipAction,
                membershipRevision: UInt64, roomSequence: UInt64, eventID: EventID, createdAt: Date) {
        self.roomID = roomID; self.targetUserID = targetUserID; self.action = action
        self.membershipRevision = membershipRevision; self.roomSequence = roomSequence
        self.eventID = eventID; self.createdAt = createdAt
    }
}

public enum ActorMembershipOutcomeWire: Codable, Equatable, Sendable {
    case changed(ActorMembershipChangeResultWire)
    case idempotent(ActorMembershipChangeResultWire)
    case idempotencyConflict
    case revisionConflict(current: UInt64)
    case targetAlreadyMember
    case targetNotMember
    case memberLimitReached
    case rateLimited(retryAfterSeconds: Int)
    case unavailable(ActorAdmissionUnavailableWire)
}

public struct ActorPinnedMessageResultWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let messageID: MessageID
    public let isPinned: Bool
    public let roomSequence: UInt64
    public let updatedAt: Date

    public init(roomID: RoomID, messageID: MessageID, isPinned: Bool, roomSequence: UInt64,
                updatedAt: Date) {
        self.roomID = roomID; self.messageID = messageID; self.isPinned = isPinned
        self.roomSequence = roomSequence; self.updatedAt = updatedAt
    }
}

public struct ActorGroupAnnouncementResultWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let body: String
    public let revision: UInt64
    public let roomSequence: UInt64
    public let updatedAt: Date

    public init(roomID: RoomID, body: String, revision: UInt64, roomSequence: UInt64,
                updatedAt: Date) {
        self.roomID = roomID; self.body = body; self.revision = revision
        self.roomSequence = roomSequence; self.updatedAt = updatedAt
    }
}

public struct ActorRolePermissionsResultWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let role: RoomMembershipRole
    public let permissions: [GroupPermission]
    public let revision: UInt64
    public let roomSequence: UInt64

    public init(roomID: RoomID, role: RoomMembershipRole, permissions: [GroupPermission],
                revision: UInt64, roomSequence: UInt64) {
        self.roomID = roomID; self.role = role; self.permissions = permissions
        self.revision = revision; self.roomSequence = roomSequence
    }
}

public struct ActorMemberRoleResultWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let targetUserID: UserID
    public let role: RoomMembershipRole
    public let membershipRevision: UInt64
    public let roomSequence: UInt64

    public init(roomID: RoomID, targetUserID: UserID, role: RoomMembershipRole,
                membershipRevision: UInt64, roomSequence: UInt64) {
        self.roomID = roomID; self.targetUserID = targetUserID; self.role = role
        self.membershipRevision = membershipRevision; self.roomSequence = roomSequence
    }
}

public enum ActorGroupCapabilityOutcomeWire<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    case applied(Value)
    case idempotent(Value)
    case idempotencyConflict
    case alreadyInDesiredState
    case revisionConflict
    case rateLimited(retryAfterSeconds: Int)
    case unavailable(ActorAdmissionUnavailableWire)
}

public struct ActorModerationResultWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let operationID: ModerationOperationID
    public let action: ModerationAction
    public let targetUserID: UserID?
    public let messageID: MessageID?
    public let messageRevision: UInt64?
    public let membershipRevision: UInt64?
    public let muteUntil: Date?
    public let roomSequence: UInt64
    public let eventID: EventID
    public let createdAt: Date

    public init(roomID: RoomID, operationID: ModerationOperationID, action: ModerationAction,
                targetUserID: UserID?, messageID: MessageID?, messageRevision: UInt64?,
                membershipRevision: UInt64?, muteUntil: Date?, roomSequence: UInt64,
                eventID: EventID, createdAt: Date) {
        self.roomID = roomID; self.operationID = operationID; self.action = action
        self.targetUserID = targetUserID; self.messageID = messageID
        self.messageRevision = messageRevision; self.membershipRevision = membershipRevision
        self.muteUntil = muteUntil; self.roomSequence = roomSequence
        self.eventID = eventID; self.createdAt = createdAt
    }
}

public enum ActorModerationOutcomeWire: Codable, Equatable, Sendable {
    case applied(ActorModerationResultWire)
    case idempotent(ActorModerationResultWire)
    case idempotencyConflict
    case targetNotMember
    case messageAlreadyRedacted
    case actionAlreadyInDesiredState
    case rateLimited(retryAfterSeconds: Int)
    case unavailable(ActorAdmissionUnavailableWire)
}

/// 显式镜像：Core 自动生成的展示信息解码器会绕过昵称校验。
public struct ActorGroupMemberPresentationWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let userID: UserID
    public let groupNickname: String?
    public let revision: ProfileRevision

    public init(roomID: RoomID, userID: UserID, groupNickname: String?, revision: ProfileRevision) {
        self.roomID = roomID; self.userID = userID
        self.groupNickname = groupNickname; self.revision = revision
    }
}

public struct ActorGroupNicknamePageWire: Codable, Equatable, Sendable {
    public let values: [ActorGroupMemberPresentationWire]
    public let nextCursor: UserID?

    public init(values: [ActorGroupMemberPresentationWire], nextCursor: UserID?) {
        self.values = values; self.nextCursor = nextCursor
    }
}

public enum RoomAdministrationResult: Codable, Equatable, Sendable {
    case membershipAdmission(MembershipAdmissionResult)
    case membershipRecovery(MembershipRecoveryResult)
    case groupInvitationBaseline(GroupInvitationOperationBaseline)
    case groupInvitationAdmission(GroupInvitationAdmissionResult)
    case groupInvitationRecovery(GroupInvitationOperationRecoveryResult)
    case pinnedBaseline(PinnedMessageBaseline)
    case groupCapabilityAdmission(GroupCapabilityAdmissionResult)
    case groupCapabilityRecovery(GroupCapabilityRecoveryResult)
    case messageModerationAdmission(MessageModerationAdmissionResult)
    case messageModerationRecovery(MessageModerationRecoveryResult)
    case messageModerationBaseline(MessageModerationBaseline)
    case memberAdministrationAdmission(MemberAdministrationAdmissionResult)
    case memberAdministrationRecovery(MemberAdministrationRecoveryResult)
    case groupAvatar(ActorGroupCapabilityOutcomeWire<GroupAvatarChange>)
    case groupAvatarRecovery(GroupAvatarRecoveryResult)
    case personalPreference(PersonalPreferenceReceipt)
    case personalPreferenceFingerprintConflict
    case personalPreferenceRecovery(PersonalPreferenceRecoveryResult)
    case failure(ActorAdministrationFailureWire)
    case membership(ActorMembershipOutcomeWire)
    case pinned(ActorGroupCapabilityOutcomeWire<ActorPinnedMessageResultWire>)
    case announcement(ActorGroupCapabilityOutcomeWire<ActorGroupAnnouncementResultWire>)
    case rolePermissions(ActorGroupCapabilityOutcomeWire<ActorRolePermissionsResultWire>)
    case memberRole(ActorGroupCapabilityOutcomeWire<ActorMemberRoleResultWire>)
    case trustedSafety(ActorModerationOutcomeWire)
    case groupNickname(GroupNicknameUpdateReceipt)
    case groupNicknameRecovery(GroupNicknameRecoveryResult)
    case ownGroupNickname(GroupNicknameSnapshot)
    case groupNicknames(ActorGroupNicknamePageWire)
}
