import Foundation
import IMCore

/// 独立的发送后房间审计写入器所用的服务器主体输入。
/// 它不是公开的网关命令；审计时钟由执行器提供。
public struct ActorSpecialAccountMessageWire: Codable, Equatable, Sendable {
    public let stableAccountKey: String
    public let servicePrincipal: String
    public let operatorID: String?
    public let operationID: ClientMessageID
    public let requestFingerprint: String
    public let firstSubmissionDeadlineMilliseconds: UInt64
    public let customerUserID: UserID
    public let text: String
    public let media: [MediaReference]
    public let mentions: [ActorMentionTargetWire]
    public let entities: [MessageEntity]
    public let replyTo: MessageReplyReference?

    public init(stableAccountKey: String, servicePrincipal: String, operatorID: String?,
                operationID: ClientMessageID, requestFingerprint: String, firstSubmissionDeadlineMilliseconds: UInt64, customerUserID: UserID,
                text: String, media: [MediaReference], mentions: [ActorMentionTargetWire],
                entities: [MessageEntity], replyTo: MessageReplyReference?) {
        self.stableAccountKey = stableAccountKey
        self.servicePrincipal = servicePrincipal
        self.operatorID = operatorID
        self.operationID = operationID
        self.requestFingerprint = requestFingerprint
        self.firstSubmissionDeadlineMilliseconds = firstSubmissionDeadlineMilliseconds
        self.customerUserID = customerUserID
        self.text = text
        self.media = media
        self.mentions = mentions
        self.entities = entities
        self.replyTo = replyTo
    }
}

public struct ActorResolvedSpecialAccountWire: Codable, Equatable, Sendable {
    public let userID: UserID
    public let stableKey: String
    public let kind: AccountKind

    public init(userID: UserID, stableKey: String, kind: AccountKind) {
        self.userID = userID
        self.stableKey = stableKey
        self.kind = kind
    }
}

/// 审计写入器接收确切的已接受结果；线路上新生成的时间戳不具权威性。
public struct ActorSpecialAccountAuditWire: Codable, Equatable, Sendable {
    public let request: ActorSpecialAccountMessageWire
    public let account: ActorResolvedSpecialAccountWire
    public let roomID: RoomID
    public let outcome: ActorSendMessageResultWire

    public init(request: ActorSpecialAccountMessageWire,
                account: ActorResolvedSpecialAccountWire, roomID: RoomID,
                outcome: ActorSendMessageResultWire) {
        self.request = request
        self.account = account
        self.roomID = roomID
        self.outcome = outcome
    }

    public var actorUserID: UserID { account.userID }
    public var operationID: ClientMessageID { request.operationID }
    public var retryPolicy: RoomReplayPolicy { .durableIdempotent }
}

public enum ActorSpecialAccountAuditResultWire: Codable, Equatable, Sendable {
    case recorded
    case failure(ActorSpecialAccountFailureWire)
}

public enum ActorSpecialAccountFailureWire: String, Codable, Equatable, Sendable {
    case invalidRequest, accountUnavailable, deliveryDenied, idempotencyConflict
    case unavailable, corruptPersistenceState
}
