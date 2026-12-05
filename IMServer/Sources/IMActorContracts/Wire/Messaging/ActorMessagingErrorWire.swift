/// 封闭的领域错误集合。基础设施故障或提交结果不明仍属运行时失败，
/// 绝不转成任意远程错误字符串。
public enum ActorMessagingErrorWire: Codable, Equatable, Sendable {
    case sendStore(ActorMessagingSendStoreErrorWire)
    case editStore(ActorMessagingEditStoreErrorWire)
    case withdrawalStore(ActorMessagingWithdrawalStoreErrorWire)
    case reactionStore(ActorMessagingReactionStoreErrorWire)
    case sendValidation(ActorMessagingSendValidationErrorWire)
    case editValidation(ActorMessagingEditValidationErrorWire)
    case reactionValidation(ActorMessagingReactionValidationErrorWire)
    case revision(ActorMessagingRevisionErrorWire)
    case content(ActorMessagingContentErrorWire)
    case mention(ActorMessagingMentionErrorWire)
    case media(ActorMessagingMediaErrorWire)
    case core(ActorMessagingCoreErrorWire)
    case mapping(ActorMessagingMappingErrorWire)
}

public enum ActorMessagingSendStoreErrorWire: String, Codable, CaseIterable, Sendable {
    case roomNotFound
    case actorNotEligible
    case actorMuted
    case roomFrozen
    case capacityProfileMismatch
    case corruptPersistenceState
    case directMessageBlocked
    case strangerMessagePermissionDenied
    case strangerMessageLimitReached
    case replyTargetNotFound
}

public enum ActorMessagingEditStoreErrorWire: String, Codable, CaseIterable, Sendable {
    case roomNotFound
    case messageNotFound
    case actorNotAuthor
    case corruptPersistenceState
}

public enum ActorMessagingWithdrawalStoreErrorWire: String, Codable, CaseIterable, Sendable {
    case roomNotFound
    case messageNotFound
    case actorNotAuthor
    case corruptPersistenceState
}

public enum ActorMessagingReactionStoreErrorWire: String, Codable, CaseIterable, Sendable {
    case roomNotFound
    case messageNotFound
    case actorNotMember
    case messageWithdrawn
    case reactionLimitReached
    case corruptPersistenceState
}

public enum ActorMessagingSendValidationErrorWire: String, Codable, CaseIterable, Sendable {
    case invalidTextLength
}

public enum ActorMessagingEditValidationErrorWire: String, Codable, CaseIterable, Sendable {
    case invalidText
}

public enum ActorMessagingReactionValidationErrorWire: String, Codable, CaseIterable, Sendable {
    case invalidReaction
}

public enum ActorMessagingRevisionErrorWire: String, Codable, CaseIterable, Sendable {
    case outOfRange
}

public enum ActorMessagingContentErrorWire: String, Codable, CaseIterable, Sendable {
    case invalidEntity
}

public enum ActorMessagingMentionErrorWire: String, Codable, CaseIterable, Sendable {
    case invalidLimits
    case invalidTargetSet
    case notAuthorized
}

public enum ActorMessagingMediaErrorWire: String, Codable, CaseIterable, Sendable {
    case invalidLimits
    case invalidUploadIntent
    case invalidStateTransition
    case expired
    case invalidAttachmentSet
    case invalidDownloadTarget
    case invalidPresentation
}

public enum ActorMessagingCoreErrorWire: String, Codable, CaseIterable, Sendable {
    case invalidIdentifier
    case invalidNonNegativeValue
    case invalidPositiveValue
    case invalidGeneration
}

public enum ActorMessagingMappingErrorWire: String, Codable, CaseIterable, Sendable {
    case invalidSequence
    case invalidMembershipRevision
    case invalidMediaPresentationIdentity
    case invalidDate
    case noncanonicalReaction
    case invalidRetryDelay
}
