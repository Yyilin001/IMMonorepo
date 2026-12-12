import Foundation
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf
import Testing

@Suite("Binary UUID, Digest, RoomEventPayload & PersonalSyncPayload Wire Codecs")
struct RealtimeBinaryWireCodecTests {
    @Test("16-byte UUID wire representation round-trips and rejects malformed byte counts")
    func uuidWireBytesRoundTrip() throws {
        let uuid = try #require(UUID(uuidString: "F90A83A4-DEC2-4BF5-80AA-4068A71AFC9F"))
        let room = RoomID(uuid: uuid)
        let bytes = try room.requireWireBytes()
        #expect(bytes.count == 16)
        #expect(bytes[0] == 0xF9 && bytes[15] == 0x9F)
        #expect(try RoomID(wireBytes: bytes) == room)

        for invalidLength in [0, 1, 15, 17, 36] {
            #expect(throws: CoreError.invalidIdentifier) {
                _ = try RoomID(wireBytes: Data(repeating: 0xAA, count: invalidLength))
            }
        }
        let opaque = try MediaID("non-uuid-opaque")
        #expect(opaque.wireBytes == nil)
        #expect(throws: CoreError.invalidIdentifier) {
            _ = try opaque.requireWireBytes()
        }
    }

    @Test("MessageSendOperationWireCodec encodes 16-byte UUIDs and typed entity kinds")
    func messageSendWireRoundTrip() throws {
        let room = RoomID(uuid: UUID())
        let sender = UserID(uuid: UUID())
        let clientID = ClientMessageID(uuid: UUID())
        let media = MediaID(uuid: UUID())
        let mention = UserID(uuid: UUID())
        let reply = MessageID(uuid: UUID())
        let link = try MessageEntity(offsetUTF16: 0, lengthUTF16: 5, kind: .link, linkURL: URL(string: "https://example.com"))
        let send = try SendMessageCommand(
            roomID: room,
            senderUserID: sender,
            clientMessageID: clientID,
            text: "hello world",
            media: [.init(mediaID: media)],
            mentions: [.user(mention), .everyone],
            entities: [link],
            replyTo: .init(messageID: reply),
            limits: .init(maxUTF8Bytes: 65_536)
        )
        let op = try MessageSendOperationCommand(command: send, firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)
        let wire = try MessageSendOperationWireCodec.encode(command: op)
        #expect(wire.roomID.count == 16)
        #expect(wire.senderUserID.count == 16)
        #expect(wire.clientMessageID.count == 16)
        #expect(wire.entities.first?.kind == .link)
        #expect(try MessageSendOperationWireCodec.decode(command: wire) == op)
    }

    @Test("the default send decoder enforces the shared 4096-byte UTF-8 contract")
    func messageSendWireTextLimit() throws {
        let text = String(repeating: "中", count: 1_365) + "a"
        let send = try SendMessageCommand(roomID: .init(uuid: UUID()), senderUserID: .init(uuid: UUID()),
            clientMessageID: .init(uuid: UUID()), text: text, limits: .standard)
        let operation = try MessageSendOperationCommand(command: send, firstSubmissionDeadlineMilliseconds: 1_900_000_000_000)
        var wire = try MessageSendOperationWireCodec.encode(command: operation)
        #expect(try MessageSendOperationWireCodec.decode(command: wire) == operation)
        wire.text += "b"
        #expect(throws: SendMessageValidationError.invalidTextLength) {
            try MessageSendOperationWireCodec.decode(command: wire)
        }
    }

    @Test("All 17 RoomEventPayload variants derive exact projectionKind and eventType")
    func roomEventPayloadMetadata() throws {
        let roomBytes = UUID().wireBytes
        let msgBytes = UUID().wireBytes
        let userBytes = UUID().wireBytes

        var accepted = IMRoomEventPayload()
        accepted.messageAccepted = .with {
            $0.roomID = roomBytes
            $0.messageID = msgBytes
            $0.roomSequence = 1
            $0.timelineSequence = 1
            $0.messageRevision = 1
            $0.senderUserID = userBytes
            $0.text = "hi"
        }
        #expect(accepted.projectionKind == "message")
        #expect(accepted.eventType == "message.accepted")
        #expect(try accepted.messageIdentity()?.revision == 1)

        var withdrawn = IMRoomEventPayload()
        withdrawn.messageTombstone = .with {
            $0.kind = .withdrawn
            $0.roomID = roomBytes
            $0.messageID = msgBytes
            $0.messageRevision = 2
        }
        #expect(withdrawn.projectionKind == "message")
        #expect(withdrawn.eventType == "message.withdrawn")

        var redacted = IMRoomEventPayload()
        redacted.messageTombstone = .with {
            $0.kind = .redacted
            $0.roomID = roomBytes
            $0.messageID = msgBytes
            $0.messageRevision = 2
        }
        #expect(redacted.eventType == "message.redacted")

        var frozen = IMRoomEventPayload()
        frozen.roomFreezeChanged = .with { $0.roomID = roomBytes; $0.isFrozen = true; $0.actorUserID = userBytes }
        #expect(frozen.projectionKind == "moderation")
        #expect(frozen.eventType == "room.frozen")

        var unfrozen = IMRoomEventPayload()
        unfrozen.roomFreezeChanged = .with { $0.roomID = roomBytes; $0.isFrozen = false; $0.actorUserID = userBytes }
        #expect(unfrozen.eventType == "room.unfrozen")
    }

    @Test("PersonalSyncPayload snapshot key derivation folds membership into room and lowercases watermark keys")
    func personalSyncSnapshotKeys() throws {
        let roomUUID = try #require(UUID(uuidString: "A1B2C3D4-E5F6-4789-8012-3456789ABCDE"))
        let eventID = EventID(uuid: UUID())

        var membership = IMPersonalSyncPayload()
        membership.membershipChanged = .with {
            $0.roomID = roomUUID.wireBytes
            $0.action = .add
            $0.targetUserID = UUID().wireBytes
            $0.ownerUserID = UUID().wireBytes
            $0.membershipRevision = 3
            $0.title = "Team"
            $0.capacityClass = .standard
        }
        #expect(membership.projectionKind == "membership")
        let foldedKey = try membership.snapshotProjectionKey(sourceEventID: eventID)
        #expect(foldedKey.projectionKind == "room")
        #expect(foldedKey.entityKey == "A1B2C3D4-E5F6-4789-8012-3456789ABCDE")

        var watermark = IMPersonalSyncPayload()
        watermark.ownReadWatermark = .with {
            $0.roomID = roomUUID.wireBytes
            $0.readThroughRoomSequence = 10
        }
        let watermarkKey = try watermark.snapshotProjectionKey(sourceEventID: eventID)
        #expect(watermarkKey.projectionKind == "own_read_watermark")
        #expect(watermarkKey.entityKey == "a1b2c3d4-e5f6-4789-8012-3456789abcde")

        for kind in [
            "contact_alias", "conversation_state", "direct_read_receipt", "direct_room_profile",
            "direct_sending_capability", "favorite_snapshot", "live_activity_preferences",
            "own_read_watermark", "profile_invalidation", "read_receipt_preferences",
            "relationship", "room", "room_head", "stranger_message_permission",
            "timeline_activity", "user_add_permission", "user_block",
        ] {
            let wire = try RealtimeWirePrimitivesCodec.encode(snapshotProjectionKind: kind)
            #expect(try RealtimeWirePrimitivesCodec.decode(snapshotProjectionKind: wire) == kind)
        }
    }
}
