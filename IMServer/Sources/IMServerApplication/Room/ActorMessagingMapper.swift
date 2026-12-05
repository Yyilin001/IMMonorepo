import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

/// 在调用带前置条件的领域构造器前执行结构检查。
public enum ActorMessagingMappingError: Error, Equatable, Sendable {
    case invalidSequence
    case invalidMembershipRevision
    case invalidMediaPresentationIdentity
    case invalidDate
    case noncanonicalReaction
    case invalidRetryDelay
}

private func checkSequence(_ value: UInt64) throws {
    guard value > 0, value <= UInt64(Int64.max) else { throw ActorMessagingMappingError.invalidSequence }
}

private func checkDate(_ value: Date) throws {
    guard value.timeIntervalSince1970.isFinite else { throw ActorMessagingMappingError.invalidDate }
}

private func checkRevision(_ value: UInt64?) throws {
    guard value.map({ $0 <= UInt64(Int64.max) }) ?? true else {
        throw ActorMessagingMappingError.invalidMembershipRevision
    }
}

private func checkPresentations(_ media: [MediaReference], _ presentations: [MediaPresentation]) throws {
    guard media.map(\.mediaID) == presentations.map(\.mediaID) else {
        throw ActorMessagingMappingError.invalidMediaPresentationIdentity
    }
    for presentation in presentations {
        _ = try MediaPresentation(mediaID: presentation.mediaID, kind: presentation.kind,
                                    contentType: presentation.contentType, byteCount: presentation.byteCount, resourceDescriptor: presentation.resourceDescriptor)
    }
}

private func checkReaction(_ value: String) throws {
    guard value.utf8.elementsEqual(value.precomposedStringWithCanonicalMapping.utf8),
          !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          value.utf8.count <= MessageReactionLimits.maximumReactionBytes,
          value.unicodeScalars.allSatisfy({
              !CharacterSet.whitespacesAndNewlines.contains($0)
                  && !CharacterSet.controlCharacters.contains($0)
          })
    else { throw ActorMessagingMappingError.noncanonicalReaction }
}

public extension ActorMentionTargetWire {
    init(_ value: MentionTarget) {
        switch value {
        case .user(let id): self = .user(id)
        case .everyone: self = .everyone
        }
    }

    func toDomain() -> MentionTarget {
        switch self {
        case .user(let id): .user(id)
        case .everyone: .everyone
        }
    }
}







public extension ActorAcceptedMessageWire {
    init(_ value: AcceptedMessage) {
        self.init(messageID: value.messageID, roomID: value.roomID, roomSequence: value.roomSequence,
                  timelineSequence: value.timelineSequence, senderUserID: value.senderUserID,
                  clientMessageID: value.clientMessageID, text: value.text, media: value.media,
                  mediaPresentations: value.mediaPresentations,
                  mentions: value.mentions.map(ActorMentionTargetWire.init), entities: value.entities,
                  replyTo: value.replyTo, groupCapacityClass: value.groupCapacityClass,
                  sourceEventID: value.sourceEventID,
                  acceptedMembershipRevision: value.acceptedMembershipRevision,
                  directRecipientUserID: value.directRecipientUserID,
                  projectionCreatedAtUnixMilliseconds: value.projectionCreatedAtUnixMilliseconds,
                  createdAt: value.createdAt)
    }

    func toDomain() throws -> AcceptedMessage {
        try checkSequence(roomSequence)
        try checkSequence(timelineSequence)
        try checkRevision(acceptedMembershipRevision)
        try checkDate(createdAt)
        try checkPresentations(media, mediaPresentations)
        try RichMessageContent.validate(text: text, entities: entities)
        return .init(messageID: messageID, roomID: roomID, roomSequence: roomSequence,
                     timelineSequence: timelineSequence, senderUserID: senderUserID,
                     clientMessageID: clientMessageID, text: text, media: media,
                     mediaPresentations: mediaPresentations, mentions: mentions.map { $0.toDomain() },
                     entities: entities, replyTo: replyTo, groupCapacityClass: groupCapacityClass,
                     sourceEventID: sourceEventID,
                     acceptedMembershipRevision: acceptedMembershipRevision,
                     directRecipientUserID: directRecipientUserID,
                     projectionCreatedAtUnixMilliseconds: projectionCreatedAtUnixMilliseconds,
                     createdAt: createdAt)
    }
}

