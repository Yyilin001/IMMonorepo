import Foundation

public enum DirectRoomOperationValidationError:Error,Equatable,Sendable { case invalidCommand,invalidReceipt,invalidProof }
/// Opening a conversation retains this ID even when submission is uncertain.
public struct DirectRoomOperationCommand:Codable,Equatable,Sendable {
    public let actorUserID:UserID
    public let operationID:DirectRoomOperationID
    public let targetUserID:UserID
    public let firstSubmissionDeadlineMilliseconds:UInt64
    public init(actorUserID:UserID,operationID:DirectRoomOperationID,targetUserID:UserID,firstSubmissionDeadlineMilliseconds:UInt64) throws {
        guard actorUserID != targetUserID,actorUserID.uuidValue != nil,targetUserID.uuidValue != nil,operationID.uuidValue != nil,firstSubmissionDeadlineMilliseconds>0,firstSubmissionDeadlineMilliseconds<=UInt64(Int64.max) else { throw DirectRoomOperationValidationError.invalidCommand }
        self.actorUserID=actorUserID;self.operationID=operationID;self.targetUserID=targetUserID;self.firstSubmissionDeadlineMilliseconds=firstSubmissionDeadlineMilliseconds
    }
    public var identity:OperationIdentity { get throws { try .init(accountID:actorUserID,scope:.userPair(actorUserID,targetUserID),operation:.directRoom(operationID)) } }
    public var fingerprint:OperationFingerprint { get throws { try .init(kind:.directRoom,fields:[.init("identity",.text(identity.storageKey)),.init("firstSubmissionDeadline",.unsigned(firstSubmissionDeadlineMilliseconds))]) } }
    private enum CodingKeys:CodingKey { case actorUserID,operationID,targetUserID,firstSubmissionDeadlineMilliseconds }
    public init(from decoder:any Decoder) throws { let c=try decoder.container(keyedBy:CodingKeys.self);try self.init(actorUserID:c.decode(UserID.self,forKey:.actorUserID),operationID:c.decode(DirectRoomOperationID.self,forKey:.operationID),targetUserID:c.decode(UserID.self,forKey:.targetUserID),firstSubmissionDeadlineMilliseconds:c.decode(UInt64.self,forKey:.firstSubmissionDeadlineMilliseconds)) }
}
public enum DirectRoomOperationRejection:Codable,Equatable,Sendable { case firstSubmissionExpired,invalidDeadline,permissionDenied }
public enum DirectRoomOperationTerminalOutcome:Codable,Equatable,Sendable { case opened(roomID:RoomID,createdAtMilliseconds:UInt64),rejected(DirectRoomOperationRejection),closed }
/// Minimal original proof. It grants neither target-profile nor message-body access.
public struct DirectRoomOperationReceipt:Codable,Equatable,Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let outcome:DirectRoomOperationTerminalOutcome
    public let resolvedAtMilliseconds:UInt64
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint,outcome:DirectRoomOperationTerminalOutcome,resolvedAtMilliseconds:UInt64) throws {
        guard identity.kind == .directRoom,case .userPair(let actor,let target)=identity.scope,actor==identity.accountID,actor.uuidValue != nil,target.uuidValue != nil,UUID(uuidString:identity.operation.rawOperationID) != nil,resolvedAtMilliseconds>0,resolvedAtMilliseconds<=UInt64(Int64.max) else { throw DirectRoomOperationValidationError.invalidReceipt }
        if case .opened(let room,let created)=outcome { guard room.uuidValue != nil,created>0,created<=UInt64(Int64.max) else { throw DirectRoomOperationValidationError.invalidReceipt } }
        self.identity=identity;self.fingerprint=fingerprint;self.outcome=outcome;self.resolvedAtMilliseconds=resolvedAtMilliseconds
    }
    public func validates(command:DirectRoomOperationCommand)->Bool { identity==(try? command.identity) && fingerprint==(try? command.fingerprint) }
    private enum CodingKeys:CodingKey { case identity,fingerprint,outcome,resolvedAtMilliseconds }
    public init(from decoder:any Decoder) throws { let c=try decoder.container(keyedBy:CodingKeys.self);try self.init(identity:c.decode(OperationIdentity.self,forKey:.identity),fingerprint:c.decode(OperationFingerprint.self,forKey:.fingerprint),outcome:c.decode(DirectRoomOperationTerminalOutcome.self,forKey:.outcome),resolvedAtMilliseconds:c.decode(UInt64.self,forKey:.resolvedAtMilliseconds)) }
}
/// A durable owner handoff. Its room is still unavailable until the terminal proof is returned.
public struct DirectRoomProcessingProof:Codable,Equatable,Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint) throws {
        _ = try DirectRoomOperationReceipt(identity:identity,fingerprint:fingerprint,outcome:.closed,resolvedAtMilliseconds:1)
        self.identity=identity;self.fingerprint=fingerprint
    }
    public func validates(command:DirectRoomOperationCommand)->Bool { identity==(try? command.identity) && fingerprint==(try? command.fingerprint) }
    private enum CodingKeys:CodingKey { case identity,fingerprint }
    public init(from decoder:any Decoder) throws { let c=try decoder.container(keyedBy:CodingKeys.self);try self.init(identity:c.decode(OperationIdentity.self,forKey:.identity),fingerprint:c.decode(OperationFingerprint.self,forKey:.fingerprint)) }
}
public struct DirectRoomOperationRecoveryRequest:Codable,Equatable,Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let action:OperationRecoveryRequest.Action
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint,action:OperationRecoveryRequest.Action) throws {
        _ = try DirectRoomProcessingProof(identity:identity,fingerprint:fingerprint)
        self.identity=identity;self.fingerprint=fingerprint;self.action=action
    }
    private enum CodingKeys:CodingKey { case identity,fingerprint,action }
    public init(from decoder:any Decoder) throws { let c=try decoder.container(keyedBy:CodingKeys.self);try self.init(identity:c.decode(OperationIdentity.self,forKey:.identity),fingerprint:c.decode(OperationFingerprint.self,forKey:.fingerprint),action:c.decode(OperationRecoveryRequest.Action.self,forKey:.action)) }
}
public enum DirectRoomOperationResult:Codable,Equatable,Sendable { case receipt(DirectRoomOperationReceipt),processing(DirectRoomProcessingProof),deferred(MessageOperationRetryHint),unresolved,fingerprintConflict }
