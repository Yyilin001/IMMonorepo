@testable import IMServerInfrastructure
import Foundation
import IMCore
import Testing

struct SendSuccessRecordTests {
    private func command(deadline: UInt64 = 1_750_000_060_000) throws -> MessageSendOperationCommand {
        try .init(command: .init(roomID: .init(uuid: UUID()), senderUserID: .init(uuid: UUID()),
            clientMessageID: .init(uuid: UUID()), text: "accepted", limits: .init(maxUTF8Bytes: 64)),
            firstSubmissionDeadlineMilliseconds: deadline)
    }

    @Test("success metadata keeps the exact lowercase digest bytes")
    func digestHexRoundTrip() throws {
        let prepared = try SendSuccessMetadata.Prepared(command())
        #expect(prepared.fingerprintHex.count == 64)
        let bytes = stride(from: 0, to: prepared.fingerprintHex.count, by: 2).map { offset in
            let start = prepared.fingerprintHex.index(prepared.fingerprintHex.startIndex, offsetBy: offset)
            return UInt8(prepared.fingerprintHex[start..<prepared.fingerprintHex.index(start, offsetBy: 2)], radix: 16)!
        }
        #expect(Data(bytes) == prepared.fingerprint)
        #expect(prepared.fingerprintHex == prepared.fingerprintHex.lowercased())
    }

    @Test("Operation recovery requires the original fingerprint and resolution time", arguments: [0, 1, 2])
    func missingMetadataIsRejected(missing: Int) throws {
        let command = try command(), domain = try command.command.fingerprint
        let row = SendResultRow(messageID: UUID(), roomSequence: 1,
            domainFingerprint: domain.digest, fingerprintVersion: Int16(domain.version),
            operationFingerprint: missing == 1 ? try command.fingerprint.digest : nil,
            resolvedAt: missing == 2 ? 1_750_000_000_123 : nil)
        #expect(throws: MessageOperationValidationError.invalidReceipt) {
            try row.result(identity: command.identity, fingerprint: command.fingerprint, domain: domain)
        }
    }

    @Test("Operation recovery preserves the committed time and rejects a changed deadline")
    func exactCommittedMetadata() throws {
        let command = try command(), domain = try command.command.fingerprint
        let row = SendResultRow(messageID: UUID(), roomSequence: 7,
            domainFingerprint: domain.digest, fingerprintVersion: Int16(domain.version),
            operationFingerprint: try command.fingerprint.digest, resolvedAt: 1_750_000_000_123)
        let result = try row.result(identity: command.identity, fingerprint: command.fingerprint, domain: domain)
        guard case .receipt(let receipt) = result else { Issue.record("Expected committed receipt"); return }
        #expect(receipt.resolvedAtMilliseconds == 1_750_000_000_123)
        let changed = try MessageSendOperationCommand(command: command.command,
            firstSubmissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds + 1)
        #expect(try row.result(identity: changed.identity, fingerprint: changed.fingerprint, domain: domain) == .fingerprintConflict)
    }
}
