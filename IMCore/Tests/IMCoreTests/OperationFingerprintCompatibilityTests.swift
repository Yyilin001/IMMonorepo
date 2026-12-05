import Foundation
import Testing
@testable import IMCore

struct OperationFingerprintCompatibilityTests {
    @Test("Streaming canonical bytes match an independent Python SHA-256 vector")
    func canonicalVector() throws {
        let fields: [OperationFingerprintField] = [
            .init("a", .absent), .init("b", .text("消息 e\u{301} 🌍")),
            .init("c", .unsigned(UInt64.max)), .init("d", .signed(Int64.min)),
            .init("e", .bytes(Data([0, 255, 16]))), .init("f", .flag(true)),
            .init("g", .orderedText(["", "é", "e\u{301}"]))
        ]
        let value = try OperationFingerprint(kind: .sendMessage, fields: fields.reversed())
        #expect(value.digest.map { String(format: "%02x", $0) }.joined() == "360c3765e5a7097fdd105174a5b11538b95d84f07d8633fbe40370bdadafdb87")
        #expect(throws: OperationFingerprintError.duplicateField) {
            try OperationFingerprint(kind: .sendMessage, fields: fields + [fields[0]])
        }
    }

    @Test("Send cache matches the generic schema and stays outside the Codable contract")
    func immutableSendCache() throws {
        let domain = try SendMessageCommand(roomID: .init(uuid: UUID()),
            senderUserID: .init(uuid: UUID()), clientMessageID: .init(uuid: UUID()),
            text: "消息 e\u{301} 🌍", limits: .init(maxUTF8Bytes: 128))
        let send = try MessageSendOperationCommand(command: domain, firstSubmissionDeadlineMilliseconds: 1000)
        let generic = try OperationFingerprint(kind: .sendMessage, fields: [
            .init("identity", .text(send.identity.storageKey)),
            .init("domainFingerprintVersion", .unsigned(UInt64(domain.fingerprint.version))),
            .init("domainFingerprint", .bytes(domain.fingerprint.digest)),
            .init("firstSubmissionDeadline", .unsigned(1000))
        ])
        #expect(try send.fingerprint == generic)
        let json = try JSONEncoder().encode(send)
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(Set(object.keys) == ["command", "firstSubmissionDeadlineMilliseconds"])
        #expect(try JSONDecoder().decode(MessageSendOperationCommand.self, from: json) == send)
        #expect(send.estimatedRetainedBytes >= domain.text.utf8.count)
        let largerDomain = try SendMessageCommand(roomID: domain.roomID, senderUserID: domain.senderUserID,
            clientMessageID: domain.clientMessageID, text: domain.text + String(repeating: "x", count: 1000),
            limits: .init(maxUTF8Bytes: 2048))
        let larger = try MessageSendOperationCommand(command: largerDomain, firstSubmissionDeadlineMilliseconds: 1000)
        #expect(larger.estimatedRetainedBytes - send.estimatedRetainedBytes == 2000)
    }
}
