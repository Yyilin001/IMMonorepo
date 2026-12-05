import Foundation

public enum ReadRetention: String, Codable, Sendable {
    case persistentProjection, businessSnapshot, presentationLease, onlineOnly
}
public enum ReadConsistency: Equatable, Codable, Sendable {
    case cached, refresh, authority(minimumRevision: UInt64?)
}
public enum ReplayCapability: String, Codable, Sendable {
    case forbidden, sameIdentity, monotonicTarget
}
public enum OperationMergeRule: String, Codable, Sendable {
    case never, unfrozenTarget, maximumWatermark
}
public struct CommandPolicy: Equatable, Sendable {
    public let kind: OperationKind
    public let firstSubmissionWindowMilliseconds: UInt64?
    public let replay: ReplayCapability
    public let mergeRule: OperationMergeRule
    /// Per recovery round; lifetime attempts remain cumulative. Only an explicit user restart opens a new round.
    public let maximumAutomaticAttempts: UInt32
    public let maximumPayloadBytes: UInt64

    public static func registered(for kind: OperationKind) -> Self {
        let window: UInt64?
        let merge: OperationMergeRule
        switch kind {
        case .readReceipt: window = nil; merge = .maximumWatermark
        case .conversationPreference: window = 7 * 86_400_000; merge = .unfrozenTarget
        case .sendMessage, .forwardMessage, .profileUpdate, .contactAlias, .groupNickname, .mediaUpload:
            window = 86_400_000; merge = .never
        case .reaction: window = 86_400_000; merge = .unfrozenTarget
        case .editMessage, .withdrawMessage, .directRoom, .groupRoom, .relationship, .groupJoinRequest:
            window = 600_000; merge = .never
        case .membership, .moderation, .memberMute, .moderatedMemberRemoval, .userBlock, .strangerMessagePreference, .userAddPreference,
             .readReceiptPreference, .liveActivityPreference, .pinnedMessage, .groupAnnouncement,
             .groupPermission, .groupRole, .groupOwnership, .groupDissolution, .groupInvite, .groupJoinDecision, .groupAvatar:
            window = 120_000; merge = .never
        }
        return Self(kind: kind, firstSubmissionWindowMilliseconds: window,
                    replay: kind == .readReceipt ? .monotonicTarget : .sameIdentity,
                    mergeRule: merge, maximumAutomaticAttempts: 5, maximumPayloadBytes: kind == .groupRoom ? 8_388_608 : 1_048_576)
    }

    /// A deadline gates first submission only. An attempted identity always needs recovery.
    public func actionAtDeadline(submission: OperationSubmissionEvidence) -> OperationDeadlineAction {
        switch submission {
        case .neverSubmitted: .expireUnsubmitted
        case .submissionStarted: .recoverOriginalIdentity
        }
    }
}
public enum OperationSubmissionEvidence: String, Codable, Sendable { case neverSubmitted, submissionStarted }
public enum OperationDeadlineAction: String, Codable, Sendable { case expireUnsubmitted, recoverOriginalIdentity }

public struct QueryPolicy: Equatable, Sendable {
    public let retention: ReadRetention
    public let consistency: ReadConsistency
    public let maximumResponseBytes: UInt64
    public init(retention: ReadRetention, consistency: ReadConsistency, maximumResponseBytes: UInt64) throws {
        guard maximumResponseBytes > 0 else { throw CoreError.invalidPositiveValue }
        self.retention = retention; self.consistency = consistency; self.maximumResponseBytes = maximumResponseBytes
    }
}
public enum TransferMode: String, Codable, Sendable { case foreground, backgroundAuthorized }
public struct TransferPolicy: Equatable, Sendable {
    public let mode: TransferMode
    public let maximumBytes: UInt64
    public let maximumConcurrentParts: UInt32
    public init(mode: TransferMode, maximumBytes: UInt64, maximumConcurrentParts: UInt32) throws {
        guard maximumBytes > 0, maximumConcurrentParts > 0 else { throw CoreError.invalidPositiveValue }
        self.mode = mode; self.maximumBytes = maximumBytes; self.maximumConcurrentParts = maximumConcurrentParts
    }
}

/// Authentication has a separate replay boundary; a one-time proof never becomes a command retry.
public enum AuthenticationPolicy: Equatable, Sendable {
    case oneTimeProof
    case credentialOperation
    public var replay: ReplayCapability {
        switch self {
        case .oneTimeProof: .forbidden
        case .credentialOperation: .sameIdentity
        }
    }
}
