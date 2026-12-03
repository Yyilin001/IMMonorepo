import Foundation

/// Identifies the content the user actually saw. Creating a favorite never accepts client-supplied content.
public struct V2FavoriteSource: Codable, Hashable, Sendable {
    public let roomID: RoomID
    public let messageID: MessageID
    public let revision: UInt64
    public init(roomID: RoomID, messageID: MessageID, revision: UInt64) {
        self.roomID = roomID
        self.messageID = messageID
        self.revision = revision
    }
}

public struct V2FavoriteAttachment: Codable, Hashable, Sendable {
    public let mediaID: MediaID
    public let name: String
    public let contentType: String
    public let byteCount: Int64
    public init(mediaID: MediaID, name: String, contentType: String, byteCount: Int64) {
        self.mediaID = mediaID
        self.name = name
        self.contentType = contentType
        self.byteCount = byteCount
    }
}

public struct V2FavoriteSnapshot: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let source: V2FavoriteSource
    public let senderName: String
    public let sourceName: String
    public let text: String
    public let entities: [V2MessageEntity]
    public let attachments: [V2FavoriteAttachment]
    public let mentions: [V2MentionTarget]
    public let replyPreview: String?
    public let messageTimeMS: Int64
    public let savedAtMS: Int64
    public init(id: UUID, source: V2FavoriteSource, senderName: String, sourceName: String, text: String,
                entities: [V2MessageEntity], attachments: [V2FavoriteAttachment], messageTimeMS: Int64, savedAtMS: Int64,
                mentions: [V2MentionTarget] = [], replyPreview: String? = nil) {
        self.id = id
        self.source = source
        self.senderName = senderName
        self.sourceName = sourceName
        self.text = text
        self.entities = entities
        self.attachments = attachments
        self.mentions = mentions
        self.replyPreview = replyPreview
        self.messageTimeMS = messageTimeMS
        self.savedAtMS = savedAtMS
    }
}

public struct V2FavoriteCursor: Codable, Hashable, Sendable {
    public let savedAtMS: Int64
    public let id: UUID
    public init(savedAtMS: Int64, id: UUID) { self.savedAtMS = savedAtMS; self.id = id }
}

public struct V2FavoritePage: Codable, Sendable {
    public let items: [V2FavoriteSnapshot]
    public let next: V2FavoriteCursor?
    public let watermark: Int64
    public init(items: [V2FavoriteSnapshot], next: V2FavoriteCursor?, watermark: Int64) {
        self.items = items
        self.next = next
        self.watermark = watermark
    }
}

/// A private user-sync event. A nil snapshot removes this id on every device.
public struct V2FavoriteSnapshotChange: Codable, Equatable, Sendable {
    public let id: UUID
    public let snapshot: V2FavoriteSnapshot?
    public init(id: UUID, snapshot: V2FavoriteSnapshot?) { self.id = id; self.snapshot = snapshot }
}
