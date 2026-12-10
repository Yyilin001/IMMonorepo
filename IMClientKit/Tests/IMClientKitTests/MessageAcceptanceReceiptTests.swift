import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import IMCore
import Testing

struct MessageAcceptanceReceiptTests {
    @Test("protobuf sends accept a bound metadata-only receipt without content echoed in ACK")
    func acceptsContentFreeReceipt() throws {
        let command = try command()
        let sent = try MessageSendOperationWireCodec.decode(command: MessageSendOperationWireCodec.encode(command: command))
        #expect(sent.command.text == "hello")
        #expect(sent.command.media.count == 1)
        #expect(sent.command.entities.first?.linkURL == URL(string: "https://example.com/private"))
        guard case .receipt(let proof) = try decoded(command: command), case .accepted(let accepted) = proof.outcome else {
            Issue.record("Expected bound receipt"); return
        }
        #expect(accepted.roomSequence == 7)
    }
    @Test(arguments: ["room", "zero", "overflow", "time"])
    func rejectsInvalidReceiptMetadata(_ fault: String) throws {
        let command = try command()
        #expect(throws: MessageSendTransportError.invalidResponse) { try decoded(command: command, fault: fault) }
    }
    @Test func distinguishesUnsupportedVersionFromUnknownSendOutcome() throws {
        let command = try command()
        var response = IMEnvelope()
        response.error.code = "UNSUPPORTED_VERSION"
        #expect(throws: MessageSendTransportError.unsupportedCapability) {
            try ProtobufMessageSendOperationClient.decodeCorrelatedResponse(response,
                identity: command.identity, fingerprint: command.fingerprint)
        }
        response.error.code = "UNAVAILABLE"
        response.error.retryable = true
        do {
            _ = try ProtobufMessageSendOperationClient.decodeCorrelatedResponse(response,
                identity: command.identity, fingerprint: command.fingerprint)
            Issue.record("expected outcome recovery")
        } catch MessageSendTransportError.retryAfter { }
    }

    private func decoded(command: MessageSendOperationCommand, fault: String? = nil) throws -> MessageSendOperationRecoveryResult {
        let receipt = try MessageSendOperationReceipt(identity: command.identity, fingerprint: command.fingerprint,
            outcome: .accepted(.init(messageID: .init(uuid: UUID()), roomSequence: 7)), resolvedAtMilliseconds: 1_000_000)
        var response = IMEnvelope()
        response.messageSendOperationResult = try MessageSendOperationWireCodec.encode(result: .receipt(receipt))
        switch fault {
        case "room": response.messageSendOperationResult.receipt.identity.roomID = UUID().wireBytes
        case "zero": response.messageSendOperationResult.receipt.accepted.roomSequence = 0
        case "overflow": response.messageSendOperationResult.receipt.accepted.roomSequence = .max
        case "time": response.messageSendOperationResult.receipt.resolvedAtMs = .max
        default: break
        }
        return try ProtobufMessageSendOperationClient.decodeCorrelatedResponse(response,
            identity: command.identity, fingerprint: command.fingerprint)
    }
    private func command() throws -> MessageSendOperationCommand {
        try .init(command: .init(roomID: .init(uuid: UUID()), senderUserID: .init(uuid: UUID()), clientMessageID: .init(uuid: UUID()), text: "hello",
            media: [.init(mediaID: .init(uuid: UUID()))], mentions: [.user(.init(uuid: UUID()))],
            entities: [.init(offsetUTF16: 0, lengthUTF16: 5, kind: .link, linkURL: URL(string: "https://example.com/private"))],
            replyTo: .init(messageID: .init(uuid: UUID())), limits: .init(maxUTF8Bytes: 4096)), firstSubmissionDeadlineMilliseconds: 1_000_000)
    }
}
