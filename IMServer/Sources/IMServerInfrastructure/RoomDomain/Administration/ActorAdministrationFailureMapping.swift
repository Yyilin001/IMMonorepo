import IMServerApplication
import IMActorContracts
import IMCore

extension ActorAdministrationFailureWire {
/// 返回 nil 表示这不是 D2 业务或领域错误，应交由外层房间运行时分类。
    public init?(domainError error: any Error) {
        if let value = error as? GroupInvitationServiceError {
            self = .invitation(.init(domain:value))
        } else if let value = error as? RoomMembershipStoreError {
            switch value {
            case .ownerChanged: self = .membership(.ownerChanged)
            case .roomNotFound: self = .membership(.roomNotFound)
            case .actorNotOwner: self = .membership(.actorNotOwner)
            case .targetUnavailable: self = .membership(.targetUnavailable)
            case .corruptPersistenceState: self = .membership(.corruptPersistenceState)
            }
        } else if let value = error as? GroupCapabilitiesStoreError {
            switch value {
            case .resourceUnavailable: self = .groupCapability(.resourceUnavailable)
            case .operationClosed: self = .groupCapability(.operationClosed)
            case .roomNotFound: self = .groupCapability(.roomNotFound)
            case .messageNotFound: self = .groupCapability(.messageNotFound)
            case .actorNotMember: self = .groupCapability(.actorNotMember)
            case .actorNotAuthorized: self = .groupCapability(.actorNotAuthorized)
            case .targetNotMember: self = .groupCapability(.targetNotMember)
            case .notGroupRoom: self = .groupCapability(.notGroupRoom)
            case .messageWithdrawn: self = .groupCapability(.messageWithdrawn)
            case .corruptPersistenceState: self = .groupCapability(.corruptPersistenceState)
            }
        } else if let value = error as? ModerationStoreError {
            switch value {
            case .roomNotFound: self = .moderation(.roomNotFound)
            case .messageNotFound: self = .moderation(.messageNotFound)
            case .actorNotAuthorized: self = .moderation(.actorNotAuthorized)
            case .unsupportedAction: self = .moderation(.unsupportedAction)
            case .corruptPersistenceState: self = .moderation(.corruptPersistenceState)
            }
        } else if let value = error as? ProfilePresentationError {
            switch value {
            case .unavailable: self = .profile(.unavailable)
            case .forbidden: self = .profile(.forbidden)
            case .revisionConflict(let revision): self = .profile(.revisionConflict(current: revision?.rawValue))
            case .operationPayloadMismatch: self = .profile(.operationPayloadMismatch)
            case .invalidPresentation: self = .profile(.invalidPresentation)
            case .corruptPersistenceState: self = .profile(.corruptPersistenceState)
            }
        } else if let value = error as? ActorAdministrationWireError {
            switch value {
            case .invalidPermissionList: self = .input(.invalidPermissionList)
            case .invalidDate: self = .input(.invalidDate)
            case .invalidPageLimit: self = .input(.invalidPageLimit)
            case .invalidRetryAfter: self = .input(.invalidRetryAfter)
            case .trustedActionOnUserLane: self = .input(.trustedActionOnUserLane)
            }
        } else if let value = error as? CoreError {
            switch value {
            case .invalidIdentifier: self = .input(.invalidIdentifier)
            case .invalidNonNegativeValue: self = .input(.invalidNonNegativeValue)
            case .invalidPositiveValue: self = .input(.invalidPositiveValue)
            case .invalidGeneration: self = .input(.invalidGeneration)
            }
        } else if error is RevisionValidationError {
            self = .input(.revisionOutOfRange)
        } else if error is RoomMembershipValidationError {
            self = .input(.selfTargetingNotAllowed)
        } else if let value = error as? GroupPermissionValidationError {
            switch value {
            case .ownerPolicyIsImmutable: self = .input(.ownerPolicyIsImmutable)
            case .memberRoleCannotBeOwner: self = .input(.memberRoleCannotBeOwner)
            case .emptyAnnouncement: self = .input(.emptyAnnouncement)
            case .announcementTooLarge: self = .input(.announcementTooLarge)
            }
        } else if let value = error as? ModerationValidationError {
            switch value {
            case .invalidReasonCode: self = .input(.invalidReasonCode)
            case .invalidActionShape: self = .input(.invalidActionShape)
            case .invalidMuteExpiry: self = .input(.invalidMuteExpiry)
            }
        } else if error is ModerationAuthorizationError {
            self = .input(.moderationNotAuthorized)
        } else if let value = error as? ProfilePresentationValidationError {
            switch value {
            case .invalidProfileView: self = .input(.invalidProfileView)
            case .invalidDisplayName: self = .input(.invalidDisplayName)
            }
        } else {
            return nil
        }
    }

