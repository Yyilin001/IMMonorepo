import Foundation

/// Zero is the absence of a prior personal fact; persisted mutations start at one.
public struct PersonalPreferenceRevision: RawRepresentable, Codable, Equatable, Hashable, Comparable, Sendable {
    public let rawValue: UInt64
    public var signedValue: Int64 { Int64(rawValue) }
    public init?(rawValue: UInt64) {
        guard rawValue <= UInt64(Int64.max) else { return nil }
        self.rawValue = rawValue
    }
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let value = Self(rawValue: try container.decode(UInt64.self)) else {
            throw PersonalPreferenceOperationError.invalidReceipt
        }
        self = value
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
    public static let initial = Self(rawValue: 0)!
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}
public enum PersonalPreferenceOperationError: Error, Equatable, Sendable {
    case invalidDeadline, invalidScope, invalidReceipt
}
public enum PersonalPreferenceValue: Equatable, Codable, Sendable {
    case conversationState(ConversationState)
}
public enum PersonalPreferenceRejection: Equatable, Codable, Sendable {
    case revisionConflict(current: PersonalPreferenceRevision)
    case permissionDenied
    case notFound
    case expiredUnsubmitted
}
public enum PersonalPreferenceTerminalOutcome: Equatable, Codable, Sendable {
    case committed(PersonalPreferenceValue)
    case rejected(PersonalPreferenceRejection)
    case closed
}
public struct PersonalPreferenceReceipt: Equatable, Codable, Sendable {
    public let identity: OperationIdentity
    public let fingerprint: OperationFingerprint
    public let outcome: PersonalPreferenceTerminalOutcome
    public let resolvedAtMilliseconds: UInt64
    public init(
        identity: OperationIdentity, fingerprint: OperationFingerprint,
        outcome: PersonalPreferenceTerminalOutcome, resolvedAtMilliseconds: UInt64
    ) throws {
        try validatePersonalPreferenceIdentity(identity)
        guard resolvedAtMilliseconds <= UInt64(Int64.max) else {
            throw PersonalPreferenceOperationError.invalidReceipt
        }
        if case .committed(let value) = outcome {
            switch (identity.operation, identity.scope, value) {
            case (.conversationPreference, .room(let room), .conversationState(let state)):
                guard room == state.roomID, state.revision.rawValue > 0 else {
                    throw PersonalPreferenceOperationError.invalidReceipt
                }
            default: throw PersonalPreferenceOperationError.invalidReceipt
            }
        }
        self.identity = identity
        self.fingerprint = fingerprint
        self.outcome = outcome
        self.resolvedAtMilliseconds = resolvedAtMilliseconds
    }
    private enum CodingKeys: String, CodingKey { case identity, fingerprint, outcome, resolvedAtMilliseconds }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            identity: v.decode(OperationIdentity.self, forKey: .identity),
            fingerprint: v.decode(OperationFingerprint.self, forKey: .fingerprint),
            outcome: v.decode(PersonalPreferenceTerminalOutcome.self, forKey: .outcome),
            resolvedAtMilliseconds: v.decode(UInt64.self, forKey: .resolvedAtMilliseconds))
    }
}
public struct PersonalPreferenceRecoveryRequest: Equatable, Codable, Sendable {
    public let identity: OperationIdentity
    public let fingerprint: OperationFingerprint
    public let action: OperationRecoveryRequest.Action
    public var roomID: RoomID {
        switch identity.scope {
        case .room(let room): room
        default: preconditionFailure("validated personal preference scope")
        }
    }
    public init(
        identity: OperationIdentity, fingerprint: OperationFingerprint, action: OperationRecoveryRequest.Action
    ) throws {
        try validatePersonalPreferenceIdentity(identity)
        self.identity = identity
        self.fingerprint = fingerprint
        self.action = action
    }
    private enum CodingKeys: String, CodingKey { case identity, fingerprint, action }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            identity: v.decode(OperationIdentity.self, forKey: .identity),
            fingerprint: v.decode(OperationFingerprint.self, forKey: .fingerprint),
            action: v.decode(OperationRecoveryRequest.Action.self, forKey: .action))
    }
}
public enum PersonalPreferenceRecoveryResult: Equatable, Codable, Sendable {
    case receipt(PersonalPreferenceReceipt)
    case unresolved
    case fingerprintConflict
}
private func validatePersonalPreferenceIdentity(_ identity: OperationIdentity) throws {
    switch (identity.operation, identity.scope) {
    case (.conversationPreference, .room): return
    default: throw PersonalPreferenceOperationError.invalidScope
    }
}
