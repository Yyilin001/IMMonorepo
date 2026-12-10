import Foundation
import IMCore
import SwiftProtobuf

public enum RealtimeWireCodecError: Error, Equatable, Sendable {
    case invalidUUID
    case invalidDigest
    case invalidEnum
    case invalidPayload
}

public extension SwiftProtobuf.Message {
    /// Deterministic binary serialization required for persistent hashes, deduplication, and Snapshot V3 digests.
    func serializedDeterministicData() throws -> Data {
        var options = BinaryEncodingOptions()
        options.useDeterministicOrdering = true
        return try serializedData(options: options)
    }
}

/// Shared bidirectional mappings between IMCore domain types and generated binary Protobuf wire types.
public enum RealtimeWirePrimitivesCodec {
    // MARK: - Optional Wire UUIDs

    public static func decodeOptionalUUID(_ bytes: Data) throws -> UUID? {
        if bytes.isEmpty { return nil }
        guard bytes.count == 16 else { throw RealtimeWireCodecError.invalidUUID }
        return try UUID(wireBytes: bytes)
    }

    public static func encodeOptionalUUID(_ uuid: UUID?) -> Data {
        uuid?.wireBytes ?? Data()
    }

    // MARK: - MessageEntity & Rich Content

    public static func encode(entityKind: MessageEntity.Kind) -> IMMessageEntityKind {
        switch entityKind {
        case .bold: .bold
        case .italic: .italic
        case .underline: .underline
        case .strikethrough: .strikethrough
        case .spoiler: .spoiler
        case .code: .code
        case .preformatted: .preformatted
        case .link: .link
        }
    }