    public func domainError() throws -> any Error {
        switch self {
        case .invitation(let value): return try value.toServiceError()
        case .membership(let value):
            switch value {
            case .ownerChanged: return RoomMembershipStoreError.ownerChanged
            case .roomNotFound: return RoomMembershipStoreError.roomNotFound
            case .actorNotOwner: return RoomMembershipStoreError.actorNotOwner
            case .targetUnavailable: return RoomMembershipStoreError.targetUnavailable
            case .corruptPersistenceState: return RoomMembershipStoreError.corruptPersistenceState
            }
        case .groupCapability(let value):
            switch value {
            case .resourceUnavailable: return GroupCapabilitiesStoreError.resourceUnavailable
            case .operationClosed: return GroupCapabilitiesStoreError.operationClosed
            case .roomNotFound: return GroupCapabilitiesStoreError.roomNotFound
            case .messageNotFound: return GroupCapabilitiesStoreError.messageNotFound
            case .actorNotMember: return GroupCapabilitiesStoreError.actorNotMember
            case .actorNotAuthorized: return GroupCapabilitiesStoreError.actorNotAuthorized
            case .targetNotMember: return GroupCapabilitiesStoreError.targetNotMember
            case .notGroupRoom: return GroupCapabilitiesStoreError.notGroupRoom
            case .messageWithdrawn: return GroupCapabilitiesStoreError.messageWithdrawn
            case .corruptPersistenceState: return GroupCapabilitiesStoreError.corruptPersistenceState
            }
        case .moderation(let value):
            switch value {
            case .roomNotFound: return ModerationStoreError.roomNotFound
            case .messageNotFound: return ModerationStoreError.messageNotFound
            case .actorNotAuthorized: return ModerationStoreError.actorNotAuthorized
            case .unsupportedAction: return ModerationStoreError.unsupportedAction
            case .corruptPersistenceState: return ModerationStoreError.corruptPersistenceState
            }
        case .profile(let value):
            switch value {
            case .unavailable: return ProfilePresentationError.unavailable
            case .forbidden: return ProfilePresentationError.forbidden
            case .revisionConflict(let current):
                if let current {
                    guard let revision = ProfileRevision(rawValue: current) else {
                        throw RevisionValidationError.outOfRange
                    }
                    return ProfilePresentationError.revisionConflict(revision)
                }
                return ProfilePresentationError.revisionConflict(nil)
            case .operationPayloadMismatch: return ProfilePresentationError.operationPayloadMismatch
            case .invalidPresentation: return ProfilePresentationError.invalidPresentation
            case .corruptPersistenceState: return ProfilePresentationError.corruptPersistenceState
            }
        case .input(let value):
            switch value {
            case .invalidIdentifier: return CoreError.invalidIdentifier
            case .invalidNonNegativeValue: return CoreError.invalidNonNegativeValue
            case .invalidPositiveValue: return CoreError.invalidPositiveValue
            case .invalidGeneration: return CoreError.invalidGeneration
            case .revisionOutOfRange: return RevisionValidationError.outOfRange
            case .selfTargetingNotAllowed: return RoomMembershipValidationError.selfTargetingNotAllowed
            case .ownerPolicyIsImmutable: return GroupPermissionValidationError.ownerPolicyIsImmutable
            case .memberRoleCannotBeOwner: return GroupPermissionValidationError.memberRoleCannotBeOwner
            case .emptyAnnouncement: return GroupPermissionValidationError.emptyAnnouncement
            case .announcementTooLarge: return GroupPermissionValidationError.announcementTooLarge
            case .invalidReasonCode: return ModerationValidationError.invalidReasonCode
            case .invalidActionShape: return ModerationValidationError.invalidActionShape
            case .invalidMuteExpiry: return ModerationValidationError.invalidMuteExpiry
            case .moderationNotAuthorized: return ModerationAuthorizationError.notAuthorized
            case .invalidProfileView: return ProfilePresentationValidationError.invalidProfileView
            case .invalidDisplayName: return ProfilePresentationValidationError.invalidDisplayName
            case .invalidPermissionList: return ActorAdministrationWireError.invalidPermissionList
            case .invalidDate: return ActorAdministrationWireError.invalidDate
            case .invalidPageLimit: return ActorAdministrationWireError.invalidPageLimit
            case .invalidRetryAfter: return ActorAdministrationWireError.invalidRetryAfter
            case .trustedActionOnUserLane: return ActorAdministrationWireError.trustedActionOnUserLane
            }
        }
    }
}
