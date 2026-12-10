import Foundation
import IMCore
import IMRealtimeProtocol

/// 不可变消息接受事件的本地可查询表示。
///
/// 它在同步游标推进之前完成解码，因此界面读取者不会看到「序号已持久化、
/// 但所需消息投影缺失」的中间状态。
public struct ClientMessageProjection: Equatable, Sendable {
    public let sourceEventID: EventID
    public let messageID: MessageID
    public let roomID: RoomID
    public let roomSequence: UInt64
    /// 房间展示时间线中的排序键。
    ///
    /// 仅作用于消息本身的操作（已读回执、编辑与撤回）仍使用房间序号。
    public let timelineSequence: UInt64
    public let messageRevision: UInt64
    public let senderUserID: UserID
    public let body: MessageBody
    public var text: String { body.searchableText }
    public let media: [MediaReference]
    public let mediaPresentations: [MediaPresentation]
    public let mentions: [MentionTarget]
    public var entities: [MessageEntity] { body.entities }
    public let replyTo: MessageReplyReference?
    public let forwardedFrom: ForwardedMessageAttribution?
    public let createdAt: Date
    public let isWithdrawn: Bool

    public init(
        sourceEventID: EventID,
        messageID: MessageID,
        roomID: RoomID,
        roomSequence: UInt64,
        timelineSequence: UInt64? = nil,
        messageRevision: UInt64 = 1,
        senderUserID: UserID,
        text: String,
        media: [MediaReference] = [],
        mediaPresentations: [MediaPresentation] = [],
        mentions: [MentionTarget] = [],
        entities: [MessageEntity] = [],
        replyTo: MessageReplyReference? = nil,
        forwardedFrom: ForwardedMessageAttribution? = nil,
        createdAt: Date,
        isWithdrawn: Bool = false
    ) {
        self.sourceEventID = sourceEventID
        self.messageID = messageID
        self.roomID = roomID
        self.roomSequence = roomSequence
        self.timelineSequence = timelineSequence ?? roomSequence
        self.messageRevision = messageRevision
        self.senderUserID = senderUserID
        body = .text(text, entities: entities)
        self.media = media
        precondition(mediaPresentations.map(\.mediaID) == media.map(\.mediaID))
        self.mediaPresentations = mediaPresentations
        self.mentions = mentions
        precondition((try? RichMessageContent.validate(text: text, entities: entities)) != nil)
        self.replyTo = replyTo
        self.forwardedFrom = forwardedFrom
        self.createdAt = createdAt
        self.isWithdrawn = isWithdrawn
    }

    public var summary: MessageSummary {
        body.summary(hasAttachments: !media.isEmpty, isWithdrawn: isWithdrawn)
    }

    init(record: ClientSyncRecord) throws {
        guard record.projectionKind == "message" else { throw ClientProjectionError.invalidMessagePayload }
        let envelope = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
        guard case .messageAccepted(let wire)? = envelope.kind else {
            throw ClientProjectionError.invalidMessagePayload
        }
        try self.init(sourceEventID: record.sourceEventID, wire: wire, isReplacementState: false)
    }

