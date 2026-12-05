@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("room actor forward wire")
struct RoomActorForwardWireTests {
    @Test func exportKeepsExactBytesAndAllBindingFields() throws {
        let intent = ForwardExportIntent(version: 1, exportID: UUID(),
            actorUserID: UUID(), operationID: UUID(), sourceRoomID: UUID(),
            sourceMessageID: UUID(), sourceRevision: 7, sourceSenderUserID: UUID(),
            sourceShardID: "owner-a", sourceEpoch: 0, targetRoomID: UUID(),
            targetClientMessageID: UUID(), targetShardID: "owner-b", targetEpoch: 5,
            text: "forward body", entities: [], media: [.init(mediaID: UUID(),
                uploadSessionID: UUID(), contentType: "image/png", byteCount: 1024)])
        let domain = try ForwardExport(intent: intent)
        let wire = ActorForwardExportWire(domain: domain)
        let decoded = try JSONDecoder().decode(ActorForwardExportWire.self,
            from: JSONEncoder().encode(wire))
        #expect(decoded == wire)
        #expect(try decoded.toDomain() == domain)
        #expect(decoded.intent.sourceRevision == 7)
        #expect(decoded.intent.sourceEpoch == 0)
        #expect(decoded.intent.targetEpoch == 5)
        #expect(decoded.intent.media.count == 1)

        let forgedIntent = ActorForwardExportIntentWire(version: 1,
            exportID: intent.exportID, actorUserID: intent.actorUserID,
            operationID: intent.operationID, sourceRoomID: intent.sourceRoomID,
            sourceMessageID: intent.sourceMessageID, sourceRevision: 8,
            sourceSenderUserID: intent.sourceSenderUserID,
            sourceShardID: intent.sourceShardID, sourceEpoch: intent.sourceEpoch,
            targetRoomID: intent.targetRoomID,
            targetClientMessageID: intent.targetClientMessageID,
            targetShardID: intent.targetShardID, targetEpoch: intent.targetEpoch,
            text: intent.text, entities: intent.entities, media: wire.intent.media)
        let forged = ActorForwardExportWire(payload: wire.payload, digest: wire.digest,
            intent: forgedIntent)
        #expect(throws: ForwardExportError.corruptPersistenceState) { try forged.toDomain() }
    }

    @Test func invalidResultNeverConstructsDomainValue() throws {
        let source = try MessageID(UUID().uuidString)
        let target = try RoomID(UUID().uuidString)
        let message = try MessageID(UUID().uuidString)
        let invalid = ActorForwardMessageResultWire(sourceMessageID: source,
            targetRoomID: target, messageID: message, roomSequence: 0, errorCode: nil)
        #expect(throws: ForwardMessageResultValidationError.invalidSequence) {
            try invalid.toDomain()
        }
        let mixed = ActorForwardMessageResultWire(sourceMessageID: source,
            targetRoomID: target, messageID: message, roomSequence: 1,
            errorCode: "UNAVAILABLE")
        #expect(throws: ForwardMessageResultValidationError.invalidShape) {
            try mixed.toDomain()
        }
    }
}
