import Foundation
import IMCore

public enum ActorDirectMessageDeniedReasonWire: String, Codable, Equatable, Sendable {
    case generic
    case systemAccountReadOnly = "system_account_read_only"
}

public struct ActorAcceptedMessageWire: Codable, Equatable, Sendable {
    public let messageID: MessageID
    public let roomID: RoomID
    public let roomSequence: UInt64
    public let timelineSequence: UInt64
    public let senderUserID: UserID
    public let clientMessageID: ClientMessageID
    public let text: String
    public let media: [MediaReference]
    public let mediaPresentations: [MediaPresentation]
    public let mentions: [ActorMentionTargetWire]
    public let entities: [MessageEntity]
    public let replyTo: MessageReplyReference?
    public let groupCapacityClass: GroupCapacityClass?
    public let sourceEventID: EventID?
    public let acceptedMembershipRevision: UInt64?
    public let directRecipientUserID: UserID?
    public let projectionCreatedAtUnixMilliseconds: Int64?
    public let createdAt: Date

    public init(messageID: MessageID, roomID: RoomID, roomSequence: UInt64, timelineSequence: UInt64, senderUserID: UserID, clientMessageID: ClientMessageID, text: String, media: [MediaReference], mediaPresentations: [MediaPresentation], mentions: [ActorMentionTargetWire], entities: [MessageEntity], replyTo: MessageReplyReference?, groupCapacityClass: GroupCapacityClass?, sourceEventID: EventID?, acceptedMembershipRevision: UInt64?, directRecipientUserID: UserID?, projectionCreatedAtUnixMilliseconds: Int64?, createdAt: Date) {
        self.messageID = messageID
        self.roomID = roomID
        self.roomSequence = roomSequence
        self.timelineSequence = timelineSequence
        self.senderUserID = senderUserID
        self.clientMessageID = clientMessageID
        self.text = text
        self.media = media
        self.mediaPresentations = mediaPresentations
        self.mentions = mentions
        self.entities = entities
        self.replyTo = replyTo
        self.groupCapacityClass = groupCapacityClass
        self.sourceEventID = sourceEventID
        self.acceptedMembershipRevision = acceptedMembershipRevision
        self.directRecipientUserID = directRecipientUserID
        self.projectionCreatedAtUnixMilliseconds = projectionCreatedAtUnixMilliseconds
        self.createdAt = createdAt
    }
}

public struct ActorMessageAcceptanceReceiptWire: Codable, Equatable, Sendable {
    public let messageID: MessageID
    public let roomID: RoomID
    public let roomSequence: UInt64
    public let timelineSequence: UInt64
    public let senderUserID: UserID
    public let clientMessageID: ClientMessageID
    public let groupCapacityClass: GroupCapacityClass?
    public let sourceEventID: EventID?
    public let acceptedMembershipRevision: UInt64?
    public let directRecipientUserID: UserID?
    public let createdAt: Date

    public init(messageID: MessageID, roomID: RoomID, roomSequence: UInt64, timelineSequence: UInt64, senderUserID: UserID, clientMessageID: ClientMessageID, groupCapacityClass: GroupCapacityClass?, sourceEventID: EventID?, acceptedMembershipRevision: UInt64?, directRecipientUserID: UserID?, createdAt: Date) {
        self.messageID = messageID
        self.roomID = roomID
        self.roomSequence = roomSequence
        self.timelineSequence = timelineSequence
        self.senderUserID = senderUserID
        self.clientMessageID = clientMessageID
        self.groupCapacityClass = groupCapacityClass
        self.sourceEventID = sourceEventID
        self.acceptedMembershipRevision = acceptedMembershipRevision
        self.directRecipientUserID = directRecipientUserID
        self.createdAt = createdAt
    }
}

public struct ActorDirectMessageDeniedWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let sourceEventID: EventID
    public let timelineSequence: UInt64
    public let createdAt: Date
    public let reason: ActorDirectMessageDeniedReasonWire

    public init(roomID: RoomID, sourceEventID: EventID, timelineSequence: UInt64, createdAt: Date, reason: ActorDirectMessageDeniedReasonWire) {
        self.roomID = roomID
        self.sourceEventID = sourceEventID
        self.timelineSequence = timelineSequence
        self.createdAt = createdAt
        self.reason = reason
    }
}

public struct ActorMessageEditWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let messageID: MessageID
    public let text: String
    public let messageRevision: UInt64
    public let roomSequence: UInt64
    public let eventID: EventID
    public let createdAt: Date

    public init(roomID: RoomID, messageID: MessageID, text: String, messageRevision: UInt64, roomSequence: UInt64, eventID: EventID, createdAt: Date) {
        self.roomID = roomID
        self.messageID = messageID
        self.text = text
        self.messageRevision = messageRevision
        self.roomSequence = roomSequence
        self.eventID = eventID
        self.createdAt = createdAt
    }
}

public struct ActorMessageWithdrawalWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let messageID: MessageID
    public let messageRevision: UInt64
    public let roomSequence: UInt64
    public let eventID: EventID
    public let createdAt: Date

    public init(roomID: RoomID, messageID: MessageID, messageRevision: UInt64, roomSequence: UInt64, eventID: EventID, createdAt: Date) {
        self.roomID = roomID
        self.messageID = messageID
        self.messageRevision = messageRevision
        self.roomSequence = roomSequence
        self.eventID = eventID
        self.createdAt = createdAt
    }
}

public struct ActorMessageReactionChangeWire: Codable, Equatable, Sendable {
    public let roomID: RoomID
    public let messageID: MessageID
    public let actorUserID: UserID
    public let reaction: String
    public let action: MessageReactionAction
    public let roomSequence: UInt64
    public let eventID: EventID
    public let createdAt: Date

    public init(roomID: RoomID, messageID: MessageID, actorUserID: UserID, reaction: String, action: MessageReactionAction, roomSequence: UInt64, eventID: EventID, createdAt: Date) {
        self.roomID = roomID
        self.messageID = messageID
        self.actorUserID = actorUserID
        self.reaction = reaction
        self.action = action
        self.roomSequence = roomSequence
        self.eventID = eventID
        self.createdAt = createdAt
    }
}

public enum ActorSendMessageResultWire: Codable, Equatable, Sendable {
    case accepted(ActorAcceptedMessageWire)
    case idempotent(ActorMessageAcceptanceReceiptWire)
    case idempotencyConflict
    case rateLimited(retryAfterSeconds: Int)
    case unavailable(ActorAdmissionUnavailableWire)
    case denied(ActorDirectMessageDeniedWire)
}







/// 结果判别项与命令类型集合对应，同时保留业务字段。
public enum RoomMessagingResult: Codable, Equatable, Sendable {
    // Internal granted batch outcome; no unbound command envelope exposes it.
    case send(ActorSendMessageResultWire)
    case failure(ActorMessagingErrorWire)
    case mutation(MessageMutationRecoveryResult)
    case sendOperation(MessageSendOperationRecoveryResult)
}