    init(sourceEventID: EventID, wire: IMRoomMessageAcceptedPayload, isReplacementState: Bool) throws {
        let resolvedTimelineSequence = wire.timelineSequence == 0
            ? (isReplacementState ? 0 : wire.roomSequence)
            : wire.timelineSequence
        guard !wire.isWithdrawn,
              wire.roomSequence > 0, wire.roomSequence <= UInt64(Int64.max),
              resolvedTimelineSequence > 0, resolvedTimelineSequence <= UInt64(Int64.max),
              wire.messageRevision > 0, wire.messageRevision <= UInt64(Int64.max),
              wire.serverCreatedAtMs >= 0,
              (!wire.text.isEmpty || !wire.mediaIds.isEmpty)
        else { throw ClientProjectionError.invalidMessagePayload }
        do {
            let roomID = try RoomID(wireBytes: wire.roomID)
            let messageID = try MessageID(wireBytes: wire.messageID)
            let senderUserID = try UserID(wireBytes: wire.senderUserID)
            let media = try wire.mediaIds.map { try MediaReference(mediaID: MediaID(wireBytes: $0)) }
            let mediaPresentations = try wire.mediaPresentations.map { item -> MediaPresentation in
                guard item.hasResourceDescriptor else { throw ClientProjectionError.invalidMessagePayload }
                return try RealtimeWirePrimitivesCodec.decode(mediaPresentation: item)
            }
            let mentions = try wire.mentionUserIds.map { try MentionTarget.user(UserID(wireBytes: $0)) }
                + (wire.mentionsEveryone ? [.everyone] : [])
            let entities = try wire.entities.map(RealtimeWirePrimitivesCodec.decode(entity:))
            let replyTo = wire.hasReplyToMessageID
                ? MessageReplyReference(messageID: try MessageID(wireBytes: wire.replyToMessageID))
                : nil
            let forwardedFrom: ForwardedMessageAttribution?
            switch (wire.hasForwardedFromMessageID, wire.hasForwardedFromUserID) {
            case (false, false):
                forwardedFrom = nil
            case (true, true):
                forwardedFrom = try .init(
                    messageID: MessageID(wireBytes: wire.forwardedFromMessageID),
                    senderUserID: UserID(wireBytes: wire.forwardedFromUserID)
                )
            default:
                throw ClientProjectionError.invalidMessagePayload
            }
            guard Set(media).count == media.count, media.count <= MessageCommandLimits.maxMediaAttachments,
                  mediaPresentations.map(\.mediaID) == media.map(\.mediaID),
                  mediaPresentations.allSatisfy({ $0.resourceDescriptor?.key.home == .room(roomID) }),
                  Set(mentions).count == mentions.count, mentions.count <= MessageCommandLimits.maxMentions
            else { throw ClientProjectionError.invalidMessagePayload }
            try RichMessageContent.validate(text: wire.text, entities: entities)
            self.init(
                sourceEventID: sourceEventID,
                messageID: messageID,
                roomID: roomID,
                roomSequence: wire.roomSequence,
                timelineSequence: resolvedTimelineSequence,
                messageRevision: wire.messageRevision,
                senderUserID: senderUserID,
                text: wire.text,
                media: media,
                mediaPresentations: mediaPresentations,
                mentions: mentions,
                entities: entities,
                replyTo: replyTo,
                forwardedFrom: forwardedFrom,
                createdAt: Date(timeIntervalSince1970: TimeInterval(wire.serverCreatedAtMs) / 1_000)
            )
        } catch {
            throw ClientProjectionError.invalidMessagePayload
        }
    }

    func hasSameAcceptance(as other: Self) -> Bool {
        sourceEventID == other.sourceEventID && messageID == other.messageID && roomID == other.roomID
            && roomSequence == other.roomSequence && timelineSequence == other.timelineSequence
            && senderUserID == other.senderUserID && createdAt == other.createdAt
    }
}

/// 统一房间时间线中的条目种类。
public enum ClientTimelineItemKind: Int, Equatable, Sendable { case message, activity }

/// 统一房间时间线的稳定键集游标。
public struct ClientTimelineCursor: Equatable, Sendable {
    public let timelineSequence: UInt64
    public let itemID: String
    public let kind: ClientTimelineItemKind

    public init(timelineSequence: UInt64, itemID: String, kind: ClientTimelineItemKind = .message) {
        precondition(timelineSequence > 0 && !itemID.isEmpty)
        self.kind = kind
        self.timelineSequence = timelineSequence
        self.itemID = itemID
    }
}

/// 有界房间时间线窗口的单次不可变 SQLite 快照。
public struct ClientConversationTimelinePage: Equatable, Sendable {
    public let messages: [ClientMessageProjection]
    public let localSendIntentIDs: [MessageID: UUID]
    public let activities: [ClientTimelineActivityProjection]
    public let pinnedMessageIDs: Set<MessageID>
    public let directReadReceipt: DirectReadReceiptProjection?
    public let olderCursor: ClientTimelineCursor?

    public init(
        messages: [ClientMessageProjection],
        activities: [ClientTimelineActivityProjection],
        pinnedMessageIDs: Set<MessageID>,
        directReadReceipt: DirectReadReceiptProjection?,
        olderCursor: ClientTimelineCursor?,
        localSendIntentIDs: [MessageID: UUID] = [:]
    ) {
        self.messages = messages
        self.localSendIntentIDs = localSendIntentIDs
        self.activities = activities
        self.pinnedMessageIDs = pinnedMessageIDs
        self.directReadReceipt = directReadReceipt
        self.olderCursor = olderCursor
    }
}

/// 房间时间线窗口。
public struct ClientConversationTimelineWindow: Equatable, Sendable {
    public let page: ClientConversationTimelinePage
    public let newerBoundary: ClientTimelineCursor?
}

/// 时间线定位结果。
public enum ClientTimelineLocation: Equatable, Sendable {
    case found(ClientConversationTimelineWindow)
    case withdrawn
    case unavailable
}

public enum ClientProjectionError: Error, Equatable, Sendable { case invalidMessagePayload }

