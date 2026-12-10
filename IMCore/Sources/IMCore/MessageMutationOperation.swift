import Foundation

public enum MessageOperationValidationError: Error, Equatable, Sendable {
    case invalidDeadline, invalidReceipt, invalidKind
}

/// Frozen execution envelope; the inner command remains the domain content contract.
public struct MessageEditOperationCommand: Equatable, Codable, Sendable {
    public let roomID: RoomID
    public let actorUserID: UserID
    public let operationID: MessageEditOperationID
    public let messageID: MessageID
    public let expectedMessageRevision: UInt64
    public let text: String
    public let firstSubmissionDeadlineMilliseconds: UInt64
    public var identity: OperationIdentity { get throws {
        try .init(accountID: actorUserID, scope: .message(roomID,messageID), operation: .editMessage(operationID))
    } }
    public var fingerprint: OperationFingerprint { get throws {
        try messageMutationFingerprint(identity: identity, revision: expectedMessageRevision,
            text: text, deadline: firstSubmissionDeadlineMilliseconds)
    } }
    public init(command: EditMessageCommand, firstSubmissionDeadlineMilliseconds: UInt64) throws {
        try validateMessageOperationDeadline(firstSubmissionDeadlineMilliseconds)
        roomID=command.roomID; actorUserID=command.actorUserID; operationID=command.operationID
        messageID=command.messageID; expectedMessageRevision=command.expectedMessageRevision; text=command.text
        self.firstSubmissionDeadlineMilliseconds=firstSubmissionDeadlineMilliseconds
        _ = try identity
    }
    public func domainCommand(maximumUTF8Bytes: Int) throws -> EditMessageCommand {
        try .init(roomID:roomID,actorUserID:actorUserID,operationID:operationID,messageID:messageID,
            expectedMessageRevision:expectedMessageRevision,text:text,maximumUTF8Bytes:maximumUTF8Bytes)
    }
    private enum CodingKeys:String,CodingKey { case roomID,actorUserID,operationID,messageID,expectedMessageRevision,text,firstSubmissionDeadlineMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        let text=try v.decode(String.self,forKey:.text)
        let command=try EditMessageCommand(roomID:v.decode(RoomID.self,forKey:.roomID),actorUserID:v.decode(UserID.self,forKey:.actorUserID),operationID:v.decode(MessageEditOperationID.self,forKey:.operationID),messageID:v.decode(MessageID.self,forKey:.messageID),expectedMessageRevision:v.decode(UInt64.self,forKey:.expectedMessageRevision),text:text,maximumUTF8Bytes:1_048_576)
        try self.init(command:command,firstSubmissionDeadlineMilliseconds:v.decode(UInt64.self,forKey:.firstSubmissionDeadlineMilliseconds))
    }
}
public struct MessageWithdrawalOperationCommand: Equatable,Codable,Sendable {
    public let roomID:RoomID
    public let actorUserID:UserID
    public let operationID:MessageWithdrawalOperationID
    public let messageID:MessageID
    public let expectedMessageRevision:UInt64
    public let firstSubmissionDeadlineMilliseconds:UInt64
    public var identity:OperationIdentity { get throws { try .init(accountID:actorUserID,scope:.message(roomID,messageID),operation:.withdrawMessage(operationID)) } }
    public var fingerprint:OperationFingerprint { get throws { try messageMutationFingerprint(identity:identity,revision:expectedMessageRevision,text:nil,deadline:firstSubmissionDeadlineMilliseconds) } }
    public init(command:WithdrawMessageCommand,firstSubmissionDeadlineMilliseconds:UInt64) throws {
        try validateMessageOperationDeadline(firstSubmissionDeadlineMilliseconds)
        roomID=command.roomID;actorUserID=command.actorUserID;operationID=command.operationID;messageID=command.messageID
        expectedMessageRevision=command.expectedMessageRevision;self.firstSubmissionDeadlineMilliseconds=firstSubmissionDeadlineMilliseconds
        _ = try identity
    }
    public func domainCommand() throws -> WithdrawMessageCommand { try .init(roomID:roomID,actorUserID:actorUserID,operationID:operationID,messageID:messageID,expectedMessageRevision:expectedMessageRevision) }
    private enum CodingKeys:String,CodingKey { case roomID,actorUserID,operationID,messageID,expectedMessageRevision,firstSubmissionDeadlineMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        let command=try WithdrawMessageCommand(roomID:v.decode(RoomID.self,forKey:.roomID),actorUserID:v.decode(UserID.self,forKey:.actorUserID),operationID:v.decode(MessageWithdrawalOperationID.self,forKey:.operationID),messageID:v.decode(MessageID.self,forKey:.messageID),expectedMessageRevision:v.decode(UInt64.self,forKey:.expectedMessageRevision))
        try self.init(command:command,firstSubmissionDeadlineMilliseconds:v.decode(UInt64.self,forKey:.firstSubmissionDeadlineMilliseconds))
    }
}

