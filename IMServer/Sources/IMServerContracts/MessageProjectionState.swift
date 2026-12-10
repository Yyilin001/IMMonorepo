import Crypto
import Foundation
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

/// 适用于房间折叠状态与编辑替换的不可变、自包含消息值。
///
/// 持久化与线协议统一使用确定性二进制 `IMRoomEventPayload`（`.messageAccepted` 分支），
/// 使 `im.message_projection_states.payload` 与 `im.room_events.payload` 共享完全相同的字节布局。
package struct MessageProjectionState: Equatable, Sendable {
    package static let payloadSchemaVersion: Int16 = 1

    package let messageID: MessageID
    package let roomID: RoomID
    package let acceptedRoomSequence: UInt64
    package let timelineSequence: UInt64
    package let senderUserID: UserID
    package let acceptedAtUnixMilliseconds: Int64
    package let messageRevision: UInt64
    package let text: String
    package let mediaIDs: [MediaID]
    package let mediaPresentations: [MediaPresentation]
    package let mentionUserIDs: [UserID]
    package let mentionsEveryone: Bool
    package let entities: [MessageEntity]
    package let replyToMessageID: MessageID?
    package let forwardedFromMessageID: MessageID?
    package let forwardedFromUserID: UserID?
    package let isWithdrawn: Bool

    package init(
        accepted message: AcceptedMessage,
        forwardedFromMessageID: MessageID?,
        forwardedFromUserID: UserID?
    ) throws {
        let signedMilliseconds = try messageProjectionMilliseconds(message)
        guard (forwardedFromMessageID == nil) == (forwardedFromUserID == nil)
        else { throw MessageProjectionStateError.invalidPayload }
        try self.init(
            messageID: message.messageID,
            roomID: message.roomID,
            acceptedRoomSequence: message.roomSequence,
            timelineSequence: message.timelineSequence,
            senderUserID: message.senderUserID,
            acceptedAtUnixMilliseconds: signedMilliseconds,
            messageRevision: 1,
            text: message.text,
            mediaIDs: message.media.map(\.mediaID),
            mediaPresentations: message.mediaPresentations,
            mentionUserIDs: message.mentions.compactMap { target in
                guard case .user(let userID) = target else { return nil }
                return userID
            },
            mentionsEveryone: message.mentions.contains(.everyone),
            entities: message.entities,
            replyToMessageID: message.replyTo?.messageID,
            forwardedFromMessageID: forwardedFromMessageID,
            forwardedFromUserID: forwardedFromUserID,
            isWithdrawn: false
        )
    }

    package func applyingEdit(
        revision: UInt64,
        text: String,
        entities: [MessageEntity]
    ) throws -> Self {
        guard !isWithdrawn,
              messageRevision < UInt64(Int64.max),
              revision == messageRevision + 1
        else { throw MessageProjectionStateError.invalidTransition }
        return try .init(
            messageID: messageID,
            roomID: roomID,
            acceptedRoomSequence: acceptedRoomSequence,
            timelineSequence: timelineSequence,
            senderUserID: senderUserID,
            acceptedAtUnixMilliseconds: acceptedAtUnixMilliseconds,
            messageRevision: revision,
            text: text,
            mediaIDs: mediaIDs,
            mediaPresentations: mediaPresentations,
            mentionUserIDs: mentionUserIDs,
            mentionsEveryone: mentionsEveryone,
            entities: entities,
            replyToMessageID: replyToMessageID,
            forwardedFromMessageID: forwardedFromMessageID,
            forwardedFromUserID: forwardedFromUserID,
            isWithdrawn: false
        )
    }

    package func applyingRemoval(revision: UInt64) throws -> Self {
        guard !isWithdrawn,
              messageRevision < UInt64(Int64.max),
              revision == messageRevision + 1
        else { throw MessageProjectionStateError.invalidTransition }
        return try .init(
            messageID: messageID,
            roomID: roomID,
            acceptedRoomSequence: acceptedRoomSequence,
            timelineSequence: timelineSequence,
            senderUserID: senderUserID,
            acceptedAtUnixMilliseconds: acceptedAtUnixMilliseconds,
            messageRevision: revision,
            text: "[removed]",
            mediaIDs: [],
            mediaPresentations: [],
            mentionUserIDs: [],
            mentionsEveryone: false,
            entities: [],
            replyToMessageID: nil,
            forwardedFromMessageID: nil,
            forwardedFromUserID: nil,
            isWithdrawn: true
        )
    }

    package func restoringActiveRevision(
        _ revision: UInt64,
        text: String,
        entities: [MessageEntity]
    ) throws -> Self {
        guard !isWithdrawn, revision >= messageRevision else {
            throw MessageProjectionStateError.invalidTransition
        }
        return try .init(
            messageID: messageID,
            roomID: roomID,
            acceptedRoomSequence: acceptedRoomSequence,
            timelineSequence: timelineSequence,
            senderUserID: senderUserID,
            acceptedAtUnixMilliseconds: acceptedAtUnixMilliseconds,
            messageRevision: revision,
            text: text,
            mediaIDs: mediaIDs,
            mediaPresentations: mediaPresentations,
            mentionUserIDs: mentionUserIDs,
            mentionsEveryone: mentionsEveryone,
            entities: entities,
            replyToMessageID: replyToMessageID,
            forwardedFromMessageID: forwardedFromMessageID,
            forwardedFromUserID: forwardedFromUserID,
            isWithdrawn: false
        )
    }

    package func toAcceptedWirePayload() throws -> IMRoomMessageAcceptedPayload {
        var wire = IMRoomMessageAcceptedPayload()
        do {
            wire.roomID = try roomID.requireWireBytes()
            wire.messageID = try messageID.requireWireBytes()
            wire.roomSequence = acceptedRoomSequence
            wire.timelineSequence = timelineSequence
            wire.messageRevision = messageRevision
            wire.senderUserID = try senderUserID.requireWireBytes()
            wire.text = text
            wire.mediaIds = try mediaIDs.map { try $0.requireWireBytes() }
            wire.mediaPresentations = try mediaPresentations.map { presentation in
                guard presentation.resourceDescriptor != nil else {
                    throw MessageProjectionStateError.invalidPayload
                }
                return try RealtimeWirePrimitivesCodec.encode(mediaPresentation: presentation)
            }
            wire.mentionUserIds = try mentionUserIDs.map { try $0.requireWireBytes() }
            wire.mentionsEveryone = mentionsEveryone
            wire.entities = try entities.map(RealtimeWirePrimitivesCodec.encode(entity:))
            if !isWithdrawn {
                if let reply = replyToMessageID { wire.replyToMessageID = try reply.requireWireBytes() }
                if let fwdMsg = forwardedFromMessageID { wire.forwardedFromMessageID = try fwdMsg.requireWireBytes() }
                if let fwdUser = forwardedFromUserID { wire.forwardedFromUserID = try fwdUser.requireWireBytes() }
            }
            wire.serverCreatedAtMs = acceptedAtUnixMilliseconds
            wire.isWithdrawn = isWithdrawn
            return wire
        } catch {
            throw MessageProjectionStateError.invalidPayload
        }
    }

    package func toRoomEventPayload() throws -> IMRoomEventPayload {
        var envelope = IMRoomEventPayload()
        envelope.messageAccepted = try toAcceptedWirePayload()
        return envelope
    }

    package func encodedPayloadData() throws -> Data {
        do {
            return try toRoomEventPayload().serializedDeterministicData()
        } catch {
            throw MessageProjectionStateError.invalidPayload
        }
    }

    package init(wire: IMRoomMessageAcceptedPayload) throws {
        do {
            let roomID = try RoomID(wireBytes: wire.roomID)
            let messageID = try MessageID(wireBytes: wire.messageID)
            let senderUserID = try UserID(wireBytes: wire.senderUserID)
            let mediaIDs = try wire.mediaIds.map { try MediaID(wireBytes: $0) }
            let presentations = try wire.mediaPresentations.map { item -> MediaPresentation in
                guard item.hasResourceDescriptor else {
                    throw MessageProjectionStateError.invalidPayload
                }
                return try RealtimeWirePrimitivesCodec.decode(mediaPresentation: item)
            }
            let mentions = try wire.mentionUserIds.map { try UserID(wireBytes: $0) }
            let entities = try wire.entities.map(RealtimeWirePrimitivesCodec.decode(entity:))
            let reply = wire.hasReplyToMessageID ? try MessageID(wireBytes: wire.replyToMessageID) : nil
            let fwdMsg = wire.hasForwardedFromMessageID ? try MessageID(wireBytes: wire.forwardedFromMessageID) : nil
            let fwdUser = wire.hasForwardedFromUserID ? try UserID(wireBytes: wire.forwardedFromUserID) : nil
            try self.init(
                messageID: messageID,
                roomID: roomID,
                acceptedRoomSequence: wire.roomSequence,
                timelineSequence: wire.timelineSequence,
                senderUserID: senderUserID,
                acceptedAtUnixMilliseconds: wire.serverCreatedAtMs,
                messageRevision: wire.messageRevision,
                text: wire.text,
                mediaIDs: mediaIDs,
                mediaPresentations: presentations,
                mentionUserIDs: mentions,
                mentionsEveryone: wire.mentionsEveryone,
                entities: entities,
                replyToMessageID: reply,
                forwardedFromMessageID: fwdMsg,
                forwardedFromUserID: fwdUser,
                isWithdrawn: wire.isWithdrawn
            )
        } catch let error as MessageProjectionStateError {
            throw error
        } catch {
            throw MessageProjectionStateError.invalidPayload
        }
    }

    package init(payloadData: Data) throws {
        guard !payloadData.isEmpty,
              let envelope = try? IMRoomEventPayload(serializedBytes: payloadData),
              case .messageAccepted(let wire)? = envelope.kind
        else {
            throw MessageProjectionStateError.invalidPayload
        }
        try self.init(wire: wire)
    }

    package init(
        messageID: MessageID,
        roomID: RoomID,
        acceptedRoomSequence: UInt64,
        timelineSequence: UInt64,
        senderUserID: UserID,
        acceptedAtUnixMilliseconds: Int64,
        messageRevision: UInt64,
        text: String,
        mediaIDs: [MediaID],
        mediaPresentations: [MediaPresentation],
        mentionUserIDs: [UserID],
        mentionsEveryone: Bool,
        entities: [MessageEntity],
        replyToMessageID: MessageID?,
        forwardedFromMessageID: MessageID?,
        forwardedFromUserID: UserID?,
        isWithdrawn: Bool
    ) throws {
        guard acceptedRoomSequence > 0, acceptedRoomSequence <= UInt64(Int64.max),
              timelineSequence > 0, timelineSequence <= UInt64(Int64.max),
              messageRevision > 0, messageRevision <= UInt64(Int64.max),
              Set(mediaIDs).count == mediaIDs.count,
              Set(mentionUserIDs).count == mentionUserIDs.count,
              mediaPresentations.map(\.mediaID) == mediaIDs,
              mediaPresentations.allSatisfy({ $0.resourceDescriptor?.key.home == .room(roomID) }),
              (forwardedFromMessageID == nil) == (forwardedFromUserID == nil)
        else { throw MessageProjectionStateError.invalidPayload }
        if isWithdrawn {
            guard text == "[removed]",
                  mediaIDs.isEmpty,
                  mediaPresentations.isEmpty,
                  mentionUserIDs.isEmpty,
                  !mentionsEveryone,
                  entities.isEmpty,
                  replyToMessageID == nil,
                  forwardedFromMessageID == nil,
                  forwardedFromUserID == nil
            else { throw MessageProjectionStateError.invalidPayload }
        } else {
            do {
                try RichMessageContent.validate(text: text, entities: entities)
            } catch {
                throw MessageProjectionStateError.invalidPayload
            }
        }
        self.messageID = messageID
        self.roomID = roomID
        self.acceptedRoomSequence = acceptedRoomSequence
        self.timelineSequence = timelineSequence
        self.senderUserID = senderUserID
        self.acceptedAtUnixMilliseconds = acceptedAtUnixMilliseconds
        self.messageRevision = messageRevision
        self.text = text
        self.mediaIDs = mediaIDs
        self.mediaPresentations = mediaPresentations
        self.mentionUserIDs = mentionUserIDs
        self.mentionsEveryone = mentionsEveryone
        self.entities = entities
        self.replyToMessageID = replyToMessageID
        self.forwardedFromMessageID = forwardedFromMessageID
        self.forwardedFromUserID = forwardedFromUserID
        self.isWithdrawn = isWithdrawn
    }
}

package func messageProjectionStateID(
    messageID: UUID,
    messageRevision: Int64,
    variantKey: Int16 = 0
) throws -> UUID {
    guard messageRevision > 0, variantKey >= 0 else {
        throw MessageProjectionStateError.invalidPayload
    }
    let input = "im:message-projection-state:\(messageID.uuidString.lowercased()):\(messageRevision):\(variantKey)"
    var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    return UUID(uuid: (
        bytes[0], bytes[1], bytes[2], bytes[3],
        bytes[4], bytes[5], bytes[6], bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11],
        bytes[12], bytes[13], bytes[14], bytes[15]
    ))
}
