import Foundation
import Testing
@testable import IMCore

struct SendMessageFingerprintTests {
    @Test("Ordinary and forwarded room-log messages match independent Python SHA-256 vectors")
    func fixedEncodingVectors() throws {
        let plain = try SendMessageCommand(
            roomID: RoomID("room-1"), senderUserID: UserID("user-1"),
            clientMessageID: ClientMessageID("client-1"), text: "hello",
            limits: .init(maxUTF8Bytes: 128)
        )
        #expect(hex(plain.fingerprint.digest) == "a5fdd2aa18564ecd2f45aac55dd8e3590804d30c350d72bc47f171ed181629de")
        #expect(hex(try Fixture().command().fingerprint.digest) == "89a7957f234f74450979c8b8db3db87980c0a3a0336dd8c49032ce248dc4381a")
        #expect(plain.fingerprint.version == 3)
        let forward = try Fixture().command().fingerprint
        #expect(forward.version == 3)
        #expect(try SendMessageFingerprint(version: 3, digest: forward.digest) == forward)
        #expect(try SendMessageFingerprint(version: 3, digest: plain.fingerprint.digest) == plain.fingerprint)
    }

    enum Change: CaseIterable {
        case room, sender, client, text, mediaIdentity, mediaOrder, mentionsIdentity, mentionsOrder
        case everyone, entityOffset, entityLength, entityKind, entityLink, entityOrder
        case reply, noReply, forwardMessage, forwardSender, forwardRevision, noForward
    }

    @Test(arguments: Change.allCases)
    func everyBusinessFieldAffectsIdentity(_ change: Change) throws {
        let original = try Fixture()
        var changed = original
        switch change {
        case .room: changed.roomID = try RoomID("room-2")
        case .sender: changed.senderID = try UserID("user-3")
        case .client: changed.clientID = try ClientMessageID("client-2")
        case .text: changed.text = "hello World"
        case .mediaIdentity: changed.media[0] = .init(mediaID: try MediaID("media-c"))
        case .mediaOrder: changed.media.reverse()
        case .mentionsIdentity: changed.mentions[0] = .user(try UserID("user-3"))
        case .mentionsOrder: changed.mentions.reverse()
        case .everyone: changed.mentions.removeLast()
        case .entityOffset: changed.entities[0] = try .init(offsetUTF16: 1, lengthUTF16: 5, kind: .bold)
        case .entityLength: changed.entities[0] = try .init(offsetUTF16: 0, lengthUTF16: 4, kind: .bold)
        case .entityKind: changed.entities[0] = try .init(offsetUTF16: 0, lengthUTF16: 5, kind: .italic)
        case .entityLink: changed.entities[1] = try .init(offsetUTF16: 6, lengthUTF16: 5, kind: .link, linkURL: URL(string: "https://example.com/a?x=2"))
        case .entityOrder: changed.entities.reverse()
        case .reply: changed.reply = .init(messageID: try MessageID("message-1"))
        case .noReply: changed.reply = nil
        case .forwardMessage: changed.forward = .init(messageID: try MessageID("message-8"), senderUserID: try UserID("user-9"), sourceRevision: try .init(1))
        case .forwardSender: changed.forward = .init(messageID: try MessageID("message-9"), senderUserID: try UserID("user-8"), sourceRevision: try .init(1))
        case .forwardRevision: changed.forward = .init(messageID: try MessageID("message-9"), senderUserID: try UserID("user-9"), sourceRevision: try .init(3))
        case .noForward: changed.forward = nil
        }
        #expect(try original.command().fingerprint != changed.command().fingerprint)
    }

    @Test
    func canonicalUUIDSpellingAndExactUTF8() throws {
        var fixture = try Fixture()
        fixture.roomID = try RoomID("abcdefab-1234-5678-abcd-abcdefabcdef")
        let lower = try fixture.command().fingerprint
        fixture.roomID = try RoomID("ABCDEFAB-1234-5678-ABCD-ABCDEFABCDEF")
        #expect(try fixture.command().fingerprint == lower)

        fixture.entities = []
        fixture.text = "\u{e9}"
        let composed = try fixture.command().fingerprint
        fixture.text = "e\u{301}"
        #expect(try fixture.command().fingerprint != composed)
        fixture.text = "hello\u{0}world"
        let nul = try fixture.command().fingerprint
        fixture.text = "helloworld"
        #expect(try fixture.command().fingerprint != nul)
    }

