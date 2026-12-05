import Foundation

public enum AccountPreferenceValidationError:Error,Equatable,Sendable { case invalidCommand,invalidSnapshot,invalidReceipt }
public enum AccountPreferenceValue:Codable,Equatable,Sendable {
    case strangerMessage(StrangerMessagePermission)
    case userAdd(UserAddPermission)
    case readReceipt(allowsDirectReadReceipts:Bool,allowsGroupReadReceipts:Bool)
    case liveActivity(allowsOnlinePresence:Bool,allowsTypingIndicators:Bool)
    public var kind:OperationKind { switch self { case .strangerMessage:.strangerMessagePreference;case .userAdd:.userAddPreference;case .readReceipt:.readReceiptPreference;case .liveActivity:.liveActivityPreference } }
    var fields:[OperationFingerprintField] {
        switch self {
        case .strangerMessage(let permission):[.init("permission",.text(permission.rawValue))]
        case .userAdd(let permission):[.init("permission",.text(permission.rawValue))]
        case .readReceipt(let direct,let group):[.init("allowsDirectReadReceipts",.flag(direct)),.init("allowsGroupReadReceipts",.flag(group))]
        case .liveActivity(let online,let typing):[.init("allowsOnlinePresence",.flag(online)),.init("allowsTypingIndicators",.flag(typing))]
        }
    }
}
public struct AccountPreferenceCommand:Codable,Equatable,Sendable {
    public let identity:OperationIdentity
    public let value:AccountPreferenceValue
    public let expectedRevision:UInt64
    public let firstSubmissionDeadlineMilliseconds:UInt64
    public init(identity:OperationIdentity,value:AccountPreferenceValue,expectedRevision:UInt64,firstSubmissionDeadlineMilliseconds:UInt64) throws {
        guard identity.kind==value.kind,case .account(let owner)=identity.scope,owner==identity.accountID,owner.uuidValue != nil,UUID(uuidString:identity.operation.rawOperationID) != nil,expectedRevision<UInt64(Int64.max),firstSubmissionDeadlineMilliseconds>0,firstSubmissionDeadlineMilliseconds<=UInt64(Int64.max) else { throw AccountPreferenceValidationError.invalidCommand }
        self.identity=identity;self.value=value;self.expectedRevision=expectedRevision;self.firstSubmissionDeadlineMilliseconds=firstSubmissionDeadlineMilliseconds
    }
    public var fingerprint:OperationFingerprint { get throws { try .init(kind:identity.kind,fields:[.init("identity",.text(identity.storageKey)),.init("expectedRevision",.unsigned(expectedRevision)),.init("firstSubmissionDeadline",.unsigned(firstSubmissionDeadlineMilliseconds))]+value.fields) } }
    private enum CodingKeys:CodingKey { case identity,value,expectedRevision,firstSubmissionDeadlineMilliseconds }
    public init(from decoder:any Decoder) throws { let c=try decoder.container(keyedBy:CodingKeys.self);try self.init(identity:c.decode(OperationIdentity.self,forKey:.identity),value:c.decode(AccountPreferenceValue.self,forKey:.value),expectedRevision:c.decode(UInt64.self,forKey:.expectedRevision),firstSubmissionDeadlineMilliseconds:c.decode(UInt64.self,forKey:.firstSubmissionDeadlineMilliseconds)) }
}
public struct AccountPreferenceSnapshot:Codable,Equatable,Sendable {
    public let ownerUserID:UserID
    public let value:AccountPreferenceValue
    public let revision:UInt64
    public init(ownerUserID:UserID,value:AccountPreferenceValue,revision:UInt64) throws { guard ownerUserID.uuidValue != nil,revision<=UInt64(Int64.max) else { throw AccountPreferenceValidationError.invalidSnapshot };self.ownerUserID=ownerUserID;self.value=value;self.revision=revision }
    private enum CodingKeys:CodingKey { case ownerUserID,value,revision }
    public init(from decoder:any Decoder) throws { let c=try decoder.container(keyedBy:CodingKeys.self);try self.init(ownerUserID:c.decode(UserID.self,forKey:.ownerUserID),value:c.decode(AccountPreferenceValue.self,forKey:.value),revision:c.decode(UInt64.self,forKey:.revision)) }
}
public enum AccountPreferenceRejection:Codable,Equatable,Sendable { case firstSubmissionExpired,invalidDeadline,permissionDenied,revisionConflict(currentRevision:UInt64) }
public enum AccountPreferenceTerminalOutcome:Codable,Equatable,Sendable { case applied(value:AccountPreferenceValue,revision:UInt64),rejected(AccountPreferenceRejection),closed }
public struct AccountPreferenceReceipt:Codable,Equatable,Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let outcome:AccountPreferenceTerminalOutcome
    public let resolvedAtMilliseconds:UInt64
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint,outcome:AccountPreferenceTerminalOutcome,resolvedAtMilliseconds:UInt64) throws {
        guard [.strangerMessagePreference,.userAddPreference,.readReceiptPreference,.liveActivityPreference].contains(identity.kind),case .account(let owner)=identity.scope,owner==identity.accountID,owner.uuidValue != nil,UUID(uuidString:identity.operation.rawOperationID) != nil,resolvedAtMilliseconds>0,resolvedAtMilliseconds<=UInt64(Int64.max) else { throw AccountPreferenceValidationError.invalidReceipt }
        switch outcome { case .applied(let value,let revision):guard value.kind==identity.kind,revision>0,revision<=UInt64(Int64.max) else { throw AccountPreferenceValidationError.invalidReceipt };case .rejected(.revisionConflict(let revision)):guard revision<=UInt64(Int64.max) else { throw AccountPreferenceValidationError.invalidReceipt };default:break }
        self.identity=identity;self.fingerprint=fingerprint;self.outcome=outcome;self.resolvedAtMilliseconds=resolvedAtMilliseconds
    }
    public func validates(command:AccountPreferenceCommand)->Bool {
        guard identity==command.identity,fingerprint==(try? command.fingerprint) else { return false }
        switch outcome { case .applied(let value,let revision):return value==command.value && revision==command.expectedRevision+1;case .rejected,.closed:return true }
    }
    private enum CodingKeys:CodingKey { case identity,fingerprint,outcome,resolvedAtMilliseconds }
    public init(from decoder:any Decoder) throws { let c=try decoder.container(keyedBy:CodingKeys.self);try self.init(identity:c.decode(OperationIdentity.self,forKey:.identity),fingerprint:c.decode(OperationFingerprint.self,forKey:.fingerprint),outcome:c.decode(AccountPreferenceTerminalOutcome.self,forKey:.outcome),resolvedAtMilliseconds:c.decode(UInt64.self,forKey:.resolvedAtMilliseconds)) }
}
public struct AccountPreferenceRecoveryRequest:Codable,Equatable,Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let action:OperationRecoveryRequest.Action
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint,action:OperationRecoveryRequest.Action) throws {
        guard [.strangerMessagePreference,.userAddPreference,.readReceiptPreference,.liveActivityPreference].contains(identity.kind),case .account(let owner)=identity.scope,owner==identity.accountID,owner.uuidValue != nil,UUID(uuidString:identity.operation.rawOperationID) != nil else { throw AccountPreferenceValidationError.invalidCommand };self.identity=identity;self.fingerprint=fingerprint;self.action=action
    }
    private enum CodingKeys:CodingKey { case identity,fingerprint,action }
    public init(from decoder:any Decoder) throws { let c=try decoder.container(keyedBy:CodingKeys.self);try self.init(identity:c.decode(OperationIdentity.self,forKey:.identity),fingerprint:c.decode(OperationFingerprint.self,forKey:.fingerprint),action:c.decode(OperationRecoveryRequest.Action.self,forKey:.action)) }
}
public enum AccountPreferenceRecoveryResult:Codable,Equatable,Sendable { case receipt(AccountPreferenceReceipt),deferred(MessageOperationRetryHint),unresolved,fingerprintConflict }
