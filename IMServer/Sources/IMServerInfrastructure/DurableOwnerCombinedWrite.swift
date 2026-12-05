import IMCore
import IMServerContracts
import Foundation

/// Protocol envelopes are derived from the same reduced message outcomes
/// before SQL dispatch. Only minimal completion columns are persisted.
struct DurableOwnerCombinedWrite: Sendable {
    let commands: [MessageSendOperationCommand]
    let resolvedAtMilliseconds: UInt64

    func receipts(for appends: [PreparedDirectRoomLogAppend]) throws -> [DurableSendBatchPermanentReceipt] {
        try appends.map { try receipt(for: $0) }
    }

    func receipt(for append: PreparedDirectRoomLogAppend) throws -> DurableSendBatchPermanentReceipt {
        guard commands.indices.contains(append.originalIndex),
              let accepted = append.commit.outcome.acceptanceReceipt else {
            throw MessageOperationValidationError.invalidReceipt
        }
        let command = commands[append.originalIndex]
        guard command.command == append.request.command else {
            throw MessageOperationValidationError.invalidReceipt
        }
        let receipt = try MessageSendOperationReceipt(identity: command.identity, fingerprint: command.fingerprint,
            outcome: .accepted(.init(messageID: accepted.messageID, roomSequence: accepted.roomSequence)),
            resolvedAtMilliseconds: resolvedAtMilliseconds)
        return .init(receipt: receipt, domainFingerprint: command.command.fingerprint)
    }
}
