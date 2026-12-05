import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

public struct RoomMessagingExecutor: Sendable {
    public let token: RoomActivationToken
    private let persistence: any RoomMessagingPersisting
    private let limits: MessageCommandLimits

    package init(token: RoomActivationToken, persistence: any RoomMessagingPersisting,
         limits: MessageCommandLimits, maximumEditBytes: Int) throws {
        guard maximumEditBytes > 0 else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        self.token = token
        self.persistence = persistence
        self.limits = limits
    }

    public func execute(_ command: RoomMessagingCommand) async throws -> RoomMessagingResult {
        guard command.roomID == token.roomID else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        do {
            if case .sendOperation(let value) = command,
               value.command.text.utf8.count > limits.maxUTF8Bytes {
                throw RoomCallFailure.notAccepted(.invalidRequest)
            }
            return try await persistence.execute(command)
        } catch {
            if let failure = ActorMessagingErrorWire(domainError: error) { return .failure(failure) }
            throw error
        }
    }

    public func executeSendOperationBatch(_ commands: [MessageSendOperationCommand]) async throws -> [RoomMessagingResult] {
        let prepared = try await prepareBatch(commands, deadline: nil)
        return try await prepared.execute()
    }

    /// Validation and control preparation happen before owner-write admission.
    /// The returned capability retains per-command validation positions while
    /// the store rechecks current authority in the owner transaction.
    public func prepareSendOperationBatch(_ commands: [MessageSendOperationCommand],
                                         deadline: ContinuousClock.Instant) async throws -> PreparedRoomSendOperationBatch {
        try await prepareBatch(commands, deadline: deadline)
    }

    private struct OperationKey: Hashable {
        let sender: UserID
        let operation: ClientMessageID
    }

    private func prepareBatch(_ commands: [MessageSendOperationCommand],
                              deadline: ContinuousClock.Instant?) async throws -> PreparedRoomSendOperationBatch {
        SendPathTrace.current?.mark("messaging_prepare_enter")
        guard !commands.isEmpty, commands.allSatisfy({ $0.command.roomID == token.roomID }) else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        var validationResults = Array<RoomMessagingResult?>(repeating: nil, count: commands.count)
        var eligible: [MessageSendOperationCommand] = []
        var positions: [(output: Int, submission: Int)] = []
        var lastForOperation: [OperationKey: Int] = [:]
        for (index, command) in commands.enumerated() {
            if command.command.text.utf8.count > limits.maxUTF8Bytes {
                validationResults[index] = .failure(.sendValidation(.invalidTextLength))
                continue
            }
            // Budget the original requests even when one submission can serve several callers.
            guard positions.count < 256 else { throw RoomCallFailure.notAccepted(.invalidRequest) }
            if commands.count > 1 {
                // The activation has already checked the room. Keep a changed payload or
                // first-submission deadline in FIFO order for the durable arbiter.
                let key = OperationKey(sender: command.command.senderUserID, operation: command.command.clientMessageID)
                if let prior = lastForOperation[key], try eligible[prior].fingerprint == command.fingerprint {
                    positions.append((index, prior))
                    continue
                }
                lastForOperation[key] = eligible.count
            }
            positions.append((index, eligible.count))
            eligible.append(command)
        }
        let prepared = eligible.isEmpty ? nil : try await persistence.prepareSendOperationBatch(eligible, deadline: deadline)
        let fixedResults = validationResults
        let destinations = positions
        let submissionCount = eligible.count
        return .init {
            var output = fixedResults
            if let prepared {
                let results = try await prepared.execute()
                guard results.count == submissionCount else { throw RoomCallFailure.outcomeUnknown }
                for position in destinations { output[position.output] = results[position.submission] }
            }
            return try output.map {
                guard let result = $0 else { throw RoomCallFailure.outcomeUnknown }
                return result
            }
        }
    }
}

/// Room ownership spans preparation and execution. SQL capacity is acquired only
/// by the actual reader or write dispatcher, without a second admission wrapper.
package func executePreparedRoomSendOperationBatch(
    prepare: @Sendable () async throws -> PreparedRoomSendOperationBatch
) async throws -> [RoomMessagingResult] {
    SendPathTrace.current?.mark("prepared_batch_enter")
    let prepared: PreparedRoomSendOperationBatch
    do {
        prepared = try await prepare()
    } catch {
        // No message execution capability has run. A failed preparation read
        // cannot make the message commit uncertain or poison the room lane.
        // Preserve proven authority failures so stale activations still retire.
        let completion: RoomTransactionCompletion<Void> = roomDomainCompletion(error)
        if case .rolledBack(let reason) = completion {
            throw RoomCallFailure.notAccepted(reason)
        }
        if error is CancellationError || Task.isCancelled {
            throw RoomCallFailure.notAccepted(.cancelled)
        }
        throw RoomCallFailure.notAccepted(.unavailable)
    }
    SendPathTrace.current?.mark("prepared_batch_ready")
    // Once execution begins, unknown outcomes must retain recovery semantics.
    return try await prepared.execute()
}
