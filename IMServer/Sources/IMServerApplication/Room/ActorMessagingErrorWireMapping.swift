import IMServerContracts
import IMActorContracts
import IMCore

public extension ActorMessagingErrorWire {
    init?(domainError: any Error) {
        switch domainError {
        case let value as RoomWriteStoreError: self = .sendStore(.init(value))
        case let value as MessageEditStoreError: self = .editStore(.init(value))
        case let value as MessageWithdrawalStoreError: self = .withdrawalStore(.init(value))
        case let value as MessageReactionStoreError: self = .reactionStore(.init(value))
        case let value as SendMessageValidationError: self = .sendValidation(.init(value))
        case let value as MessageEditValidationError: self = .editValidation(.init(value))
        case let value as MessageReactionValidationError: self = .reactionValidation(.init(value))
        case let value as RevisionValidationError: self = .revision(.init(value))
        case let value as RichMessageContentError: self = .content(.init(value))
        case let value as MentionValidationError: self = .mention(.init(value))
        case let value as MediaValidationError: self = .media(.init(value))
        case let value as CoreError: self = .core(.init(value))
        case let value as ActorMessagingMappingError: self = .mapping(.init(value))
        default: return nil
        }
    }

    func domainError() -> any Error {
        switch self {
        case .sendStore(let value): value.domainValue()
        case .editStore(let value): value.domainValue()
        case .withdrawalStore(let value): value.domainValue()
        case .reactionStore(let value): value.domainValue()
        case .sendValidation(let value): value.domainValue()
        case .editValidation(let value): value.domainValue()
        case .reactionValidation(let value): value.domainValue()
        case .revision(let value): value.domainValue()
        case .content(let value): value.domainValue()
        case .mention(let value): value.domainValue()
        case .media(let value): value.domainValue()
        case .core(let value): value.domainValue()
        case .mapping(let value): value.domainValue()
        }
    }
}

public extension ActorMessagingSendStoreErrorWire {
    init(_ value: RoomWriteStoreError) {
        switch value {
        case .roomNotFound: self = .roomNotFound
        case .actorNotEligible: self = .actorNotEligible
        case .actorMuted: self = .actorMuted
        case .roomFrozen: self = .roomFrozen
        case .capacityProfileMismatch: self = .capacityProfileMismatch
        case .corruptPersistenceState: self = .corruptPersistenceState
        case .directMessageBlocked: self = .directMessageBlocked
        case .strangerMessagePermissionDenied: self = .strangerMessagePermissionDenied
        case .strangerMessageLimitReached: self = .strangerMessageLimitReached
        case .replyTargetNotFound: self = .replyTargetNotFound
        }
    }

    func domainValue() -> RoomWriteStoreError {
        switch self {
        case .roomNotFound: .roomNotFound
        case .actorNotEligible: .actorNotEligible
        case .actorMuted: .actorMuted
        case .roomFrozen: .roomFrozen
        case .capacityProfileMismatch: .capacityProfileMismatch
        case .corruptPersistenceState: .corruptPersistenceState
        case .directMessageBlocked: .directMessageBlocked
        case .strangerMessagePermissionDenied: .strangerMessagePermissionDenied
        case .strangerMessageLimitReached: .strangerMessageLimitReached
        case .replyTargetNotFound: .replyTargetNotFound
        }
    }
}

public extension ActorMessagingEditStoreErrorWire {
    init(_ value: MessageEditStoreError) {
        switch value {
        case .roomNotFound: self = .roomNotFound
        case .messageNotFound: self = .messageNotFound
        case .actorNotAuthor: self = .actorNotAuthor
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }

    func domainValue() -> MessageEditStoreError {
        switch self {
        case .roomNotFound: .roomNotFound
        case .messageNotFound: .messageNotFound
        case .actorNotAuthor: .actorNotAuthor
        case .corruptPersistenceState: .corruptPersistenceState
        }
    }
}

public extension ActorMessagingWithdrawalStoreErrorWire {
    init(_ value: MessageWithdrawalStoreError) {
        switch value {
        case .roomNotFound: self = .roomNotFound
        case .messageNotFound: self = .messageNotFound
        case .actorNotAuthor: self = .actorNotAuthor
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }

    func domainValue() -> MessageWithdrawalStoreError {
        switch self {
        case .roomNotFound: .roomNotFound
        case .messageNotFound: .messageNotFound
        case .actorNotAuthor: .actorNotAuthor
        case .corruptPersistenceState: .corruptPersistenceState
        }
    }
}

public extension ActorMessagingReactionStoreErrorWire {
    init(_ value: MessageReactionStoreError) {
        switch value {
        case .roomNotFound: self = .roomNotFound
        case .messageNotFound: self = .messageNotFound
        case .actorNotMember: self = .actorNotMember
        case .messageWithdrawn: self = .messageWithdrawn
        case .reactionLimitReached: self = .reactionLimitReached
        case .corruptPersistenceState: self = .corruptPersistenceState
        }
    }

