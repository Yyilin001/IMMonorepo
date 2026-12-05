import IMCore

func roomWriteWithTimelineSequence(_ writeSet: MessageAcceptanceTransaction, timelineSequence: UInt64) throws -> MessageAcceptanceTransaction {
    let revisedMessage = try roomWriteWithTimelineSequence(writeSet.acceptedMessage, timelineSequence: timelineSequence)
    return .init(acceptedMessage: revisedMessage, eventID: writeSet.eventID, nextRoomState: writeSet.nextRoomState, nextShardState: writeSet.nextShardState)
}

func roomWriteWithTimelineSequence(
    _ message: AcceptedMessageDraft,
    timelineSequence: UInt64
) throws -> AcceptedMessageDraft {
    .init(
        messageID: message.messageID,
        roomID: message.roomID,
        roomSequence: message.roomSequence,
        timelineSequence: timelineSequence,
        senderUserID: message.senderUserID,
        clientMessageID: message.clientMessageID,
        text: message.text,
        media: message.media,
        mentions: message.mentions,
        entities: message.entities,
        replyTo: message.replyTo,
        groupCapacityClass: message.groupCapacityClass,
        createdAt: message.createdAt
    )
}
