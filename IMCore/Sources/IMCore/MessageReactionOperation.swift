import Foundation

/// State of this actor's normalized reaction key, independent of message content revisions.
public enum MessageReactionTargetState: String, Codable, Equatable, Sendable {
    case present, absent
}

public struct MessageReactionOperationCommand: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public let operationID: MessageReactionOperationID
    public let messageID: MessageID
    public let reaction: String
    public let targetState: MessageReactionTargetState
    public let expectedReactionRevision: UInt64
    public let firstSubmissionDeadlineMilliseconds: UInt64
    public var identity: OperationIdentity { get throws {
        try .init(accountID: actorUserID, scope: .message(roomID, messageID), operation: .reaction(operationID))
    } }
    public var fingerprint: OperationFingerprint { get throws {
        try .init(kind: .reaction, fields: [
            .init("identity", .text(identity.storageKey)), .init("reaction", .text(reaction)),
            .init("targetState", .text(targetState.rawValue)),
            .init("expectedReactionRevision", .unsigned(expectedReactionRevision)),
            .init("firstSubmissionDeadline", .unsigned(firstSubmissionDeadlineMilliseconds))
        ])
    } }
    public init(command: ChangeMessageReactionCommand, expectedReactionRevision: UInt64,
                firstSubmissionDeadlineMilliseconds: UInt64) throws {
        guard expectedReactionRevision < UInt64(Int64.max) else { throw MessageOperationValidationError.invalidReceipt }
        try validateMessageOperationDeadline(firstSubmissionDeadlineMilliseconds)
        roomID = command.roomID; actorUserID = command.actorUserID; operationID = command.operationID
        messageID = command.messageID; reaction = command.reaction
        targetState = command.action == .add ? .present : .absent
        self.expectedReactionRevision = expectedReactionRevision
        self.firstSubmissionDeadlineMilliseconds = firstSubmissionDeadlineMilliseconds
        _ = try identity
    }
    public func domainCommand() throws -> ChangeMessageReactionCommand {
        try .init(roomID: roomID, actorUserID: actorUserID, operationID: operationID,
                  messageID: messageID, reaction: reaction, action: targetState == .present ? .add : .remove)
    }
    private enum CodingKeys: String, CodingKey {
        case roomID, actorUserID, operationID, messageID, reaction, targetState
        case expectedReactionRevision, firstSubmissionDeadlineMilliseconds
    }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        let target = try v.decode(MessageReactionTargetState.self, forKey: .targetState)
        let command = try ChangeMessageReactionCommand(roomID: v.decode(RoomID.self, forKey: .roomID),
            actorUserID: v.decode(UserID.self, forKey: .actorUserID),
            operationID: v.decode(MessageReactionOperationID.self, forKey: .operationID),
            messageID: v.decode(MessageID.self, forKey: .messageID), reaction: v.decode(String.self, forKey: .reaction),
            action: target == .present ? .add : .remove)
        try self.init(command: command, expectedReactionRevision: v.decode(UInt64.self, forKey: .expectedReactionRevision),
                      firstSubmissionDeadlineMilliseconds: v.decode(UInt64.self, forKey: .firstSubmissionDeadlineMilliseconds))
    }
}

/// Currently authorized own-key editing baseline; never evidence of an old operation's execution.
public struct MessageReactionSnapshot: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public let messageID: MessageID
    public let reaction: String
    public let targetState: MessageReactionTargetState
    public let revision: UInt64
    public init(roomID: RoomID, actorUserID: UserID, messageID: MessageID, reaction: String,
                targetState: MessageReactionTargetState, revision: UInt64) throws {
        let normalized = try ChangeMessageReactionCommand(roomID: roomID, actorUserID: actorUserID,
            operationID: .init(uuid: UUID()), messageID: messageID, reaction: reaction, action: .add).reaction
        guard revision <= UInt64(Int64.max), revision > 0 || targetState == .absent else {
            throw MessageOperationValidationError.invalidReceipt
        }
        self.roomID = roomID; self.actorUserID = actorUserID; self.messageID = messageID
        self.reaction = normalized; self.targetState = targetState; self.revision = revision
    }
    private enum CodingKeys: String, CodingKey { case roomID, actorUserID, messageID, reaction, targetState, revision }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(roomID: v.decode(RoomID.self, forKey: .roomID), actorUserID: v.decode(UserID.self, forKey: .actorUserID),
            messageID: v.decode(MessageID.self, forKey: .messageID), reaction: v.decode(String.self, forKey: .reaction),
            targetState: v.decode(MessageReactionTargetState.self, forKey: .targetState), revision: v.decode(UInt64.self, forKey: .revision))
    }
}