    func domainValue() -> MessageReactionStoreError {
        switch self {
        case .roomNotFound: .roomNotFound
        case .messageNotFound: .messageNotFound
        case .actorNotMember: .actorNotMember
        case .messageWithdrawn: .messageWithdrawn
        case .reactionLimitReached: .reactionLimitReached
        case .corruptPersistenceState: .corruptPersistenceState
        }
    }
}

public extension ActorMessagingSendValidationErrorWire {
    init(_ value: SendMessageValidationError) {
        switch value {
        case .invalidTextLength: self = .invalidTextLength
        }
    }

    func domainValue() -> SendMessageValidationError {
        switch self {
        case .invalidTextLength: .invalidTextLength
        }
    }
}

public extension ActorMessagingEditValidationErrorWire {
    init(_ value: MessageEditValidationError) {
        switch value {
        case .invalidText: self = .invalidText
        }
    }

    func domainValue() -> MessageEditValidationError {
        switch self {
        case .invalidText: .invalidText
        }
    }
}

public extension ActorMessagingReactionValidationErrorWire {
    init(_ value: MessageReactionValidationError) {
        switch value {
        case .invalidReaction: self = .invalidReaction
        }
    }

    func domainValue() -> MessageReactionValidationError {
        switch self {
        case .invalidReaction: .invalidReaction
        }
    }
}

public extension ActorMessagingRevisionErrorWire {
    init(_ value: RevisionValidationError) {
        switch value {
        case .outOfRange: self = .outOfRange
        }
    }

    func domainValue() -> RevisionValidationError {
        switch self {
        case .outOfRange: .outOfRange
        }
    }
}

public extension ActorMessagingContentErrorWire {
    init(_ value: RichMessageContentError) {
        switch value {
        case .invalidEntity: self = .invalidEntity
        }
    }

    func domainValue() -> RichMessageContentError {
        switch self {
        case .invalidEntity: .invalidEntity
        }
    }
}

public extension ActorMessagingMentionErrorWire {
    init(_ value: MentionValidationError) {
        switch value {
        case .invalidLimits: self = .invalidLimits
        case .invalidTargetSet: self = .invalidTargetSet
        case .notAuthorized: self = .notAuthorized
        }
    }

    func domainValue() -> MentionValidationError {
        switch self {
        case .invalidLimits: .invalidLimits
        case .invalidTargetSet: .invalidTargetSet
        case .notAuthorized: .notAuthorized
        }
    }
}

public extension ActorMessagingMediaErrorWire {
    init(_ value: MediaValidationError) {
        switch value {
        case .invalidLimits: self = .invalidLimits
        case .invalidUploadIntent: self = .invalidUploadIntent
        case .invalidStateTransition: self = .invalidStateTransition
        case .expired: self = .expired
        case .invalidAttachmentSet: self = .invalidAttachmentSet
        case .invalidDownloadTarget: self = .invalidDownloadTarget
        case .invalidPresentation: self = .invalidPresentation
        }
    }

    func domainValue() -> MediaValidationError {
        switch self {
        case .invalidLimits: .invalidLimits
        case .invalidUploadIntent: .invalidUploadIntent
        case .invalidStateTransition: .invalidStateTransition
        case .expired: .expired
        case .invalidAttachmentSet: .invalidAttachmentSet
        case .invalidDownloadTarget: .invalidDownloadTarget
        case .invalidPresentation: .invalidPresentation
        }
    }
}

public extension ActorMessagingCoreErrorWire {
    init(_ value: CoreError) {
        switch value {
        case .invalidIdentifier: self = .invalidIdentifier
        case .invalidNonNegativeValue: self = .invalidNonNegativeValue
        case .invalidPositiveValue: self = .invalidPositiveValue
        case .invalidGeneration: self = .invalidGeneration
        }
    }

    func domainValue() -> CoreError {
        switch self {
        case .invalidIdentifier: .invalidIdentifier
        case .invalidNonNegativeValue: .invalidNonNegativeValue
        case .invalidPositiveValue: .invalidPositiveValue
        case .invalidGeneration: .invalidGeneration
        }
    }
}

public extension ActorMessagingMappingErrorWire {
    init(_ value: ActorMessagingMappingError) {
        switch value {
        case .invalidSequence: self = .invalidSequence
        case .invalidMembershipRevision: self = .invalidMembershipRevision
        case .invalidMediaPresentationIdentity: self = .invalidMediaPresentationIdentity
        case .invalidDate: self = .invalidDate
        case .noncanonicalReaction: self = .noncanonicalReaction
        case .invalidRetryDelay: self = .invalidRetryDelay
        }
    }

    func domainValue() -> ActorMessagingMappingError {
        switch self {
        case .invalidSequence: .invalidSequence
        case .invalidMembershipRevision: .invalidMembershipRevision
        case .invalidMediaPresentationIdentity: .invalidMediaPresentationIdentity
        case .invalidDate: .invalidDate
        case .noncanonicalReaction: .noncanonicalReaction
        case .invalidRetryDelay: .invalidRetryDelay
        }
    }
}
