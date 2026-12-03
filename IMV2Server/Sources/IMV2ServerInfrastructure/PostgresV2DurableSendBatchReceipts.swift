import Foundation
import IMV2Core
import IMV2ServerContracts
import SQLKit

/// Caller holds the room execution boundary before consulting these
/// sets. This layer does not acquire connections, release locks, or grant room
/// authority; the owner kernel retains full activation and room fences.
struct V2DurableSendBatchReceiptInput: Sendable {
    let command: V2MessageSendOperationCommand
    var key: String { get throws { try DurableReceiptKey(command: command).key } }
}

struct V2DurableSendBatchPermanentReceipt: Sendable {
    let receipt: V2MessageSendOperationReceipt
    let domainFingerprint: V2SendMessageFingerprint
}

struct V2DurableSendBatchCompletion: Sendable {
    let eventID: UUID
    let messageID: UUID?
    let roomSequence: Int64?
    let fingerprint: Data
    let fingerprintVersion: Int16
    let recipientID: UUID?
}

struct V2DurableSendBatchReceiptSnapshot: Sendable {
    let existing: [String: V2MessageSendOperationRecoveryResult]
    let completions: [String: V2DurableSendBatchCompletion]
}

struct PostgresV2DurableSendBatchReceipts: Sendable {
    /// Success and domain completion facts share one READ COMMITTED statement.
    func snapshot(_ inputs: [V2DurableSendBatchReceiptInput], sql: any SQLDatabase) async throws -> V2DurableSendBatchReceiptSnapshot {
        guard !inputs.isEmpty else { return .init(existing: [:], completions: [:]) }
        let read = try snapshotRead(inputs)
        V2RoomSQLContinuationObservation.current?.willDispatch()
        return try read.decode(try await sql.raw(read.query).all())
    }

    func snapshotRead(_ inputs: [V2DurableSendBatchReceiptInput]) throws -> V2DurableSendBatchSnapshotRead {
        let keys = try uniqueKeys(inputs)

        let query: SQLQueryString = """
            /* imv2_durable_receipt_snapshot */
            SELECT (input.ordinal - 1)::integer AS ordinal, result.request_fingerprint AS domain_fingerprint,
                   result.event_id, result.message_id, result.room_sequence,
                   result.fingerprint_version, result.direct_recipient_user_id AS recipient_id,
                   result.operation_fingerprint, result.operation_resolved_at_ms, result.rejection_code
            FROM unnest(\(bind: keys.map(\.roomID))::uuid[], \(bind: keys.map(\.senderID))::uuid[],
                        \(bind: keys.map(\.operationID))::uuid[]) WITH ORDINALITY AS input(room_id, sender_id, operation_id, ordinal)
            JOIN im_v2.message_send_completions result
              ON result.room_id=input.room_id AND result.sender_user_id=input.sender_id
             AND result.client_message_id=input.operation_id
            """
        return .init(query: query, decode: { rows in
            var existing: [String: V2MessageSendOperationRecoveryResult] = [:]
            var completions: [String: V2DurableSendBatchCompletion] = [:]
            for row in rows {
                let ordinal = try row.decode(column: "ordinal", as: Int.self)
                guard keys.indices.contains(ordinal) else { throw V2MessageOperationValidationError.invalidReceipt }
                let key = keys[ordinal].key, command = inputs[keys[ordinal].sourceOrdinal].command
                guard existing[key] == nil else { throw V2MessageOperationValidationError.invalidReceipt }
                let receipt = try row.decode(model: V2SendResultRow.self)
                existing[key] = try receipt.result(identity: command.identity, fingerprint: command.fingerprint,
                                                  domain: command.command.fingerprint)
                if receipt.rejectionCode == nil {
                    completions[key] = .init(eventID: try row.decode(column: "event_id", as: UUID.self),
                        messageID: receipt.messageID, roomSequence: receipt.roomSequence,
                        fingerprint: receipt.domainFingerprint, fingerprintVersion: receipt.fingerprintVersion,
                        recipientID: try row.decode(column: "recipient_id", as: UUID?.self))
                }
            }
            return .init(existing: existing, completions: completions)
        })
    }

    /// Validates the generated ACK against the same reduced messages. No
    /// envelope is serialized or written: completion_insert is the result.
    func validateAcknowledgments(_ receipts: [V2DurableSendBatchPermanentReceipt],
        messages: [PlainRoomLogMessageInput]) throws {
        guard receipts.count == messages.count else { throw V2MessageOperationValidationError.invalidReceipt }
        var byKey: [PreparedSendKey: DurableAcceptedReceipt] = [:]
        byKey.reserveCapacity(receipts.count)
        for receipt in receipts {
            let row = try DurableAcceptedReceipt(receipt)
            guard byKey.updateValue(row, forKey: row.key) == nil else { throw V2MessageOperationValidationError.invalidReceipt }
        }
        for message in messages {
            let key = PreparedSendKey(room: message.roomID, sender: message.senderID, message: message.clientMessageID)
            guard let row = byKey[key], row.domainFingerprint == message.fingerprint.digest,
                  case .accepted(let result) = row.receipt.outcome,
                  result.messageID.uuidValue == message.messageID,
                  result.roomSequence == UInt64(exactly: message.roomSequence) else {
                throw V2MessageOperationValidationError.invalidReceipt
            }
        }
    }

    private func uniqueKeys(_ inputs: [V2DurableSendBatchReceiptInput]) throws -> [DurableReceiptKey] {
        guard inputs.count <= 256 else { throw V2MessageOperationValidationError.invalidReceipt }
        var seen = Set<String>(), result: [DurableReceiptKey] = []
        for (index, input) in inputs.enumerated() {
            var key = try DurableReceiptKey(command: input.command)
            if seen.insert(key.key).inserted { key.sourceOrdinal = index; result.append(key) }
        }
        return result
    }
}

private struct DurableReceiptKey {
    var sourceOrdinal = 0
    let roomID: UUID, senderID: UUID, operationID: UUID
    var key: String { [roomID,senderID,operationID].map { $0.uuidString.lowercased() }.joined(separator: ":") }
    init(command: V2MessageSendOperationCommand) throws {
        guard let room = command.command.roomID.uuidValue, let sender = command.command.senderUserID.uuidValue,
              let operation = command.command.clientMessageID.uuidValue else { throw V2MessageOperationValidationError.invalidReceipt }
        roomID=room; senderID=sender; operationID=operation
    }
}
private struct DurableAcceptedReceipt {
    let roomID: UUID, senderID: UUID, operationID: UUID, domainFingerprint: Data
    let receipt: V2MessageSendOperationReceipt
    var key: PreparedSendKey { .init(room: roomID, sender: senderID, message: operationID) }
    init(_ value: V2DurableSendBatchPermanentReceipt) throws {
        guard case .room(let room) = value.receipt.identity.scope, value.receipt.identity.kind == .sendMessage,
              let roomID=room.uuidValue, let sender=value.receipt.identity.accountID.uuidValue,
              let operation=UUID(uuidString:value.receipt.identity.operation.rawOperationID),
              value.domainFingerprint.version == 3, case .accepted = value.receipt.outcome else {
            throw V2MessageOperationValidationError.invalidReceipt
        }
        self.roomID=roomID;senderID=sender;operationID=operation
        domainFingerprint=value.domainFingerprint.digest;receipt=value.receipt
    }
}


struct V2DurableSendBatchSnapshotRead: Sendable {
    let query: SQLQueryString
    let decode: @Sendable ([any SQLRow]) throws -> V2DurableSendBatchReceiptSnapshot
}
