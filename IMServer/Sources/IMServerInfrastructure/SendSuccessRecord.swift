import Foundation
import IMCore
import IMServerContracts

/// Execution-local metadata is appended to the original immutable completion
/// INSERT. It is not a second result write and carries no authorization.
enum SendSuccessMetadata {
    /// Immutable command material, prepared before a connection is borrowed.
    struct Prepared: Sendable {
        let room: UUID, sender: UUID, operation: UUID
        let fingerprint: Data
        let fingerprintHex: String
        let submissionDeadlineMilliseconds: Int64
        init(_ command: MessageSendOperationCommand) throws {
            guard let room = command.command.roomID.uuidValue,
                  let sender = command.command.senderUserID.uuidValue,
                  let operation = command.command.clientMessageID.uuidValue,
                  let deadlineMs = Int64(exactly: command.firstSubmissionDeadlineMilliseconds),
                  deadlineMs > 0,
                  postgresTimestampCanEncode(Date(timeIntervalSince1970: Double(deadlineMs) / 1000.0)) else {
                throw MessageOperationValidationError.invalidReceipt
            }
            self.room = room; self.sender = sender; self.operation = operation
            self.submissionDeadlineMilliseconds = deadlineMs
            let digest = try command.fingerprint.digest
            fingerprint = digest
            fingerprintHex = String(unsafeUninitializedCapacity: digest.count * 2) { output in
                let digits: StaticString = "0123456789abcdef"
                digits.withUTF8Buffer { digits in
                    for (index, byte) in digest.enumerated() {
                        output[index * 2] = digits[Int(byte >> 4)]
                        output[index * 2 + 1] = digits[Int(byte & 15)]
                    }
                }
                return digest.count * 2
            }
        }
    }
    struct Entry: Sendable {
        let room: UUID, sender: UUID, operation: UUID
        let fingerprint: Data
        let fingerprintHex: String
        let resolvedAt: UInt64
        let submissionDeadlineMilliseconds: Int64
        init(_ command: MessageSendOperationCommand, now: Date) throws {
            try self.init(Prepared(command), now: now)
        }
        init(_ prepared: Prepared, now: Date) throws {
            room = prepared.room; sender = prepared.sender; operation = prepared.operation
            fingerprint = prepared.fingerprint; fingerprintHex = prepared.fingerprintHex
            submissionDeadlineMilliseconds = prepared.submissionDeadlineMilliseconds
            let milliseconds = now.timeIntervalSince1970 * 1000
            guard milliseconds.isFinite, milliseconds > 0, milliseconds < Double(Int64.max) else {
                throw MessageOperationValidationError.invalidReceipt
            }
            resolvedAt = UInt64(milliseconds)
        }
    }
    @TaskLocal static var current: [Entry] = []
    static var cte: String {
        let values: String
        if current.isEmpty {
            values = "SELECT NULL::uuid,NULL::uuid,NULL::uuid,NULL::bytea,NULL::bigint,NULL::bigint WHERE false"
        } else {
            var seen = Set<String>()
            let entries = current.filter { seen.insert("\($0.room):\($0.sender):\($0.operation)").inserted }
            values = "VALUES " + entries.map { entry in
                let hex = entry.fingerprintHex
                return "('\(entry.room)'::uuid,'\(entry.sender)'::uuid,'\(entry.operation)'::uuid,decode('\(hex)','hex'),\(entry.resolvedAt)::bigint,\(entry.submissionDeadlineMilliseconds)::bigint)"
            }.joined(separator: ",")
        }
        // UUIDs, fixed-length digests and validated integers only; never SQL
        // derived from client text. One indexed/hash join replaces per-row CASEs.
        return ", send_operation_metadata(room_id,sender_id,client_message_id,operation_fingerprint,operation_resolved_at_ms,submission_deadline_ms) AS (\(values))"
    }
    static let join = "LEFT JOIN send_operation_metadata metadata ON metadata.room_id=message.room_id AND metadata.sender_id=message.sender_user_id AND metadata.client_message_id=message.client_message_id"

}

enum SendOperationResponseError: Error { case directPolicyDenied }

/// One immutable accepted or rejected fact for each message identity.
struct SendResultRow: Decodable, Sendable {
    let messageID: UUID?
    let roomSequence: Int64?
    let domainFingerprint: Data
    let fingerprintVersion: Int16
    let operationFingerprint: Data?
    let resolvedAt: Int64?
    let rejectionCode: MessageSendOperationRejection?
    init(messageID: UUID?, roomSequence: Int64?, domainFingerprint: Data, fingerprintVersion: Int16,
         operationFingerprint: Data?, resolvedAt: Int64?, rejectionCode: MessageSendOperationRejection? = nil) {
        self.messageID = messageID; self.roomSequence = roomSequence
        self.domainFingerprint = domainFingerprint; self.fingerprintVersion = fingerprintVersion
        self.operationFingerprint = operationFingerprint; self.resolvedAt = resolvedAt; self.rejectionCode = rejectionCode
    }
    enum CodingKeys: String, CodingKey {
        case messageID = "message_id", roomSequence = "room_sequence"
        case domainFingerprint = "domain_fingerprint", fingerprintVersion = "fingerprint_version"
        case operationFingerprint = "operation_fingerprint", resolvedAt = "operation_resolved_at_ms"
        case rejectionCode = "rejection_code"
    }
    static func decodeIfPresent(from decoder: any Decoder) throws -> Self? {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decodeIfPresent(Data.self, forKey: .domainFingerprint) != nil else { return nil }
        return try Self(from: decoder)
    }
    func result(identity: OperationIdentity, fingerprint: OperationFingerprint,
                domain: SendMessageFingerprint) throws -> MessageSendOperationRecoveryResult {
        guard fingerprintVersion == Int16(domain.version), domainFingerprint == domain.digest else {
            return .fingerprintConflict
        }
        guard let operationFingerprint, let milliseconds = resolvedAt else {
            throw MessageOperationValidationError.invalidReceipt
        }
        guard operationFingerprint == fingerprint.digest else { return .fingerprintConflict }
        guard milliseconds > 0 else { throw MessageOperationValidationError.invalidReceipt }
        if let rejectionCode {
            guard messageID == nil, roomSequence == nil else { throw MessageOperationValidationError.invalidReceipt }
            return .receipt(try .init(identity: identity, fingerprint: fingerprint,
                outcome: .rejected(rejectionCode), resolvedAtMilliseconds: UInt64(milliseconds)))
        }
        guard let messageID, let roomSequence, roomSequence > 0 else { throw MessageOperationValidationError.invalidReceipt }
        return .receipt(try .init(identity: identity, fingerprint: fingerprint,
            outcome: .accepted(.init(messageID: .init(uuid: messageID), roomSequence: UInt64(roomSequence))),
            resolvedAtMilliseconds: UInt64(milliseconds)))
    }
}