    @Test
    func fieldBoundariesCannotCollideByConcatenation() throws {
        var fixture = try Fixture()
        fixture.roomID = try RoomID("ab")
        fixture.senderID = try UserID("c")
        let first = try fixture.command().fingerprint
        fixture.roomID = try RoomID("a")
        fixture.senderID = try UserID("bc")
        #expect(try fixture.command().fingerprint != first)
    }

    @Test
    func malformedStoredFingerprintsAreRejected() throws {
        for size in [0, 31, 33] {
            #expect(throws: SendMessageFingerprintError.invalidStoredFingerprint) {
                try SendMessageFingerprint(version: 3, digest: Data(repeating: 0, count: size))
            }
        }
        for version: UInt16 in [0, 1, 2, 4, .max] {
            #expect(throws: SendMessageFingerprintError.invalidStoredFingerprint) {
                try SendMessageFingerprint(version: version, digest: Data(repeating: 0, count: 32))
            }
        }
    }

    @Test(arguments: [
        "{\"offsetUTF16\":9223372036854775807,\"lengthUTF16\":1,\"kind\":\"bold\"}",
        "{\"offsetUTF16\":1,\"lengthUTF16\":9223372036854775807,\"kind\":\"bold\"}",
        "{\"offsetUTF16\":-1,\"lengthUTF16\":1,\"kind\":\"bold\"}",
        "{\"offsetUTF16\":0,\"lengthUTF16\":0,\"kind\":\"bold\"}",
        "{\"offsetUTF16\":0,\"lengthUTF16\":1,\"kind\":\"link\",\"linkURL\":\"file:///private/a\"}"
    ])
    func decodedEntityCannotBypassCommandValidation(_ json: String) throws {
        var fixture = try Fixture()
        fixture.entities = [try JSONDecoder().decode(MessageEntity.self, from: Data(json.utf8))]
        #expect(throws: RichMessageContentError.invalidEntity) { try fixture.command() }
    }

    @Test
    func roomIsPartOfOperationKey() throws {
        let sender = try UserID("user-1")
        let client = try ClientMessageID("client-1")
        let first = CommandDeduplicationKey(roomID: try RoomID("room-1"), senderUserID: sender, clientMessageID: client)
        let second = CommandDeduplicationKey(roomID: try RoomID("room-2"), senderUserID: sender, clientMessageID: client)
        #expect(Set([first, second]).count == 2)
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private struct Fixture {
        var roomID: RoomID
        var senderID: UserID
        var clientID: ClientMessageID
        var text = "hello world"
        var media: [MediaReference]
        var mentions: [MentionTarget]
        var entities: [MessageEntity]
        var reply: MessageReplyReference?
        var forward: ForwardMessageSource?

        init() throws {
            roomID = try RoomID("room-1")
            senderID = try UserID("user-1")
            clientID = try ClientMessageID("client-1")
            media = try ["media-a", "media-b"].map { .init(mediaID: try MediaID($0)) }
            mentions = [.user(try UserID("user-2")), .everyone]
            entities = [
                try .init(offsetUTF16: 0, lengthUTF16: 5, kind: .bold),
                try .init(offsetUTF16: 6, lengthUTF16: 5, kind: .link, linkURL: URL(string: "https://example.com/a?x=1"))
            ]
            reply = .init(messageID: try MessageID("message-0"))
            forward = .init(messageID: try MessageID("message-9"), senderUserID: try UserID("user-9"), sourceRevision: try .init(1))
        }

        func command() throws -> SendMessageCommand {
            try .init(
                roomID: roomID, senderUserID: senderID, clientMessageID: clientID,
                text: text, media: media, mentions: mentions, entities: entities,
                replyTo: reply, forwardedFrom: forward,
                limits: .init(maxUTF8Bytes: 128)
            )
        }
    }
}