/// 消息编辑投影。
///
/// 每次编辑必须携带完整的替换状态（schema 1）并在接受标识校验通过后应用。
struct ClientMessageEditProjection: Equatable, Sendable {
    let roomID: RoomID
    let messageID: MessageID
    let messageRevision: UInt64
    let replacement: ClientMessageReplacement
    var text: String { replacement.projection.text }

    init(record: ClientSyncRecord) throws {
        guard record.projectionKind == "message" else { throw ClientProjectionError.invalidMessagePayload }
        let envelope = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
        guard case .messageEdited(let wire)? = envelope.kind else {
            throw ClientProjectionError.invalidMessagePayload
        }
        try self.init(wire: wire)
    }

    init(wire: IMRoomMessageEditedPayload) throws {
        do {
            guard wire.messageRevision > 1, wire.messageRevision <= UInt64(Int64.max),
                  wire.roomSequence > 0, wire.roomSequence <= UInt64(Int64.max),
                  !wire.text.isEmpty, wire.hasReplacement else {
                throw ClientProjectionError.invalidMessagePayload
            }
            if wire.hasActorUserID { _ = try UserID(wireBytes: wire.actorUserID) }
            if wire.hasServerCreatedAtMs, wire.serverCreatedAtMs < 0 {
                throw ClientProjectionError.invalidMessagePayload
            }
            let roomID = try RoomID(wireBytes: wire.roomID)
            let messageID = try MessageID(wireBytes: wire.messageID)
            let entities = try wire.entities.map(RealtimeWirePrimitivesCodec.decode(entity:))
            let decodedReplacement = try ClientMessageReplacement(wire: wire.replacement)
            let state = decodedReplacement.projection
            guard state.roomID == roomID, state.messageID == messageID,
                  state.messageRevision == wire.messageRevision, state.text == wire.text,
                  state.entities == entities,
                  wire.roomSequence > state.roomSequence
            else { throw ClientProjectionError.invalidMessagePayload }
            self.roomID = roomID
            self.messageID = messageID
            self.messageRevision = wire.messageRevision
            self.replacement = decodedReplacement.withMutationSequence(wire.roomSequence)
        } catch {
            throw ClientProjectionError.invalidMessagePayload
        }
    }
}

struct ClientMessageReplacement: Equatable, Sendable {
    let projection: ClientMessageProjection
    let acceptedMembershipRevision: UInt64
    private(set) var mutationRoomSequence: UInt64 = 0

    init(wire: IMRoomMessageEditReplacement) throws {
        guard wire.schemaVersion == 1,
              wire.hasState,
              wire.acceptedMembershipRevision <= UInt64(Int64.max)
        else { throw ClientProjectionError.invalidMessagePayload }
        let origin = try EventID(wireBytes: wire.acceptedEventID)
        acceptedMembershipRevision = wire.acceptedMembershipRevision
        projection = try .init(sourceEventID: origin, wire: wire.state, isReplacementState: true)
    }

    func withMutationSequence(_ value: UInt64) -> Self {
        var result = self; result.mutationRoomSequence = value; return result
    }
}

struct ClientMessageTombstone: Equatable, Sendable {
    let sourceEventID: EventID
    let roomID: RoomID
    let messageID: MessageID
    let messageRevision: UInt64

    init(sourceEventID: EventID, roomID: RoomID, messageID: MessageID, messageRevision: UInt64) {
        self.sourceEventID = sourceEventID
        self.roomID = roomID
        self.messageID = messageID
        self.messageRevision = messageRevision
    }

    init(record: ClientSyncRecord) throws {
        guard record.projectionKind == "message" else { throw ClientProjectionError.invalidMessagePayload }
        let envelope = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
        guard case .messageTombstone(let wire)? = envelope.kind else {
            throw ClientProjectionError.invalidMessagePayload
        }
        try self.init(sourceEventID: record.sourceEventID, wire: wire)
    }

    init(sourceEventID: EventID, wire: IMRoomMessageTombstonePayload) throws {
        guard (wire.kind == .withdrawn || wire.kind == .redacted),
              wire.messageRevision > 1, wire.messageRevision <= UInt64(Int64.max),
              wire.roomSequence <= UInt64(Int64.max)
        else { throw ClientProjectionError.invalidMessagePayload }
        do {
            if wire.hasActorUserID { _ = try UserID(wireBytes: wire.actorUserID) }
            if wire.hasServerCreatedAtMs, wire.serverCreatedAtMs < 0 {
                throw ClientProjectionError.invalidMessagePayload
            }
            self.init(
                sourceEventID: sourceEventID,
                roomID: try RoomID(wireBytes: wire.roomID),
                messageID: try MessageID(wireBytes: wire.messageID),
                messageRevision: wire.messageRevision
            )
        } catch {
            throw ClientProjectionError.invalidMessagePayload
        }
    }
}
