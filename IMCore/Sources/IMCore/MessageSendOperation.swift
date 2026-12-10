import Foundation

/// Domain v3 still binds the immutable message content. Public v1 binds execution admission.
public struct MessageSendOperationCommand:Equatable,Codable,Sendable {
    public let command:SendMessageCommand
    public let firstSubmissionDeadlineMilliseconds:UInt64
    private let preparedIdentity: OperationIdentity
    private let preparedFingerprint: OperationFingerprint
    /// Conservative admission estimate for owned command fields and container overhead.
    /// This is a memory budget, not the JSON or protobuf wire size.
    public let estimatedRetainedBytes: Int
    public var identity:OperationIdentity { get throws { preparedIdentity } }
    public var fingerprint:OperationFingerprint { get throws { preparedFingerprint } }
    public init(command:SendMessageCommand,firstSubmissionDeadlineMilliseconds:UInt64) throws {
        try validateMessageOperationDeadline(firstSubmissionDeadlineMilliseconds)
        guard command.forwardedFrom==nil else { throw MessageOperationValidationError.invalidKind }
        self.command=command;self.firstSubmissionDeadlineMilliseconds=firstSubmissionDeadlineMilliseconds
        let identity = try OperationIdentity(accountID: command.senderUserID, scope: .room(command.roomID), operation: .sendMessage(command.clientMessageID))
        self.preparedIdentity = identity
        self.preparedFingerprint = OperationFingerprint(messageSendIdentity: identity.storageKey,
            domain: command.fingerprint, deadline: firstSubmissionDeadlineMilliseconds)
        var budget = 512 + MemoryLayout<MessageSendOperationCommand>.stride
        func string(_ value: String) {
            // Allow for UTF-8/UTF-16 storage and per-string allocation overhead.
            let (size, overflow) = value.utf8.count.multipliedReportingOverflow(by: 2)
            let (withOverhead, overheadOverflow) = size.addingReportingOverflow(64)
            let (sum, sumOverflow) = budget.addingReportingOverflow(withOverhead)
            budget = overflow || overheadOverflow || sumOverflow ? Int.max : sum
        }
        string(command.roomID.rawValue); string(command.senderUserID.rawValue)
        string(command.clientMessageID.rawValue); string(command.text)
        for media in command.media { string(media.mediaID.rawValue) }
        for mention in command.mentions {
            if case .user(let user) = mention { string(user.rawValue) }
            else { string("") }
        }
        for entity in command.entities { string(entity.linkURL?.absoluteString ?? "") }
        if let reply = command.replyTo { string(reply.messageID.rawValue) }
        let containers = command.media.count * MemoryLayout<MediaReference>.stride
            + command.mentions.count * MemoryLayout<MentionTarget>.stride
            + command.entities.count * MemoryLayout<MessageEntity>.stride
        let (total, overflow) = budget.addingReportingOverflow(containers)
        self.estimatedRetainedBytes = overflow ? Int.max : total
    }
    private enum CodingKeys:String,CodingKey { case command,firstSubmissionDeadlineMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(command:v.decode(SendMessageCommand.self,forKey:.command),firstSubmissionDeadlineMilliseconds:v.decode(UInt64.self,forKey:.firstSubmissionDeadlineMilliseconds))
    }
}
public enum MessageSendOperationRejection:String,Equatable,Codable,Sendable {
    case expiredUnsubmitted,permissionDenied,roomNotFound,invalidContent,directPolicyDenied,closedUnsubmitted
}
public enum MessageSendOperationTerminalOutcome:Equatable,Codable,Sendable {
    /// Acceptance is not delivery, reading, or moderation approval.
    case accepted(MessageOperationAcceptance)
    case rejected(MessageSendOperationRejection)
}
public struct MessageSendOperationReceipt:Equatable,Codable,Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let outcome:MessageSendOperationTerminalOutcome
    public let resolvedAtMilliseconds:UInt64
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint,outcome:MessageSendOperationTerminalOutcome,resolvedAtMilliseconds:UInt64) throws {
        guard identity.kind == .sendMessage,resolvedAtMilliseconds>0,resolvedAtMilliseconds<=UInt64(Int64.max) else { throw MessageOperationValidationError.invalidReceipt }
        self.identity=identity;self.fingerprint=fingerprint;self.outcome=outcome;self.resolvedAtMilliseconds=resolvedAtMilliseconds
    }
    public func validates(identity:OperationIdentity,fingerprint:OperationFingerprint)->Bool { self.identity==identity && self.fingerprint==fingerprint }
    private enum CodingKeys:String,CodingKey { case identity,fingerprint,outcome,resolvedAtMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(identity:v.decode(OperationIdentity.self,forKey:.identity),fingerprint:v.decode(OperationFingerprint.self,forKey:.fingerprint),outcome:v.decode(MessageSendOperationTerminalOutcome.self,forKey:.outcome),resolvedAtMilliseconds:v.decode(UInt64.self,forKey:.resolvedAtMilliseconds))
    }
}
/// Server-enforced submission and result-reconciliation time window for send operations.
///
/// Bounding both first submission and post-deadline recovery/closure allows completed send records
/// older than the retention window to be moved into range-partitioned archive storage and detached
/// without allowing stale offline replays to re-execute or pollute the hot completion index.
public enum MessageSendSubmissionWindow {
    /// Maximum future horizon permitted on a fresh submission (`24 hours`).
    public static let maximumFirstSubmissionHorizonMilliseconds: UInt64 = 86_400_000
    /// Server-guaranteed active reconciliation window after `firstSubmissionDeadlineMilliseconds` (`14 days`).
    public static let maximumRecoveryRetentionMilliseconds: UInt64 = 14 * 86_400_000
    /// Default hot-table retention before archival rotation (`15 days`, covering 24h submission + 14d recovery).
    public static let defaultHotArchivalRetentionSeconds: TimeInterval = 15 * 86_400
    /// Minimum permitted hot-table retention before archival rotation (`15 days`).
    public static let minimumHotArchivalRetentionSeconds: TimeInterval = 15 * 86_400