public struct MessageReactionEventProof: Codable, Equatable, Sendable {
    public let roomSequence: UInt64
    public let eventID: EventID
    public init(roomSequence: UInt64, eventID: EventID) throws {
        guard roomSequence > 0, roomSequence <= UInt64(Int64.max) else { throw MessageOperationValidationError.invalidReceipt }
        self.roomSequence = roomSequence; self.eventID = eventID
    }
    private enum CodingKeys: String, CodingKey { case roomSequence, eventID }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(roomSequence: v.decode(UInt64.self, forKey: .roomSequence), eventID: v.decode(EventID.self, forKey: .eventID))
    }
}

/// Every newly committed operation advances revision, including an already-satisfied target.
public struct MessageReactionCommit: Codable, Equatable, Sendable {
    public let targetState: MessageReactionTargetState
    public let revision: UInt64
    public let event: MessageReactionEventProof?
    public init(targetState: MessageReactionTargetState, revision: UInt64, event: MessageReactionEventProof?) throws {
        guard revision > 0, revision <= UInt64(Int64.max) else { throw MessageOperationValidationError.invalidReceipt }
        self.targetState = targetState; self.revision = revision; self.event = event
    }
    private enum CodingKeys: String, CodingKey { case targetState, revision, event }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(targetState: v.decode(MessageReactionTargetState.self, forKey: .targetState),
            revision: v.decode(UInt64.self, forKey: .revision), event: v.decodeIfPresent(MessageReactionEventProof.self, forKey: .event))
    }
}
public enum MessageReactionRejection: Codable, Equatable, Sendable {
    case expiredUnsubmitted, permissionDenied, roomNotFound, messageNotFound, messageWithdrawn, reactionLimitReached
    case revisionConflict(current: UInt64)
}
public enum MessageReactionTerminalOutcome: Codable, Equatable, Sendable {
    case committed(MessageReactionCommit), rejected(MessageReactionRejection), closed
}
/// Minimal original result, not permission to display the message or read its current reaction set.
public struct MessageReactionReceipt: Codable, Equatable, Sendable {
    public let identity: OperationIdentity
    public let fingerprint: OperationFingerprint
    public let outcome: MessageReactionTerminalOutcome
    public let resolvedAtMilliseconds: UInt64
    public init(identity: OperationIdentity, fingerprint: OperationFingerprint,
                outcome: MessageReactionTerminalOutcome, resolvedAtMilliseconds: UInt64) throws {
        guard identity.kind == .reaction, case .message = identity.scope,
              resolvedAtMilliseconds > 0, resolvedAtMilliseconds <= UInt64(Int64.max) else {
            throw MessageOperationValidationError.invalidReceipt
        }
        if case .rejected(.revisionConflict(let current)) = outcome, current > UInt64(Int64.max) {
            throw MessageOperationValidationError.invalidReceipt
        }
        self.identity = identity; self.fingerprint = fingerprint; self.outcome = outcome
        self.resolvedAtMilliseconds = resolvedAtMilliseconds
    }
    public func validates(identity: OperationIdentity, fingerprint: OperationFingerprint) -> Bool {
        self.identity == identity && self.fingerprint == fingerprint
    }
    private enum CodingKeys: String, CodingKey { case identity, fingerprint, outcome, resolvedAtMilliseconds }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(identity: v.decode(OperationIdentity.self, forKey: .identity),
            fingerprint: v.decode(OperationFingerprint.self, forKey: .fingerprint),
            outcome: v.decode(MessageReactionTerminalOutcome.self, forKey: .outcome),
            resolvedAtMilliseconds: v.decode(UInt64.self, forKey: .resolvedAtMilliseconds))
    }
}
public struct MessageReactionRecoveryRequest: Codable, Equatable, Sendable {
    public let identity: OperationIdentity
    public let fingerprint: OperationFingerprint
    public let action: OperationRecoveryRequest.Action
    public init(identity: OperationIdentity, fingerprint: OperationFingerprint, action: OperationRecoveryRequest.Action) throws {
        guard identity.kind == .reaction else { throw MessageOperationValidationError.invalidKind }
        self.identity = identity; self.fingerprint = fingerprint; self.action = action
    }
    private enum CodingKeys: String, CodingKey { case identity, fingerprint, action }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(identity: v.decode(OperationIdentity.self, forKey: .identity),
            fingerprint: v.decode(OperationFingerprint.self, forKey: .fingerprint),
            action: v.decode(OperationRecoveryRequest.Action.self, forKey: .action))
    }
}
public enum MessageReactionRecoveryResult: Codable, Equatable, Sendable {
    case receipt(MessageReactionReceipt), deferred(MessageOperationRetryHint), unresolved, fingerprintConflict
}
