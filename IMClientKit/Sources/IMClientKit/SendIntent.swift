import Foundation
import IMCore

/// Frozen at the send action. Editing a composer never mutates this snapshot.
public struct SendIntent: Equatable, Sendable {
    public enum Stage: String, Sendable { case preparing, handedOff, cancelled }
    public let id: UUID
    public let roomID: RoomID
    public let clientMessageID: ClientMessageID
    public let text: String
    public let mentions: [MentionTarget]
    public let entities: [MessageEntity]
    public let replyTo: MessageReplyReference?
    public let attachmentJobIDs: [UUID]
    public let stage: Stage

    public init(id: UUID, roomID: RoomID, clientMessageID: ClientMessageID, text: String, mentions: [MentionTarget] = [], entities: [MessageEntity] = [], replyTo: MessageReplyReference? = nil, attachmentJobIDs: [UUID], stage: Stage = .preparing) throws {
        guard !text.isEmpty || !attachmentJobIDs.isEmpty,
              text.utf8.count <= MessageCommandLimits.standard.maxUTF8Bytes,
              attachmentJobIDs.count <= MessageCommandLimits.maxMediaAttachments,
              Set(attachmentJobIDs).count == attachmentJobIDs.count,
              mentions.count <= MessageCommandLimits.maxMentions,
              Set(mentions).count == mentions.count else { throw ClientCommandError.invalidText }
        try RichMessageContent.validate(text: text, entities: entities)
        self.id = id; self.roomID = roomID; self.clientMessageID = clientMessageID
        self.text = text; self.mentions = mentions; self.entities = entities
        self.replyTo = replyTo; self.attachmentJobIDs = attachmentJobIDs; self.stage = stage
    }
}

public enum ResourceJournalError: Error, Equatable, Sendable {
    case conflict, invalidRecord, dependencyNotReady, bindingExpired, alreadyHandedOff, capacityExceeded
}

public struct SubmittedSendIntent: Identifiable, Equatable, Sendable {
    public enum Status: Equatable, Sendable { case pending, waitingForNetwork, waitingForAuthentication, acceptedAwaitingProjection, confirmingOutcome, needsAttention, expiredUnsubmitted, closed, rejected }
    public let id: UUID
    public let createdAt: Date
    public let text: String
    public let status: Status
}