    public static func isWithinFirstSubmissionHorizon(
        firstSubmissionDeadlineMilliseconds: UInt64,
        nowMilliseconds: UInt64
    ) -> Bool {
        firstSubmissionDeadlineMilliseconds > nowMilliseconds
            && firstSubmissionDeadlineMilliseconds - nowMilliseconds <= maximumFirstSubmissionHorizonMilliseconds
    }

    public static func isPastRecoveryRetention(
        firstSubmissionDeadlineMilliseconds: UInt64,
        nowMilliseconds: UInt64
    ) -> Bool {
        nowMilliseconds > firstSubmissionDeadlineMilliseconds
            && nowMilliseconds - firstSubmissionDeadlineMilliseconds > maximumRecoveryRetentionMilliseconds
    }
}

public struct MessageSendOperationRecoveryRequest:Equatable,Codable,Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let domainFingerprint:SendMessageFingerprint
    public let action: OperationRecoveryRequest.Action
    public let firstSubmissionDeadlineMilliseconds: UInt64?
    public init(
        identity:OperationIdentity,
        fingerprint:OperationFingerprint,
        domainFingerprint:SendMessageFingerprint,
        action: OperationRecoveryRequest.Action = .query,
        firstSubmissionDeadlineMilliseconds: UInt64? = nil
    ) throws {
        guard identity.kind == .sendMessage else { throw MessageOperationValidationError.invalidKind }
        if let firstSubmissionDeadlineMilliseconds {
            try validateMessageOperationDeadline(firstSubmissionDeadlineMilliseconds)
        }
        self.identity=identity
        self.fingerprint=fingerprint
        self.domainFingerprint=domainFingerprint
        self.action=action
        self.firstSubmissionDeadlineMilliseconds=firstSubmissionDeadlineMilliseconds
    }
    public var hasMatchingDeadlineFingerprint: Bool {
        guard let deadline = firstSubmissionDeadlineMilliseconds else { return true }
        let expected = OperationFingerprint(
            messageSendIdentity: identity.storageKey,
            domain: domainFingerprint,
            deadline: deadline
        )
        return expected == fingerprint
    }
    private enum CodingKeys:String,CodingKey { case identity,fingerprint,domainFingerprint,action,firstSubmissionDeadlineMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(
            identity:v.decode(OperationIdentity.self,forKey:.identity),
            fingerprint:v.decode(OperationFingerprint.self,forKey:.fingerprint),
            domainFingerprint:v.decode(SendMessageFingerprint.self,forKey:.domainFingerprint),
            action:v.decode(OperationRecoveryRequest.Action.self,forKey:.action),
            firstSubmissionDeadlineMilliseconds:v.decodeIfPresent(UInt64.self,forKey:.firstSubmissionDeadlineMilliseconds)
        )
    }
}
public enum MessageSendOperationRecoveryResult:Equatable,Codable,Sendable {
    case deferred(MessageOperationRetryHint)
    case receipt(MessageSendOperationReceipt),unresolved,fingerprintConflict
}
