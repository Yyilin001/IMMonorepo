@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("Direct room-log payload encoding")
struct DirectRoomLogPayloadCodecTests {
    @Test("Persisted projection milliseconds survive Date precision loss through materialization and live encoding",
          arguments: [false, true])
    func persistedTimestampSurvivesMaterialization(richText: Bool) throws {
        let date = Date(timeIntervalSince1970: 9_224_318_015_990)
        let persisted: Int64 = 9_224_318_015_989_999
        let entities: [MessageEntity] = richText ? [try .init(offsetUTF16: 0, lengthUTF16: 5, kind: .bold)] : []
        let draft = AcceptedMessageDraft(messageID: .init(uuid: UUID()), roomID: .init(uuid: UUID()), roomSequence: 1,
            senderUserID: .init(uuid: UUID()), clientMessageID: .init(uuid: UUID()), text: "hello", entities: entities, createdAt: date)
        let message = draft.materialized(mediaPresentations: [], sourceEventID: .init(uuid: UUID()),
            acceptedMembershipRevision: 1, directRecipientUserID: .init(uuid: UUID()), projectionCreatedAtUnixMilliseconds: persisted)
        #expect(try messageProjectionMilliseconds(date) != persisted)
        #expect(message.receipt.createdAt == date)
        let projection = try MessageProjectionState(accepted: message, forwardedFromMessageID: nil, forwardedFromUserID: nil)
        #expect(projection.acceptedAtUnixMilliseconds == persisted)
        let payload = try #require(DirectRoomLogPayloadCodec.encode(message))
        let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect((object["server_created_at_ms"] as? NSNumber)?.int64Value == projection.acceptedAtUnixMilliseconds)
        #expect(object["message_id"] as? String == projection.messageID.rawValue)
        #expect(object["room_id"] as? String == projection.roomID.rawValue)
        #expect((object["entities"] as? [Any])?.count == projection.entities.count)
        let live = try #require(DirectRoomLiveEvent(message))
        #expect(live.payload == payload)
    }

    @Test("Live message timestamps preserve the durable projection's floor rounding",
          arguments: [false, true])
    func timestampMatchesDurableProjection(richText: Bool) throws {
        let room = RoomID(uuid: UUID()), sender = UserID(uuid: UUID()), recipient = UserID(uuid: UUID())
        let entities: [MessageEntity] = richText ? [try .init(offsetUTF16: 0, lengthUTF16: 5, kind: .bold)] : []
        let cases: [(Double, Int64)] = [(-1.0005, -1_001), (-0.0005, -1), (0, 0), (0.0005, 0),
                                       (1.0005, 1_000), (1_750_000_000.125, 1_750_000_000_125)]
        for (index, boundary) in cases.enumerated() {
            let message = AcceptedMessage(messageID: .init(uuid: UUID()), roomID: room, roomSequence: UInt64(index + 1),
                senderUserID: sender, clientMessageID: .init(uuid: UUID()), text: "hello", mediaPresentations: [],
                entities: entities, sourceEventID: .init(uuid: UUID()),
                acceptedMembershipRevision: 4, directRecipientUserID: recipient, createdAt: Date(timeIntervalSince1970: boundary.0))
            let payload = try #require(DirectRoomLogPayloadCodec.encode(message))
            let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            let serverCreatedAtMs = try #require((object["server_created_at_ms"] as? NSNumber)?.int64Value)
            #expect(serverCreatedAtMs == boundary.1)
            let durable = try MessageProjectionState(accepted: message, forwardedFromMessageID: nil, forwardedFromUserID: nil)
            #expect(serverCreatedAtMs == durable.acceptedAtUnixMilliseconds)
            #expect(object["message_id"] as? String == durable.messageID.rawValue)
            #expect((object["entities"] as? [Any])?.count == durable.entities.count)
            let live = try #require(DirectRoomLiveEvent(message))
            #expect(live.payload == payload)
        }
    }

    @Test("Invalid timestamps are rejected by both encoders",
          arguments: [false, true])
    func invalidTimestampIsRejected(richText: Bool) throws {
        let room = RoomID(uuid: UUID()), sender = UserID(uuid: UUID()), recipient = UserID(uuid: UUID())
        let entities: [MessageEntity] = richText ? [try .init(offsetUTF16: 0, lengthUTF16: 5, kind: .bold)] : []
        func event(_ sequence: UInt64, at seconds: Double) -> AcceptedMessage {
            .init(messageID: .init(uuid: UUID()), roomID: room, roomSequence: sequence,
                  senderUserID: sender, clientMessageID: .init(uuid: UUID()), text: "hello",
                  mediaPresentations: [], entities: entities,
                  sourceEventID: .init(uuid: UUID()), acceptedMembershipRevision: 4,
                  directRecipientUserID: recipient, createdAt: Date(timeIntervalSince1970: seconds))
        }
        let invalidTimes = [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude,
                            -.greatestFiniteMagnitude, Double(Int64.max) / 1_000]
        for seconds in invalidTimes {
            let message = event(2, at: seconds)
            #expect(DirectRoomLogPayloadCodec.encode(message) == nil)
            #expect(DirectRoomLiveEvent(message) == nil)
        }
        let last = event(3, at: 1_750_000_000.875)
        let payload = try #require(DirectRoomLogPayloadCodec.encode(last))
        let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect((object["server_created_at_ms"] as? NSNumber)?.int64Value == 1_750_000_000_875)
        #expect((object["entities"] as? [Any])?.count == entities.count)
    }

    @Test("plain payload fast encoder preserves the canonical JSON contract")
    func plainPayloadFastEncoderPreservesJSONContract() throws {
        let message = AcceptedMessage(
            messageID: try .init("00000000-0000-0000-0000-000000000101"),
            roomID: try .init("00000000-0000-0000-0000-000000000102"),
            roomSequence: 17,
            timelineSequence: 23,
            senderUserID: try .init("00000000-0000-0000-0000-000000000103"),
            clientMessageID: try .init("00000000-0000-0000-0000-000000000104"),
            text: "quote \" slash \\ controls \u{8}\u{c}\n\r\t\u{1f} 中文🙂",
            mediaPresentations: [],

            sourceEventID: try .init("00000000-0000-0000-0000-000000000105"),
            acceptedMembershipRevision: 9,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000.125)
        )

        let encoded = try #require(DirectRoomLogPayloadCodec.encode(message))
        let object = try #require(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )

        #expect(object["event_type"] as? String == "message.accepted")
        #expect(object["message_id"] as? String == message.messageID.rawValue)
        #expect(object["room_id"] as? String == message.roomID.rawValue)
        #expect((object["room_sequence"] as? NSNumber)?.uint64Value == 17)
        #expect((object["timeline_sequence"] as? NSNumber)?.uint64Value == 23)
        #expect(object["sender_user_id"] as? String == message.senderUserID.rawValue)
        #expect(object["text"] as? String == message.text)
        #expect((object["server_created_at_ms"] as? NSNumber)?.int64Value == 1_700_000_000_125)
        #expect((object["entities"] as? [Any])?.isEmpty == true)
        #expect((object["media_ids"] as? [Any])?.isEmpty == true)
        #expect((object["media_presentations"] as? [Any])?.isEmpty == true)
        #expect((object["mention_user_ids"] as? [Any])?.isEmpty == true)
        #expect(object["mentions_everyone"] as? Bool == false)
        #expect(object["message_revision"] as? Int == 1)
        #expect(object["reply_to_message_id"] is NSNull)
        #expect(object["forwarded_from_message_id"] is NSNull)
        #expect(object["forwarded_from_user_id"] is NSNull)
    }
}