public extension ActorMessageAcceptanceReceiptWire {
    init(_ value: MessageAcceptanceReceipt) {
        self.init(messageID: value.messageID, roomID: value.roomID, roomSequence: value.roomSequence,
                  timelineSequence: value.timelineSequence, senderUserID: value.senderUserID,
                  clientMessageID: value.clientMessageID, groupCapacityClass: value.groupCapacityClass,
                  sourceEventID: value.sourceEventID,
                  acceptedMembershipRevision: value.acceptedMembershipRevision,
                  directRecipientUserID: value.directRecipientUserID, createdAt: value.createdAt)
    }

    func toDomain() throws -> MessageAcceptanceReceipt {
        try checkSequence(roomSequence)
        try checkSequence(timelineSequence)
        try checkRevision(acceptedMembershipRevision)
        try checkDate(createdAt)
        return .init(messageID: messageID, roomID: roomID, roomSequence: roomSequence,
                     timelineSequence: timelineSequence, senderUserID: senderUserID,
                     clientMessageID: clientMessageID, groupCapacityClass: groupCapacityClass,
                     sourceEventID: sourceEventID,
                     acceptedMembershipRevision: acceptedMembershipRevision,
                     directRecipientUserID: directRecipientUserID, createdAt: createdAt)
    }
}

public extension ActorDirectMessageDeniedWire {
    init(_ value: DirectMessageDenied) {
        self.init(roomID: value.roomID, sourceEventID: value.sourceEventID,
                  timelineSequence: value.timelineSequence, createdAt: value.createdAt,
                  reason: value.reason == .generic ? .generic : .systemAccountReadOnly)
    }

    func toDomain() throws -> DirectMessageDenied {
        try checkSequence(timelineSequence)
        try checkDate(createdAt)
        return .init(roomID: roomID, sourceEventID: sourceEventID,
                     timelineSequence: timelineSequence, createdAt: createdAt,
                     reason: reason == .generic ? .generic : .systemAccountReadOnly)
    }
}

public extension ActorMessageEditWire {
    init(_ value: MessageEdit) {
        self.init(roomID: value.roomID, messageID: value.messageID, text: value.text,
                  messageRevision: value.messageRevision, roomSequence: value.roomSequence,
                  eventID: value.eventID, createdAt: value.createdAt)
    }

    func toDomain() throws -> MessageEdit {
        try checkDate(createdAt)
        return try .init(roomID: roomID, messageID: messageID, text: text,
                         messageRevision: messageRevision, roomSequence: roomSequence,
                         eventID: eventID, createdAt: createdAt)
    }
}

public extension ActorMessageWithdrawalWire {
    init(_ value: MessageWithdrawal) {
        self.init(roomID: value.roomID, messageID: value.messageID,
                  messageRevision: value.messageRevision, roomSequence: value.roomSequence,
                  eventID: value.eventID, createdAt: value.createdAt)
    }

    func toDomain() throws -> MessageWithdrawal {
        try checkDate(createdAt)
        return try .init(roomID: roomID, messageID: messageID,
                         messageRevision: messageRevision, roomSequence: roomSequence,
                         eventID: eventID, createdAt: createdAt)
    }
}

public extension ActorMessageReactionChangeWire {
    init(_ value: MessageReactionChange) {
        self.init(roomID: value.roomID, messageID: value.messageID,
                  actorUserID: value.actorUserID, reaction: value.reaction, action: value.action,
                  roomSequence: value.roomSequence, eventID: value.eventID, createdAt: value.createdAt)
    }

    func toDomain() throws -> MessageReactionChange {
        try checkDate(createdAt)
        try checkReaction(reaction)
        return try .init(roomID: roomID, messageID: messageID, actorUserID: actorUserID,
                         reaction: reaction, action: action, roomSequence: roomSequence,
                         eventID: eventID, createdAt: createdAt)
    }
}