/// Minimal historical evidence, never a lease to display an old message body.
public struct MessageMutationCommit:Equatable,Codable,Sendable {
    public let messageID:MessageID
    public let messageRevision:UInt64
    public let roomSequence:UInt64
    public let eventID:EventID
    public init(messageID:MessageID,messageRevision:UInt64,roomSequence:UInt64,eventID:EventID) throws {
        guard messageRevision>0,messageRevision<=UInt64(Int64.max),roomSequence>0,roomSequence<=UInt64(Int64.max) else { throw MessageOperationValidationError.invalidReceipt }
        self.messageID=messageID;self.messageRevision=messageRevision;self.roomSequence=roomSequence;self.eventID=eventID
    }
    private enum CodingKeys:String,CodingKey { case messageID,messageRevision,roomSequence,eventID }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(messageID:v.decode(MessageID.self,forKey:.messageID),messageRevision:v.decode(UInt64.self,forKey:.messageRevision),roomSequence:v.decode(UInt64.self,forKey:.roomSequence),eventID:v.decode(EventID.self,forKey:.eventID))
    }
}
public enum MessageMutationRejection:Equatable,Codable,Sendable {
    case expiredUnsubmitted,permissionDenied,roomNotFound,messageNotFound,alreadyWithdrawn
    case revisionConflict(current:UInt64)
}
public enum MessageMutationTerminalOutcome:Equatable,Codable,Sendable {
    case committed(MessageMutationCommit),rejected(MessageMutationRejection),closed
}
public struct MessageMutationReceipt:Equatable,Codable,Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let outcome:MessageMutationTerminalOutcome
    public let resolvedAtMilliseconds:UInt64
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint,outcome:MessageMutationTerminalOutcome,resolvedAtMilliseconds:UInt64) throws {
        guard identity.kind == .editMessage || identity.kind == .withdrawMessage,
            case .message(_,let target)=identity.scope,
            resolvedAtMilliseconds>0,resolvedAtMilliseconds<=UInt64(Int64.max) else { throw MessageOperationValidationError.invalidReceipt }
        if case .committed(let result)=outcome, result.messageID != target { throw MessageOperationValidationError.invalidReceipt }
        if case .rejected(.revisionConflict(let revision))=outcome, revision==0 || revision>UInt64(Int64.max) { throw MessageOperationValidationError.invalidReceipt }
        self.identity=identity;self.fingerprint=fingerprint;self.outcome=outcome;self.resolvedAtMilliseconds=resolvedAtMilliseconds
    }
    public func validates(identity:OperationIdentity,fingerprint:OperationFingerprint)->Bool { self.identity==identity && self.fingerprint==fingerprint }
    private enum CodingKeys:String,CodingKey { case identity,fingerprint,outcome,resolvedAtMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(identity:v.decode(OperationIdentity.self,forKey:.identity),fingerprint:v.decode(OperationFingerprint.self,forKey:.fingerprint),outcome:v.decode(MessageMutationTerminalOutcome.self,forKey:.outcome),resolvedAtMilliseconds:v.decode(UInt64.self,forKey:.resolvedAtMilliseconds))
    }
}
public struct MessageMutationRecoveryRequest:Equatable,Codable,Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let action:OperationRecoveryRequest.Action
    public let firstSubmissionDeadlineMilliseconds: UInt64?
    public init(
        identity:OperationIdentity,
        fingerprint:OperationFingerprint,
        action:OperationRecoveryRequest.Action,
        firstSubmissionDeadlineMilliseconds: UInt64? = nil
    ) throws {
        guard identity.kind == .editMessage || identity.kind == .withdrawMessage else { throw MessageOperationValidationError.invalidKind }
        if let firstSubmissionDeadlineMilliseconds {
            try validateMessageOperationDeadline(firstSubmissionDeadlineMilliseconds)
        }
        self.identity=identity
        self.fingerprint=fingerprint
        self.action=action
        self.firstSubmissionDeadlineMilliseconds=firstSubmissionDeadlineMilliseconds
    }
    private enum CodingKeys:String,CodingKey { case identity,fingerprint,action,firstSubmissionDeadlineMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(
            identity:v.decode(OperationIdentity.self,forKey:.identity),
            fingerprint:v.decode(OperationFingerprint.self,forKey:.fingerprint),
            action:v.decode(OperationRecoveryRequest.Action.self,forKey:.action),
            firstSubmissionDeadlineMilliseconds:v.decodeIfPresent(UInt64.self,forKey:.firstSubmissionDeadlineMilliseconds)
        )
    }
}
public enum MessageMutationRecoveryResult:Equatable,Codable,Sendable {
    case deferred(MessageOperationRetryHint)
    case receipt(MessageMutationReceipt),unresolved,fingerprintConflict
}
func validateMessageOperationDeadline(_ value:UInt64) throws {
    guard value>0,value<=UInt64(Int64.max) else { throw MessageOperationValidationError.invalidDeadline }
}
private func messageMutationFingerprint(identity:OperationIdentity,revision:UInt64,text:String?,deadline:UInt64) throws -> OperationFingerprint {
    try .init(kind:identity.kind,fields:[.init("identity",.text(identity.storageKey)),.init("expectedRevision",.unsigned(revision)),.init("text",text.map { .text($0) } ?? .absent),.init("firstSubmissionDeadline",.unsigned(deadline))])
}
