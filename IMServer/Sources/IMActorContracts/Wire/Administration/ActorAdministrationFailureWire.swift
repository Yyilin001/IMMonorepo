import Foundation

/// 有限的 D2 领域错误。传输与基础设施错误仍由房间调用信封承载。
public enum ActorMembershipFailureWire: String, Codable, Equatable, Sendable {
    case ownerChanged, roomNotFound, actorNotOwner, targetUnavailable, corruptPersistenceState
}
public enum ActorGroupCapabilityFailureWire: String, Codable, Equatable, Sendable {
    case resourceUnavailable, operationClosed
    case roomNotFound, messageNotFound, actorNotMember, actorNotAuthorized
    case targetNotMember, notGroupRoom, messageWithdrawn, corruptPersistenceState
}
public enum ActorModerationFailureWire: String, Codable, Equatable, Sendable {
    case roomNotFound, messageNotFound, actorNotAuthorized, unsupportedAction, corruptPersistenceState
}
public enum ActorProfileFailureWire: Codable, Equatable, Sendable {
    case unavailable, forbidden
    case revisionConflict(current: UInt64?)
    case operationPayloadMismatch, invalidPresentation, corruptPersistenceState
}
public enum ActorAdministrationInputFailureWire: String, Codable, Equatable, Sendable {
    case invalidIdentifier, invalidNonNegativeValue, invalidPositiveValue, invalidGeneration
    case revisionOutOfRange, selfTargetingNotAllowed
    case ownerPolicyIsImmutable, memberRoleCannotBeOwner, emptyAnnouncement, announcementTooLarge
    case invalidReasonCode, invalidActionShape, invalidMuteExpiry, moderationNotAuthorized
    case invalidProfileView, invalidDisplayName
    case invalidPermissionList, invalidDate, invalidPageLimit, invalidRetryAfter
    case trustedActionOnUserLane
}
public enum ActorAdministrationFailureWire: Codable, Equatable, Sendable, Error {
    case invitation(ActorInvitationErrorWire)
    case membership(ActorMembershipFailureWire)
    case groupCapability(ActorGroupCapabilityFailureWire)
    case moderation(ActorModerationFailureWire)
    case profile(ActorProfileFailureWire)
    case input(ActorAdministrationInputFailureWire)
}
