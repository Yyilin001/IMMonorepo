import Foundation
import IMCore
import Testing
import SwiftProtobuf
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

struct MessageSendWireCodecTests {
    private func command() throws -> MessageSendOperationCommand {
        let text = "e\u{301} 👋 @alice link"
        let entity = try MessageEntity(offsetUTF16: 0, lengthUTF16: 2, kind: .bold)
        let link = try MessageEntity(offsetUTF16: 13, lengthUTF16: 4, kind: .link, linkURL: URL(string: "https://example.com/a?b=1")!)
        let payload = try SendMessageCommand(
            roomID: RoomID("room-1"), senderUserID: UserID("user-1"), clientMessageID: ClientMessageID("client-1"),
            text: text, media: [.init(mediaID: try MediaID("media-1"))],
            mentions: [.user(try UserID("alice")), .everyone], entities: [entity, link],
            replyTo: .init(messageID: try MessageID("reply-1")), limits: .init(maxUTF8Bytes: 1_048_576)
        )
        return try .init(command: payload, firstSubmissionDeadlineMilliseconds: 1_800_000_000_000)
    }

    @Test func commandAndRecoveryPreserveDomainIdentityAndFingerprints() throws {
        let value = try command()
        let wire = try MessageSendOperationWireCodec.encode(command: value)
        let decoded = try MessageSendOperationWireCodec.decode(command: wire)
        let fromJSON = try JSONDecoder().decode(MessageSendOperationCommand.self, from: JSONEncoder().encode(value))
        #expect(decoded == fromJSON)
        #expect(try decoded.identity == value.identity)
        #expect(try decoded.fingerprint == value.fingerprint)
        #expect(decoded.command.fingerprint == value.command.fingerprint)
        for action in [OperationRecoveryRequest.Action.query, .closeIfAbsent] {
            let recovery = try MessageSendOperationRecoveryRequest(identity: value.identity, fingerprint: value.fingerprint,
                domainFingerprint: value.command.fingerprint, action: action)
            let encoded = MessageSendOperationWireCodec.encode(recovery: recovery)
            #expect(try MessageSendOperationWireCodec.decode(recovery: encoded) == recovery)
            #expect(try JSONDecoder().decode(MessageSendOperationRecoveryRequest.self, from: JSONEncoder().encode(recovery)) == recovery)
            var invalidAction = encoded
            invalidAction.action = .UNRECOGNIZED(99)
            #expect(throws: MessageSendOperationWireCodecError.invalidField) {
                try MessageSendOperationWireCodec.decode(recovery: invalidAction)
            }
        }
        var mutated = wire
        mutated.domainFingerprint[0] ^= 1
        #expect(throws: MessageSendOperationWireCodecError.fingerprintMismatch) {
            _ = try MessageSendOperationWireCodec.decode(command: mutated)
        }
    }

    @Test func everyResultBranchRoundTrips() throws {
        let value = try command()
        let identity = try value.identity
        let fingerprint = try value.fingerprint
        let accepted = try MessageSendOperationReceipt(identity: identity, fingerprint: fingerprint,
            outcome: .accepted(.init(messageID: MessageID("message-1"), roomSequence: 9)), resolvedAtMilliseconds: 1_800_000_000_001)
        let rejected = try MessageSendOperationReceipt(identity: identity, fingerprint: fingerprint,
            outcome: .rejected(.directPolicyDenied), resolvedAtMilliseconds: 1_800_000_000_002)
        let closed = try MessageSendOperationReceipt(identity: identity, fingerprint: fingerprint,
            outcome: .rejected(.closedUnsubmitted), resolvedAtMilliseconds: 1_800_000_000_003)
        let hint = try MessageOperationRetryHint(identity: identity, fingerprint: fingerprint, reason: .rateLimited, retryAfterMilliseconds: 7_000)
        let results: [MessageSendOperationRecoveryResult] = [.receipt(accepted), .receipt(rejected), .receipt(closed), .deferred(hint), .unresolved, .fingerprintConflict]
        for result in results {
            #expect(try MessageSendOperationWireCodec.decode(result: MessageSendOperationWireCodec.encode(result: result)) == result)
        }
        // The retired closed field cannot be decoded as a terminal send result.
        var retired = MessageSendOperationWireCodec.encode(result: .receipt(accepted))
        retired.receipt.outcome = nil
        var bytes = try retired.receipt.serializedData()
        bytes.append(contentsOf: [0x30, 0x01]) // field 6, boolean true
        retired.receipt = try IMMessageSendOperationReceipt(serializedBytes: bytes)
        #expect(throws: MessageSendOperationWireCodecError.invalidField) {
            _ = try MessageSendOperationWireCodec.decode(result: retired)
        }
        var invalid = IMMessageSendOperationResult()
        invalid.unresolved = false
        #expect(throws: MessageSendOperationWireCodecError.invalidField) {
            _ = try MessageSendOperationWireCodec.decode(result: invalid)
        }
    }
}
