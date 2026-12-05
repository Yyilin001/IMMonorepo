import IMServerContracts
import Foundation
import IMActorContracts
import IMCore

/// 源导出准备通过 RoomRef 进行；持久化投递仍由工作器负责，
/// 不会在目标 I/O 期间一直占用源房间轮次。
public struct ActorCrossOwnerForwardService: CrossOwnerForwarding {
    private let shardID: String
    private let receipts: any ForwardReceiptReading
    private let jobs: any ForwardDeliveryStatusReading
    private let sourceCommand: @Sendable (RoomForwardCommand, ContinuousClock.Instant) async throws -> RoomForwardResult
    private let deadline: @Sendable () -> ContinuousClock.Instant

    public init(shardID: String, receipts: any ForwardReceiptReading, jobs: any ForwardDeliveryStatusReading,
                sourceCommand: @escaping @Sendable (RoomForwardCommand, ContinuousClock.Instant) async throws -> RoomForwardResult,
                deadline: @escaping @Sendable () -> ContinuousClock.Instant) throws {
        guard !shardID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ForwardDeliveryError.invalidConfiguration
        }
        self.shardID = shardID
        self.receipts = receipts
        self.jobs = jobs
        self.sourceCommand = sourceCommand
        self.deadline = deadline
    }

    public func forward(actor: UserID, operation: MessageForwardOperationID,
                        source: ForwardMessageReference, sourceRoute: RoomShardRoute,
                        target: RoomID, targetRoute: RoomShardRoute) async throws -> CrossOwnerForwardOutcome {
        try await forward(actor: actor, operation: operation, source: source,
            sourceRoute: sourceRoute, target: target, targetRoute: targetRoute,
            deadline: deadline())
    }

    public func forward(actor: UserID, operation: MessageForwardOperationID,
                        source: ForwardMessageReference, sourceRoute: RoomShardRoute,
                        target: RoomID, targetRoute: RoomShardRoute,
                        deadline operationDeadline: ContinuousClock.Instant) async throws -> CrossOwnerForwardOutcome {
        guard ContinuousClock().now < operationDeadline else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        guard sourceRoute.shardID == shardID else {
            throw RoomShardStorageRegistryError.unknownShardID
        }
        let request = ActorPrepareForwardExportWire(actorUserID: actor,
            operationID: operation, source: source, targetRoomID: target,
            targetShardID: targetRoute.shardID, targetEpoch: targetRoute.epoch)
        let export: ForwardExport
        do {
            // Replay validates the original source fingerprint too. Its
            // business failures use the same result mapping as preparation.
            if let prior = try await receipts.terminalStatus(actor: actor,
                operation: operation, source: source, target: target) {
                return try completed(prior, source: source.messageID, target: target)
            }
            switch try await sourceCommand(.prepareExport(request), operationDeadline) {
            case .preparedExport(let value): export = try value.toDomain()
            case .terminalExport(let value):
                return try completed(value.toDomain(), source: source.messageID, target: target)
            default: throw ForwardExportError.corruptPersistenceState
            }
        } catch ForwardExportError.sourceUnavailable {
            return try failed("NOT_FOUND", source: source.messageID, target: target)
        } catch ForwardExportError.sourceChanged {
            return try failed("SOURCE_CHANGED", source: source.messageID, target: target)
        } catch ForwardExportError.mediaUnavailable {
            return try failed("MEDIA_UNAVAILABLE", source: source.messageID, target: target)
        } catch ForwardExportError.idempotencyConflict {
            return try failed("IDEMPOTENCY_CONFLICT", source: source.messageID, target: target)
        } catch ForwardExportError.invalidRequest {
            return try failed("INVALID_ARGUMENT", source: source.messageID, target: target)
        } catch ForwardExportError.capacityExceeded {
            return .pending(paused: false)
        }
        if let result = try await receipts.status(exportID: export.intent.exportID) {
            return try completed(result, source: source.messageID, target: target)
        }
        return .pending(paused: try await jobs.isPaused(exportID: export.intent.exportID))
    }

    private func completed(_ value: ForwardImportOutcome,
                           source: MessageID, target: RoomID) throws -> CrossOwnerForwardOutcome {
        switch value {
        case .accepted(let id, let sequence):
            return .completed(try .init(sourceMessageID: source, targetRoomID: target,
                messageID: id, roomSequence: sequence, errorCode: nil))
        case .rejected(let code): return try failed(code, source: source, target: target)
        case .pending: throw ForwardExportError.corruptPersistenceState
        }
    }

    private func failed(_ code: String, source: MessageID,
                        target: RoomID) throws -> CrossOwnerForwardOutcome {
        .completed(try .init(sourceMessageID: source, targetRoomID: target,
            messageID: nil, roomSequence: nil, errorCode: code))
    }
}