    public static func decode(entityKind: IMMessageEntityKind) -> MessageEntity.Kind? {
        switch entityKind {
        case .bold: .bold
        case .italic: .italic
        case .underline: .underline
        case .strikethrough: .strikethrough
        case .spoiler: .spoiler
        case .code: .code
        case .preformatted: .preformatted
        case .link: .link
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(entity: MessageEntity) throws -> IMMessageEntity {
        guard let offset = UInt32(exactly: entity.offsetUTF16),
              let length = UInt32(exactly: entity.lengthUTF16)
        else {
            throw RealtimeWireCodecError.invalidPayload
        }
        var wire = IMMessageEntity()
        wire.offsetUtf16 = offset
        wire.lengthUtf16 = length
        wire.kind = encode(entityKind: entity.kind)
        if let url = entity.linkURL {
            wire.linkURL = url.absoluteString
        }
        return wire
    }

    public static func decode(entity wire: IMMessageEntity) throws -> MessageEntity {
        guard let offset = Int(exactly: wire.offsetUtf16),
              let length = Int(exactly: wire.lengthUtf16),
              let kind = decode(entityKind: wire.kind)
        else {
            throw RealtimeWireCodecError.invalidPayload
        }
        let linkURL: URL?
        if wire.hasLinkURL {
            guard let parsed = URL(string: wire.linkURL) else {
                throw RealtimeWireCodecError.invalidPayload
            }
            linkURL = parsed
        } else {
            linkURL = nil
        }
        return try MessageEntity(offsetUTF16: offset, lengthUTF16: length, kind: kind, linkURL: linkURL)
    }

    // MARK: - Media & Resource Descriptors

    public static func encode(mediaKind: MediaPresentation.Kind) -> IMMediaKind {
        switch mediaKind {
        case .image: .image
        case .animatedImage: .animatedImage
        case .video: .video
        case .audio: .audio
        case .file: .file
        }
    }

    public static func decode(mediaKind: IMMediaKind) -> MediaPresentation.Kind? {
        switch mediaKind {
        case .image: .image
        case .animatedImage: .animatedImage
        case .video: .video
        case .audio: .audio
        case .file: .file
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(resourceState: ResourceState) -> IMResourceLifecycleState {
        switch resourceState {
        case .pending: .pending
        case .verifying: .verifying
        case .scanning: .scanning
        case .processing: .processing
        case .ready: .ready
        case .rejected: .rejected
        case .deletionPending: .deletionPending
        case .deleted: .deleted
        }
    }

    public static func decode(resourceState: IMResourceLifecycleState) -> ResourceState? {
        switch resourceState {
        case .pending: .pending
        case .verifying: .verifying
        case .scanning: .scanning
        case .processing: .processing
        case .ready: .ready
        case .rejected: .rejected
        case .deletionPending: .deletionPending
        case .deleted: .deleted
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(resourceDescriptor descriptor: ResourceDescriptor) throws -> IMRoomResourceDescriptor {
        var wire = IMRoomResourceDescriptor()
        switch descriptor.key.home {
        case .account(let userID):
            wire.accountID = try userID.requireWireBytes()
        case .room(let roomID):
            wire.roomID = try roomID.requireWireBytes()
        }
        wire.mediaID = try descriptor.key.mediaID.requireWireBytes()
        wire.revision = descriptor.revision
        wire.displayName = descriptor.displayName.value
        wire.contentType = descriptor.contentType
        wire.byteCount = descriptor.byteCount
        if let checksum = descriptor.checksum {
            wire.sha256Checksum = try checksum.sha256WireBytes()
        }
        wire.state = encode(resourceState: descriptor.state)
        if let width = descriptor.pixelWidth {
            guard let w32 = Int32(exactly: width) else { throw RealtimeWireCodecError.invalidPayload }
            wire.pixelWidth = w32
        }
        if let height = descriptor.pixelHeight {
            guard let h32 = Int32(exactly: height) else { throw RealtimeWireCodecError.invalidPayload }
            wire.pixelHeight = h32
        }
        if let duration = descriptor.durationMilliseconds {
            wire.durationMs = duration
        }
        return wire
    }

    public static func decode(resourceDescriptor wire: IMRoomResourceDescriptor) throws -> ResourceDescriptor {
        let home: ResourceHome
        switch wire.home {
        case .accountID(let bytes)?:
            home = .account(try UserID(wireBytes: bytes))
        case .roomID(let bytes)?:
            home = .room(try RoomID(wireBytes: bytes))
        case nil:
            throw RealtimeWireCodecError.invalidPayload
        }
        let mediaID = try MediaID(wireBytes: wire.mediaID)
        guard let state = decode(resourceState: wire.state) else {
            throw RealtimeWireCodecError.invalidEnum
        }
        let checksum = wire.hasSha256Checksum ? try ResourceChecksum(sha256WireBytes: wire.sha256Checksum) : nil
        let displayName = try ResourceDisplayName(wire.displayName)
        return try ResourceDescriptor(
            key: ResourceKey(home: home, mediaID: mediaID),
            revision: wire.revision,
            displayName: displayName,
            contentType: wire.contentType,
            byteCount: wire.byteCount,
            checksum: checksum,
            state: state,
            pixelWidth: wire.hasPixelWidth ? Int(wire.pixelWidth) : nil,
            pixelHeight: wire.hasPixelHeight ? Int(wire.pixelHeight) : nil,
            durationMilliseconds: wire.hasDurationMs ? wire.durationMs : nil
        )
    }

    public static func encode(mediaPresentation value: MediaPresentation) throws -> IMMediaPresentation {
        var wire = IMMediaPresentation()
        wire.mediaID = try value.mediaID.requireWireBytes()
        wire.kind = encode(mediaKind: value.kind)
        wire.contentType = value.contentType
        wire.byteCount = value.byteCount
        if let descriptor = value.resourceDescriptor {
            wire.resourceDescriptor = try encode(resourceDescriptor: descriptor)
        }
        return wire
    }

    public static func decode(mediaPresentation wire: IMMediaPresentation) throws -> MediaPresentation {
        guard let kind = decode(mediaKind: wire.kind) else {
            throw RealtimeWireCodecError.invalidEnum
        }
        let descriptor = wire.hasResourceDescriptor ? try decode(resourceDescriptor: wire.resourceDescriptor) : nil
        return try MediaPresentation(
            mediaID: MediaID(wireBytes: wire.mediaID),
            kind: kind,
            contentType: wire.contentType,
            byteCount: wire.byteCount,
            resourceDescriptor: descriptor
        )
    }

    // MARK: - Group, Role, Permission & Membership Enums

    public static func encode(capacityClass: GroupCapacityClass) -> IMGroupCapacityClass {
        switch capacityClass {
        case .standard: .standard
        case .large: .large
        }
    }

    public static func decode(capacityClass: IMGroupCapacityClass) -> GroupCapacityClass? {
        switch capacityClass {
        case .standard: .standard
        case .large: .large
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(role: RoomMembershipRole) -> IMRoomMembershipRole {
        switch role {
        case .owner: .owner
        case .admin: .admin
        case .member: .member
        }
    }

    public static func decode(role: IMRoomMembershipRole) -> RoomMembershipRole? {
        switch role {
        case .owner: .owner
        case .admin: .admin
        case .member: .member
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(permission: GroupPermission) -> IMGroupPermissionKind {
        switch permission {
        case .sendMessages: .sendMessages
        case .inviteMembers: .inviteMembers
        case .removeMembers: .removeMembers
        case .changeMemberRoles: .changeMemberRoles
        case .pinMessages: .pinMessages
        case .manageAnnouncements: .manageAnnouncements
        case .moderateMessages: .moderateMessages
        case .muteMembers: .muteMembers
        }
    }

    public static func decode(permission: IMGroupPermissionKind) -> GroupPermission? {
        switch permission {
        case .sendMessages: .sendMessages
        case .inviteMembers: .inviteMembers
        case .removeMembers: .removeMembers
        case .changeMemberRoles: .changeMemberRoles
        case .pinMessages: .pinMessages
        case .manageAnnouncements: .manageAnnouncements
        case .moderateMessages: .moderateMessages
        case .muteMembers: .muteMembers
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(membershipAction: RoomMembershipAction) -> IMMembershipChangeAction {
        switch membershipAction {
        case .add: .add
        case .remove: .remove
        }
    }

    public static func decode(membershipAction: IMMembershipChangeAction) -> RoomMembershipAction? {
        switch membershipAction {
        case .add: .add
        case .remove: .remove
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    // MARK: - Profile, Account & Social Enums

    public static func encode(accountKind: AccountKind) -> IMAccountDisplayKind {
        switch accountKind {
        case .regular: .regular
        case .system: .system
        case .customerSupport: .customerSupport
        }
    }

    public static func decode(accountKind: IMAccountDisplayKind) -> AccountKind? {
        switch accountKind {
        case .regular: .regular
        case .system: .system
        case .customerSupport: .customerSupport
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(profileState: ProfileState) -> IMProfileVisibilityState {
        switch profileState {
        case .active: .active
        case .deleted: .deleted
        case .suspended: .suspended
        case .hidden: .hidden
        }
    }

    public static func decode(profileState: IMProfileVisibilityState) -> ProfileState? {
        switch profileState {
        case .active: .active
        case .deleted: .deleted
        case .suspended: .suspended
        case .hidden: .hidden
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(relationshipState: RelationshipState) -> IMRelationshipState {
        switch relationshipState {
        case .none: .none
        case .pending: .pending
        case .accepted: .accepted
        }
    }

    public static func decode(relationshipState: IMRelationshipState) -> RelationshipState? {
        switch relationshipState {
        case .none: RelationshipState.none
        case .pending: .pending
        case .accepted: .accepted
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(relationshipAction: RelationshipAction) -> IMRelationshipAction {
        switch relationshipAction {
        case .request: .request
        case .accept: .accept
        case .reject: .reject
        case .remove: .remove
        }
    }

    public static func decode(relationshipAction: IMRelationshipAction) -> RelationshipAction? {
        switch relationshipAction {
        case .request: .request
        case .accept: .accept
        case .reject: .reject
        case .remove: .remove
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    public static func encode(userBlockAction: UserBlockAction) -> IMUserBlockAction {
        switch userBlockAction {
        case .block: .block
        case .unblock: .unblock
        }
    }

    public static func decode(userBlockAction: IMUserBlockAction) -> UserBlockAction? {
        switch userBlockAction {
        case .block: .block
        case .unblock: .unblock
        case .unspecified, .UNRECOGNIZED: nil
        }
    }

    // MARK: - Favorite Snapshots

    public static func encode(favoriteSnapshot value: FavoriteSnapshot) throws -> IMFavoriteSnapshotPayload {
        var wire = IMFavoriteSnapshotPayload()
        wire.id = value.id.wireBytes
        wire.sourceRoomID = try value.source.roomID.requireWireBytes()
        wire.sourceMessageID = try value.source.messageID.requireWireBytes()
        wire.sourceRevision = value.source.revision
        wire.senderName = value.senderName
        wire.sourceName = value.sourceName
        wire.text = value.text
        wire.entities = try value.entities.map(encode(entity:))
        wire.attachments = try value.attachments.map { attachment in
            var item = IMFavoriteAttachmentPayload()
            item.mediaID = try attachment.mediaID.requireWireBytes()
            item.name = attachment.name
            item.contentType = attachment.contentType
            item.byteCount = attachment.byteCount
            return item
        }
        wire.mentions = try value.mentions.map { mention in
            var item = IMMessageSendMention()
            switch mention {
            case .user(let userID):
                item.userID = try userID.requireWireBytes()
            case .everyone:
                item.everyone = true
            }
            return item
        }
        if let preview = value.replyPreview {
            wire.replyPreview = preview
        }
        wire.messageTimeMs = value.messageTimeMS
        wire.savedAtMs = value.savedAtMS
        return wire
    }

    public static func decode(favoriteSnapshot wire: IMFavoriteSnapshotPayload) throws -> FavoriteSnapshot {
        let id = try UUID(wireBytes: wire.id)
        let source = FavoriteSource(
            roomID: try RoomID(wireBytes: wire.sourceRoomID),
            messageID: try MessageID(wireBytes: wire.sourceMessageID),
            revision: wire.sourceRevision
        )
        let entities = try wire.entities.map(decode(entity:))
        try RichMessageContent.validate(text: wire.text, entities: entities)
        let attachments = try wire.attachments.map { item in
            FavoriteAttachment(
                mediaID: try MediaID(wireBytes: item.mediaID),
                name: item.name,
                contentType: item.contentType,
                byteCount: item.byteCount
            )
        }
        let mentions = try wire.mentions.map { item -> MentionTarget in
            switch item.target {
            case .userID(let bytes)?:
                return .user(try UserID(wireBytes: bytes))
            case .everyone(true)?:
                return .everyone
            default:
                throw RealtimeWireCodecError.invalidPayload
            }
        }
        return FavoriteSnapshot(
            id: id,
            source: source,
            senderName: wire.senderName,
            sourceName: wire.sourceName,
            text: wire.text,
            entities: entities,
            attachments: attachments,
            messageTimeMS: wire.messageTimeMs,
            savedAtMS: wire.savedAtMs,
            mentions: mentions,
            replyPreview: wire.hasReplyPreview ? wire.replyPreview : nil
        )
    }

    public static func encode(favoriteChange value: FavoriteSnapshotChange) throws -> IMPersonalFavoriteSnapshotChangePayload {
        var wire = IMPersonalFavoriteSnapshotChangePayload()
        wire.id = value.id.wireBytes
        if let snapshot = value.snapshot {
            wire.snapshot = try encode(favoriteSnapshot: snapshot)
        }
        return wire
    }

    public static func decode(favoriteChange wire: IMPersonalFavoriteSnapshotChangePayload) throws -> FavoriteSnapshotChange {
        let id = try UUID(wireBytes: wire.id)
        let snapshot = wire.hasSnapshot ? try decode(favoriteSnapshot: wire.snapshot) : nil
        if let snapshot, snapshot.id != id {
            throw RealtimeWireCodecError.invalidPayload
        }
        return FavoriteSnapshotChange(id: id, snapshot: snapshot)
    }

    // MARK: - Snapshot Projection Kind Wire Mapping

    public static func encode(snapshotProjectionKind kind: String) throws -> IMSnapshotProjectionKind {
        switch kind {
        case "contact_alias": .contactAlias
        case "conversation_state": .conversationState
        case "direct_read_receipt": .directReadReceipt
        case "direct_room_profile": .directRoomProfile
        case "direct_sending_capability": .directSendingCapability
        case "favorite_snapshot": .favoriteSnapshot
        case "live_activity_preferences": .liveActivityPreferences
        case "own_read_watermark": .ownReadWatermark
        case "profile_invalidation": .profileInvalidation
        case "read_receipt_preferences": .readReceiptPreferences
        case "relationship": .relationship
        case "room": .room
        case "room_head": .roomHead
        case "stranger_message_permission": .strangerMessagePermission
        case "timeline_activity": .timelineActivity
        case "user_add_permission": .userAddPermission
        case "user_block": .userBlock
        default: throw RealtimeWireCodecError.invalidEnum
        }
    }

    public static func decode(snapshotProjectionKind wire: IMSnapshotProjectionKind) throws -> String {
        switch wire {
        case .contactAlias: "contact_alias"
        case .conversationState: "conversation_state"
        case .directReadReceipt: "direct_read_receipt"
        case .directRoomProfile: "direct_room_profile"
        case .directSendingCapability: "direct_sending_capability"
        case .favoriteSnapshot: "favorite_snapshot"
        case .liveActivityPreferences: "live_activity_preferences"
        case .ownReadWatermark: "own_read_watermark"
        case .profileInvalidation: "profile_invalidation"
        case .readReceiptPreferences: "read_receipt_preferences"
        case .relationship: "relationship"
        case .room: "room"
        case .roomHead: "room_head"
        case .strangerMessagePermission: "stranger_message_permission"
        case .timelineActivity: "timeline_activity"
        case .userAddPermission: "user_add_permission"
        case .userBlock: "user_block"
        case .unspecified, .UNRECOGNIZED: throw RealtimeWireCodecError.invalidEnum
        }
    }
}
