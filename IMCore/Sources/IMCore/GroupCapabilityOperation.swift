import Foundation

public enum GroupCapabilityValidationError: Error, Equatable, Sendable { case invalidIntent, invalidAdmission, invalidReceipt }
public enum GroupCapabilityAdmissionTag: IdentifierTag {}
public typealias GroupCapabilityAdmissionID = Identifier<GroupCapabilityAdmissionTag>
/// Pin uses the observed authoritative room event sequence as a conservative
/// CAS baseline. Unrelated room events can conflict; no intermediate pin change is hidden.
public enum GroupCapabilityAction: Codable, Equatable, Sendable {
    case pin(messageID: MessageID, isPinned: Bool, expectedRoomSequence: UInt64)
    case announcement(body: String, expectedRevision: UInt64)
    case rolePermissions(role: RoomMembershipRole, permissions: Set<GroupPermission>, expectedRevision: UInt64)
    case memberRole(targetUserID: UserID, role: RoomMembershipRole, expectedMembershipRevision: UInt64)
    case transferOwnership(targetUserID: UserID, expectedMembershipRevision: UInt64)
    case dissolve(expectedMembershipRevision: UInt64)
    public var kind: OperationKind {
        switch self { case .pin: .pinnedMessage; case .announcement: .groupAnnouncement; case .rolePermissions: .groupPermission; case .memberRole: .groupRole; case .transferOwnership: .groupOwnership; case .dissolve: .groupDissolution }
    }
    public var observedRevision: UInt64 {
        switch self { case .pin(_,_,let v), .announcement(_,let v), .rolePermissions(_,_,let v), .memberRole(_,_,let v), .transferOwnership(_,let v), .dissolve(let v): v }
    }
}
public struct GroupCapabilityIntent: Codable, Equatable, Sendable {
    public let identity: OperationIdentity
    public let action: GroupCapabilityAction
    public let confirmedUntilMilliseconds: UInt64
    public var roomID: RoomID {
        switch identity.scope { case .room(let room), .message(let room,_): room; default: preconditionFailure("validated room scope") }
    }
    public init(identity: OperationIdentity, action: GroupCapabilityAction, confirmedUntilMilliseconds: UInt64) throws {
        guard identity.kind == action.kind, identity.accountID.uuidValue != nil,
              UUID(uuidString:identity.operation.rawOperationID) != nil,
              confirmedUntilMilliseconds > 0, confirmedUntilMilliseconds <= UInt64(Int64.max),
              action.observedRevision < UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidIntent }
        switch action {
        case .pin(let message,_,_):
            guard case .message(let room,let scopedMessage)=identity.scope,room.uuidValue != nil,message.uuidValue != nil,scopedMessage == message else { throw GroupCapabilityValidationError.invalidIntent }
        case .announcement(let body,let revision):
            guard case .room(let room)=identity.scope,room.uuidValue != nil,(body.isEmpty || !body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty),
                  body.utf8.count <= GroupAnnouncementCommand.maximumUTF8Bytes,revision < UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidIntent }
        case .rolePermissions(let role,_,let revision):
            guard case .room(let room)=identity.scope,room.uuidValue != nil,role != .owner,revision > 0 else { throw GroupCapabilityValidationError.invalidIntent }
        case .memberRole(let target,let role,_):
            guard case .room(let room)=identity.scope,room.uuidValue != nil,target.uuidValue != nil,target != identity.accountID,
                  role != .owner else { throw GroupCapabilityValidationError.invalidIntent }
        case .transferOwnership(let target, let revision):
            guard case .room(let room) = identity.scope, room.uuidValue != nil, target.uuidValue != nil,
                  target != identity.accountID, revision > 0 else { throw GroupCapabilityValidationError.invalidIntent }
        case .dissolve(let revision):
            guard case .room(let room) = identity.scope, room.uuidValue != nil, revision > 0 else { throw GroupCapabilityValidationError.invalidIntent }
        }
        self.identity=identity;self.action=action;self.confirmedUntilMilliseconds=confirmedUntilMilliseconds
    }
    public var fingerprint: OperationFingerprint { get throws {
        var fields: [OperationFingerprintField] = [.init("identity",.text(identity.storageKey)),.init("confirmedUntil",.unsigned(confirmedUntilMilliseconds)),.init("observedRevision",.unsigned(action.observedRevision))]
        switch action {
        case .pin(let id,let value,_): fields += [.init("message",.text(id.rawValue)),.init("isPinned",.flag(value))]
        case .announcement(let body,_): fields += [.init("body",.text(body))]
        case .rolePermissions(let role,let permissions,_): fields += [.init("role",.text(role.rawValue)),.init("permissions",.orderedText(permissions.map(\.rawValue).sorted()))]
        case .memberRole(let target,let role,_): fields += [.init("target",.text(target.rawValue)),.init("role",.text(role.rawValue))]
        case .transferOwnership(let target,_): fields += [.init("target",.text(target.rawValue))]
        case .dissolve: break
        }
        return try .init(kind:identity.kind,fields:fields)
    } }
    private enum CodingKeys: CodingKey { case identity,action,confirmedUntilMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(identity:v.decode(OperationIdentity.self,forKey:.identity),action:v.decode(GroupCapabilityAction.self,forKey:.action),confirmedUntilMilliseconds:v.decode(UInt64.self,forKey:.confirmedUntilMilliseconds))
    }
}
public struct GroupCapabilityAdmission: Codable, Equatable, Sendable {
    public let id: GroupCapabilityAdmissionID
    public let identity: OperationIdentity
    public let intentFingerprint: OperationFingerprint
    public let issuedAtMilliseconds: UInt64
    public let expiresAtMilliseconds: UInt64
    public let targetJoinedRevision: UInt64?
    public init(id:GroupCapabilityAdmissionID,identity:OperationIdentity,intentFingerprint:OperationFingerprint,issuedAtMilliseconds:UInt64,expiresAtMilliseconds:UInt64,targetJoinedRevision:UInt64? = nil) throws {
        guard id.uuidValue != nil,[OperationKind.pinnedMessage,.groupAnnouncement,.groupPermission,.groupRole,.groupOwnership,.groupDissolution].contains(identity.kind),
              issuedAtMilliseconds>0,expiresAtMilliseconds>issuedAtMilliseconds,expiresAtMilliseconds<=UInt64(Int64.max),expiresAtMilliseconds-issuedAtMilliseconds<=120_000 else { throw GroupCapabilityValidationError.invalidAdmission }
        guard ([OperationKind.groupRole, .groupOwnership].contains(identity.kind)) == (targetJoinedRevision != nil),targetJoinedRevision.map({ $0<=UInt64(Int64.max) }) ?? true else { throw GroupCapabilityValidationError.invalidAdmission }
        self.targetJoinedRevision=targetJoinedRevision
        self.id=id;self.identity=identity;self.intentFingerprint=intentFingerprint;self.issuedAtMilliseconds=issuedAtMilliseconds;self.expiresAtMilliseconds=expiresAtMilliseconds
    }
    public func validates(intent:GroupCapabilityIntent)->Bool {
        guard identity==intent.identity,intentFingerprint==(try? intent.fingerprint),expiresAtMilliseconds<=intent.confirmedUntilMilliseconds else { return false }
        if identity.kind == .groupRole || identity.kind == .groupOwnership { return targetJoinedRevision.map { $0<=intent.action.observedRevision } ?? false }
        return targetJoinedRevision==nil
    }
    private enum CodingKeys:CodingKey { case id,identity,intentFingerprint,issuedAtMilliseconds,expiresAtMilliseconds,targetJoinedRevision }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(id:v.decode(GroupCapabilityAdmissionID.self,forKey:.id),identity:v.decode(OperationIdentity.self,forKey:.identity),intentFingerprint:v.decode(OperationFingerprint.self,forKey:.intentFingerprint),issuedAtMilliseconds:v.decode(UInt64.self,forKey:.issuedAtMilliseconds),expiresAtMilliseconds:v.decode(UInt64.self,forKey:.expiresAtMilliseconds),targetJoinedRevision:v.decodeIfPresent(UInt64.self,forKey:.targetJoinedRevision))
    }
}
public struct GroupCapabilityCommand: Codable, Equatable, Sendable {
    public let intent: GroupCapabilityIntent
    public let admission: GroupCapabilityAdmission
    public var identity:OperationIdentity { intent.identity }
    public init(intent:GroupCapabilityIntent,admission:GroupCapabilityAdmission) throws {
        guard admission.validates(intent:intent) else { throw GroupCapabilityValidationError.invalidAdmission };self.intent=intent;self.admission=admission
    }
    public var fingerprint:OperationFingerprint { get throws {
        try .init(kind:identity.kind,fields:[.init("intent",.bytes(intent.fingerprint.digest)),.init("admission",.text(admission.id.rawValue)),.init("issued",.unsigned(admission.issuedAtMilliseconds)),.init("expires",.unsigned(admission.expiresAtMilliseconds)),.init("targetJoinedRevision",admission.targetJoinedRevision.map(OperationFingerprintField.Value.unsigned) ?? .absent)])
    } }
    private enum CodingKeys:CodingKey { case intent,admission }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self);try self.init(intent:v.decode(GroupCapabilityIntent.self,forKey:.intent),admission:v.decode(GroupCapabilityAdmission.self,forKey:.admission))
    }
}
public enum GroupCapabilityRejection: Codable, Equatable, Sendable {
    case invalidAdmission,admissionExpired,permissionDenied,roomNotFound,roomDissolved,notGroupRoom,messageNotFound,messageWithdrawn,targetNotMember,targetChanged
    case revisionChanged(currentRevision:UInt64)
}
public enum GroupCapabilityAdmissionUnavailable: Codable, Equatable, Sendable {
    case confirmationExpired,invalidConfirmationDeadline
    case current(GroupCapabilityRejection)
}
public enum GroupCapabilityAdmissionResult: Codable, Equatable, Sendable {
    case admitted(GroupCapabilityAdmission),currentUnavailable(GroupCapabilityAdmissionUnavailable),fingerprintConflict
}
public enum GroupCapabilityValue: Codable, Equatable, Sendable {
    case pinned(messageID:MessageID,isPinned:Bool,roomSequence:UInt64)
    case announcement(body:String,revision:UInt64,roomSequence:UInt64)
    case rolePermissions(role:RoomMembershipRole,permissions:Set<GroupPermission>,revision:UInt64,roomSequence:UInt64)
    case memberRole(targetUserID:UserID,role:RoomMembershipRole,membershipRevision:UInt64,roomSequence:UInt64)
    case ownershipTransferred(previousOwnerUserID: UserID, ownerUserID: UserID, membershipRevision: UInt64, roomSequence: UInt64)
    case dissolved(membershipRevision: UInt64, roomSequence: UInt64)
    public var kind:OperationKind { switch self { case .pinned:.pinnedMessage;case .announcement:.groupAnnouncement;case .rolePermissions:.groupPermission;case .memberRole:.groupRole;case .ownershipTransferred:.groupOwnership;case .dissolved:.groupDissolution } }
    public var roomSequence:UInt64 { switch self { case .pinned(_,_,let value),.announcement(_,_,let value),.rolePermissions(_,_,_,let value),.memberRole(_,_,_,let value),.ownershipTransferred(_,_,_,let value),.dissolved(_,let value):value } }
}
public enum GroupCapabilityTerminalOutcome: Codable, Equatable, Sendable { case applied(GroupCapabilityValue),alreadySatisfied(GroupCapabilityValue),rejected(GroupCapabilityRejection),closed }
public struct GroupCapabilityReceipt: Codable, Equatable, Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let outcome:GroupCapabilityTerminalOutcome
    public let resolvedAtMilliseconds:UInt64
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint,outcome:GroupCapabilityTerminalOutcome,resolvedAtMilliseconds:UInt64) throws {
        guard [OperationKind.pinnedMessage,.groupAnnouncement,.groupPermission,.groupRole,.groupOwnership,.groupDissolution].contains(identity.kind),resolvedAtMilliseconds>0,resolvedAtMilliseconds<=UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidReceipt }
        if case .applied(let value)=outcome { guard value.roomSequence>0 else { throw GroupCapabilityValidationError.invalidReceipt } }
        switch outcome {
        case .applied(let value),.alreadySatisfied(let value):
            guard value.kind==identity.kind else { throw GroupCapabilityValidationError.invalidReceipt }
            switch value {
            case .pinned(let message,_,let sequence):
                guard case .message(_,let scopedMessage)=identity.scope,message==scopedMessage,sequence<=UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidReceipt }
            case .announcement(let body,let revision,let sequence):
                guard (body.isEmpty || !body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty),body.utf8.count<=GroupAnnouncementCommand.maximumUTF8Bytes,
                    revision>0,revision<=UInt64(Int64.max),sequence<=UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidReceipt }
            case .rolePermissions(let role,_,let revision,let sequence):
                guard role != .owner,revision>0,revision<=UInt64(Int64.max),sequence<=UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidReceipt }
            case .ownershipTransferred(let previous,let owner,let revision,let sequence):
                guard previous == identity.accountID, owner.uuidValue != nil, owner != previous, revision > 0, revision <= UInt64(Int64.max), sequence > 0, sequence <= UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidReceipt }
            case .dissolved(let revision,let sequence):
                guard revision > 0, revision <= UInt64(Int64.max), sequence > 0, sequence <= UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidReceipt }
            case .memberRole(let target,let role,let revision,let sequence):
                guard target.uuidValue != nil,target != identity.accountID,role != .owner,revision<=UInt64(Int64.max),sequence<=UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidReceipt }
            }
        case .rejected(.revisionChanged(let revision)): guard revision<=UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidReceipt }
        default:break
        }
        self.identity=identity;self.fingerprint=fingerprint;self.outcome=outcome;self.resolvedAtMilliseconds=resolvedAtMilliseconds
    }
    public func validates(command:GroupCapabilityCommand)->Bool {
        guard identity==command.identity,fingerprint==(try? command.fingerprint) else { return false }
        let value:GroupCapabilityValue,applied:Bool
        switch outcome { case .applied(let v):value=v;applied=true;case .alreadySatisfied(let v):value=v;applied=false;default:return true }
        switch (command.intent.action,value) {
        case (.pin(let message,let desired,let expected),.pinned(let result,let actual,let sequence)):
            return result==message && desired==actual && sequence==(applied ? expected+1:expected)
        case (.announcement(let body,let expected),.announcement(let actual,let revision,let sequence)):
            return body==actual && revision==(applied ? expected+1:expected) && sequence>0
        case (.rolePermissions(let role,let permissions,let expected),.rolePermissions(let actualRole,let actualPermissions,let revision,let sequence)):
            return role==actualRole && permissions==actualPermissions && revision==(applied ? expected+1:expected) && sequence>0
        case (.memberRole(let target,let role,let expected),.memberRole(let actualTarget,let actualRole,let revision,_)):
            return target==actualTarget && role==actualRole && revision==(applied ? expected+1:expected)
        case (.transferOwnership(let target,let expected),.ownershipTransferred(let previous,let owner,let revision,_)):
            return applied && previous == identity.accountID && target == owner && revision == expected + 1
        case (.dissolve(let expected),.dissolved(let revision,_)):
            return applied && revision == expected + 1
        default:return false
        }
    }
    private enum CodingKeys:CodingKey { case identity,fingerprint,outcome,resolvedAtMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self);try self.init(identity:v.decode(OperationIdentity.self,forKey:.identity),fingerprint:v.decode(OperationFingerprint.self,forKey:.fingerprint),outcome:v.decode(GroupCapabilityTerminalOutcome.self,forKey:.outcome),resolvedAtMilliseconds:v.decode(UInt64.self,forKey:.resolvedAtMilliseconds))
    }
}
public struct GroupCapabilityRecoveryRequest: Codable, Equatable, Sendable {
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let action:OperationRecoveryRequest.Action
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint,action:OperationRecoveryRequest.Action) throws {
        guard [OperationKind.pinnedMessage,.groupAnnouncement,.groupPermission,.groupRole,.groupOwnership,.groupDissolution].contains(identity.kind),identity.accountID.uuidValue != nil,UUID(uuidString:identity.operation.rawOperationID) != nil else { throw GroupCapabilityValidationError.invalidIntent }
        self.identity=identity;self.fingerprint=fingerprint;self.action=action
    }
    private enum CodingKeys:CodingKey { case identity,fingerprint,action }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self);try self.init(identity:v.decode(OperationIdentity.self,forKey:.identity),fingerprint:v.decode(OperationFingerprint.self,forKey:.fingerprint),action:v.decode(OperationRecoveryRequest.Action.self,forKey:.action))
    }
}
public enum GroupCapabilityRecoveryResult: Codable, Equatable, Sendable { case receipt(GroupCapabilityReceipt),deferred(MessageOperationRetryHint),unresolved,fingerprintConflict }
public struct PinnedMessageBaseline: Codable, Equatable, Sendable {
    public let roomID:RoomID;public let messageID:MessageID;public let isPinned:Bool;public let roomSequence:UInt64
    public init(roomID:RoomID,messageID:MessageID,isPinned:Bool,roomSequence:UInt64) throws {
        guard roomID.uuidValue != nil,messageID.uuidValue != nil,roomSequence<=UInt64(Int64.max) else { throw GroupCapabilityValidationError.invalidIntent }
        self.roomID=roomID;self.messageID=messageID;self.isPinned=isPinned;self.roomSequence=roomSequence
    }
}
