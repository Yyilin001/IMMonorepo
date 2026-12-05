import Foundation

/// A bound scheduling hint, not evidence of acceptance, rejection, or closure.
public struct MessageOperationRetryHint:Equatable,Codable,Sendable {
    public enum Reason:String,Codable,Sendable { case rateLimited,admissionUnavailable }
    public let identity:OperationIdentity
    public let fingerprint:OperationFingerprint
    public let reason:Reason
    public let retryAfterMilliseconds:UInt64?
    public init(identity:OperationIdentity,fingerprint:OperationFingerprint,reason:Reason,retryAfterMilliseconds:UInt64?) throws {
        guard [.sendMessage,.editMessage,.withdrawMessage,.reaction,.forwardMessage,.directRoom,.relationship,.userBlock,.strangerMessagePreference,.userAddPreference,.readReceiptPreference,.liveActivityPreference,.membership,.moderation,.memberMute,.moderatedMemberRemoval,.groupRoom,.pinnedMessage,.groupAnnouncement,.groupPermission,.groupRole,.groupOwnership,.groupDissolution,.groupInvite,.groupJoinRequest,.groupJoinDecision].contains(identity.kind),
            retryAfterMilliseconds.map({ $0>0 && $0<=86_400_000 }) ?? true else { throw MessageOperationValidationError.invalidReceipt }
        self.identity=identity;self.fingerprint=fingerprint;self.reason=reason;self.retryAfterMilliseconds=retryAfterMilliseconds
    }
    public func validates(identity:OperationIdentity,fingerprint:OperationFingerprint)->Bool { self.identity==identity && self.fingerprint==fingerprint }
    private enum CodingKeys:String,CodingKey { case identity,fingerprint,reason,retryAfterMilliseconds }
    public init(from decoder:any Decoder) throws {
        let v=try decoder.container(keyedBy:CodingKeys.self)
        try self.init(identity:v.decode(OperationIdentity.self,forKey:.identity),fingerprint:v.decode(OperationFingerprint.self,forKey:.fingerprint),reason:v.decode(Reason.self,forKey:.reason),retryAfterMilliseconds:v.decodeIfPresent(UInt64.self,forKey:.retryAfterMilliseconds))
    }
}
