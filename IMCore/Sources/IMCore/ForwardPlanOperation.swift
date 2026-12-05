import Foundation

public enum ForwardPlanValidationError: Error, Equatable, Sendable { case invalidPlan, invalidReceipt, invalidProgress }

public struct ForwardPlanOperationCommand: Codable, Equatable, Sendable {
    public let actorUserID: UserID
    public let command: ForwardMessagesCommand
    public let firstSubmissionDeadlineMilliseconds: UInt64
    public init(actorUserID: UserID, command: ForwardMessagesCommand, firstSubmissionDeadlineMilliseconds: UInt64) throws {
        try validateMessageOperationDeadline(firstSubmissionDeadlineMilliseconds)
        _ = try OperationIdentity(accountID: actorUserID, scope: .account(actorUserID), operation: .forwardMessage(command.operationID))
        self.actorUserID = actorUserID
        self.command = command
        self.firstSubmissionDeadlineMilliseconds = firstSubmissionDeadlineMilliseconds
    }
    public static let sourcesPerChild = 20
    public var operationID: MessageForwardOperationID { command.operationID }
    public var childCount: UInt64 { UInt64((command.sources.count + Self.sourcesPerChild - 1) / Self.sourcesPerChild * command.targetRoomIDs.count) }
    public var identity: OperationIdentity { get throws {
        try .init(accountID: actorUserID, scope: .account(actorUserID), operation: .forwardMessage(operationID))
    } }
    public var fingerprint: OperationFingerprint { get throws {
        try .init(kind: .forwardMessage, fields: [
            .init("identity", .text(identity.storageKey)),
            .init("sources", .orderedText(command.sources.flatMap { [$0.roomID.rawValue, $0.messageID.rawValue, String($0.revision.rawValue)] })),
            .init("targets", .orderedText(command.targetRoomIDs.map(\.rawValue))),
            .init("sourcesPerChild", .unsigned(UInt64(Self.sourcesPerChild))),
            .init("firstSubmissionDeadline", .unsigned(firstSubmissionDeadlineMilliseconds))
        ])
    } }
    public func childCommand(index: UInt64) throws -> ForwardMessagesCommand {
        guard index < childCount else { throw ForwardPlanValidationError.invalidPlan }
        let offset = Int(index) / command.targetRoomIDs.count * Self.sourcesPerChild
        return try .init(operationID: ForwardChunkIdentity.operationID(planID: operationID, chunkIndex: index),
            sources: Array(command.sources[offset..<min(offset + Self.sourcesPerChild, command.sources.count)]),
            targetRoomIDs: [command.targetRoomIDs[Int(index) % command.targetRoomIDs.count]])
    }
    private enum CodingKeys: String, CodingKey { case actorUserID, command, firstSubmissionDeadlineMilliseconds }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(actorUserID: v.decode(UserID.self, forKey: .actorUserID), command: v.decode(ForwardMessagesCommand.self, forKey: .command), firstSubmissionDeadlineMilliseconds: v.decode(UInt64.self, forKey: .firstSubmissionDeadlineMilliseconds))
    }
}

public enum ForwardPlanItemRejection: String, Codable, Equatable, Sendable {
    case sourceUnavailable, sourceRevisionConflict, permissionDenied, targetUnavailable
    case resourceUnavailable, contentRejected, capacityExceeded, closedBeforeExecution, identityConflict
}
public enum ForwardPlanItemOutcome: Codable, Equatable, Sendable {
    case accepted(MessageOperationAcceptance), rejected(ForwardPlanItemRejection)
}
public struct ForwardPlanItemResult: Codable, Equatable, Sendable {
    public let sourceMessageID: MessageID
    public let targetRoomID: RoomID
    public let outcome: ForwardPlanItemOutcome
    public init(sourceMessageID: MessageID, targetRoomID: RoomID, outcome: ForwardPlanItemOutcome) throws {
        self.sourceMessageID = sourceMessageID
        self.targetRoomID = targetRoomID
        self.outcome = outcome
    }
    private enum CodingKeys: String, CodingKey { case sourceMessageID, targetRoomID, outcome }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(sourceMessageID: v.decode(MessageID.self, forKey: .sourceMessageID), targetRoomID: v.decode(RoomID.self, forKey: .targetRoomID), outcome: v.decode(ForwardPlanItemOutcome.self, forKey: .outcome))
    }
}

public enum ForwardPlanChildOutcome: Codable, Equatable, Sendable {
    case completed([ForwardPlanItemResult]), cancelledBeforeStart
}
public struct ForwardPlanChildReceipt: Codable, Equatable, Sendable {
    public let parentIdentity: OperationIdentity
    public let parentFingerprint: OperationFingerprint
    public let index: UInt64
    public let operationID: MessageForwardOperationID
    public let outcome: ForwardPlanChildOutcome
    public let resolvedAtMilliseconds: UInt64
    public init(parentIdentity: OperationIdentity, parentFingerprint: OperationFingerprint, index: UInt64, operationID: MessageForwardOperationID, outcome: ForwardPlanChildOutcome, resolvedAtMilliseconds: UInt64) throws {
        guard parentIdentity.kind == .forwardMessage, case .account = parentIdentity.scope,
              case .forwardMessage(let planID) = parentIdentity.operation, index < 50,
              operationID == (try ForwardChunkIdentity.operationID(planID: planID, chunkIndex: index)),
              resolvedAtMilliseconds > 0, resolvedAtMilliseconds <= UInt64(Int64.max) else { throw ForwardPlanValidationError.invalidReceipt }
        if case .completed(let items) = outcome {
            guard !items.isEmpty, items.count <= 20,
                  Set(items.map(\.sourceMessageID)).count == items.count,
                  Set(items.map(\.targetRoomID)).count == 1 else { throw ForwardPlanValidationError.invalidReceipt }
        }
        self.parentIdentity = parentIdentity
        self.parentFingerprint = parentFingerprint
        self.index = index
        self.operationID = operationID
        self.outcome = outcome
        self.resolvedAtMilliseconds = resolvedAtMilliseconds
    }
    public func validates(command: ForwardPlanOperationCommand) -> Bool {
        guard parentIdentity == (try? command.identity), parentFingerprint == (try? command.fingerprint),
              let child = try? command.childCommand(index: index), operationID == child.operationID else { return false }
        if case .completed(let items) = outcome {
            return items.count == child.sources.count && zip(items, child.sources).allSatisfy {
                $0.0.sourceMessageID == $0.1.messageID && $0.0.targetRoomID == child.targetRoomIDs[0]
            }
        }
        return true
    }
    private enum CodingKeys: String, CodingKey { case parentIdentity, parentFingerprint, index, operationID, outcome, resolvedAtMilliseconds }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(parentIdentity: v.decode(OperationIdentity.self, forKey: .parentIdentity), parentFingerprint: v.decode(OperationFingerprint.self, forKey: .parentFingerprint), index: v.decode(UInt64.self, forKey: .index), operationID: v.decode(MessageForwardOperationID.self, forKey: .operationID), outcome: v.decode(ForwardPlanChildOutcome.self, forKey: .outcome), resolvedAtMilliseconds: v.decode(UInt64.self, forKey: .resolvedAtMilliseconds))
    }
}

public enum ForwardPlanChildState: Codable, Equatable, Sendable {
    case pending
    /// The durable owner handoff has been admitted; cancellation cannot claim it never started.
    case processing
    case resolved(ForwardPlanChildReceipt)
}
public struct ForwardPlanChildProgress: Codable, Equatable, Sendable {
    public let index: UInt64
    public let operationID: MessageForwardOperationID
    public let state: ForwardPlanChildState
    public init(index: UInt64, operationID: MessageForwardOperationID, state: ForwardPlanChildState) throws {
        guard index < 50 else { throw ForwardPlanValidationError.invalidProgress }
        if case .resolved(let receipt) = state {
            guard receipt.index == index, receipt.operationID == operationID else { throw ForwardPlanValidationError.invalidProgress }
        }
        self.index = index
        self.operationID = operationID
        self.state = state
    }
    private enum CodingKeys: String, CodingKey { case index, operationID, state }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(index: v.decode(UInt64.self, forKey: .index), operationID: v.decode(MessageForwardOperationID.self, forKey: .operationID), state: v.decode(ForwardPlanChildState.self, forKey: .state))
    }
}

public enum ForwardPlanExecutionState: String, Codable, Equatable, Sendable { case waitingToStart, processing, cancelling, completed }

public struct ForwardPlanProgress: Codable, Equatable, Sendable {
    public let identity: OperationIdentity
    public let fingerprint: OperationFingerprint
    public let executionState: ForwardPlanExecutionState
    public let children: [ForwardPlanChildProgress]
    public init(identity: OperationIdentity, fingerprint: OperationFingerprint, executionState: ForwardPlanExecutionState, children: [ForwardPlanChildProgress]) throws {
        guard identity.kind == .forwardMessage, case .account = identity.scope,
              !children.isEmpty, children.count <= 50,
              children.enumerated().allSatisfy({ $0.element.index == UInt64($0.offset) }) else { throw ForwardPlanValidationError.invalidProgress }
        if executionState == .completed {
            guard children.allSatisfy({ if case .resolved = $0.state { true } else { false } }) else { throw ForwardPlanValidationError.invalidProgress }
        }
        if executionState == .waitingToStart {
            guard children.allSatisfy({ $0.state == .pending }) else { throw ForwardPlanValidationError.invalidProgress }
        }
        self.identity = identity
        self.fingerprint = fingerprint
        self.executionState = executionState
        self.children = children
    }
    public func validates(command: ForwardPlanOperationCommand) -> Bool {
        guard identity == (try? command.identity), fingerprint == (try? command.fingerprint),
              children.count == Int(command.childCount) else { return false }
        guard children.allSatisfy({ child in
            guard let frozen = try? command.childCommand(index: child.index), frozen.operationID == child.operationID else { return false }
            if case .resolved(let receipt) = child.state { return receipt.validates(command: command) }
            return true
        }) else { return false }
        var messages = Set<MessageID>(), sequences = Set<String>()
        for child in children {
            if case .resolved(let receipt) = child.state, case .completed(let items) = receipt.outcome {
                for item in items {
                    if case .accepted(let proof) = item.outcome {
                        guard messages.insert(proof.messageID).inserted,
                              sequences.insert(item.targetRoomID.rawValue + "/" + String(proof.roomSequence)).inserted else { return false }
                    }
                }
            }
        }
        return true
    }
    /// A newer query cannot erase or replace an already verified original child result.
    public func canAdvance(from old: Self, command: ForwardPlanOperationCommand) -> Bool {
        guard validates(command: command), old.validates(command: command) else { return false }
        if old.executionState == .completed && executionState != .completed { return false }
        if old.executionState == .cancelling && ![.cancelling, .completed].contains(executionState) { return false }
        if old.executionState == .processing && executionState == .waitingToStart { return false }
        return zip(old.children, children).allSatisfy { before, after in
            switch before.state {
            case .resolved: return before.state == after.state
            case .processing:
                if after.state == .pending { return false }
                if case .resolved(let receipt) = after.state, case .cancelledBeforeStart = receipt.outcome { return false }
                return true
            case .pending: return true
            }
        }
    }
    private enum CodingKeys: String, CodingKey { case identity, fingerprint, executionState, children }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(identity: v.decode(OperationIdentity.self, forKey: .identity), fingerprint: v.decode(OperationFingerprint.self, forKey: .fingerprint), executionState: v.decode(ForwardPlanExecutionState.self, forKey: .executionState), children: v.decode([ForwardPlanChildProgress].self, forKey: .children))
    }
}

public struct ForwardPlanCompletionSummary: Codable, Equatable, Sendable {
    public let childCount: UInt64
    public let succeededItemCount: UInt64
    public let rejectedItemCount: UInt64
    public let cancelledItemCount: UInt64
    public let resultDigest: Data
    public init(childCount: UInt64, succeededItemCount: UInt64, rejectedItemCount: UInt64, cancelledItemCount: UInt64, resultDigest: Data) throws {
        guard childCount > 0, childCount <= 50, succeededItemCount <= 1000,
              rejectedItemCount <= 1000, cancelledItemCount <= 1000,
              succeededItemCount + rejectedItemCount + cancelledItemCount > 0,
              succeededItemCount + rejectedItemCount + cancelledItemCount <= 1000,
              resultDigest.count == 32 else { throw ForwardPlanValidationError.invalidReceipt }
        self.childCount = childCount
        self.succeededItemCount = succeededItemCount
        self.rejectedItemCount = rejectedItemCount
        self.cancelledItemCount = cancelledItemCount
        self.resultDigest = resultDigest
    }
    public static func derive(command: ForwardPlanOperationCommand, progress: ForwardPlanProgress) throws -> Self {
        guard progress.validates(command: command), progress.executionState == .completed else { throw ForwardPlanValidationError.invalidProgress }
        var succeeded: UInt64 = 0, rejected: UInt64 = 0, cancelled: UInt64 = 0
        var ordered: [String] = []
        for child in progress.children {
            guard case .resolved(let receipt) = child.state else { throw ForwardPlanValidationError.invalidProgress }
            ordered += [String(child.index), child.operationID.rawValue]
            switch receipt.outcome {
            case .cancelledBeforeStart:
                ordered.append("cancelledBeforeStart")
                cancelled += UInt64(try command.childCommand(index: child.index).sources.count)
            case .completed(let items):
                ordered.append("completed")
                ordered.append(String(items.count))
                for item in items {
                    ordered += [item.sourceMessageID.rawValue, item.targetRoomID.rawValue]
                    switch item.outcome {
                    case .accepted(let proof):
                        succeeded += 1
                        ordered += ["accepted", proof.messageID.rawValue, String(proof.roomSequence)]
                    case .rejected(let reason):
                        rejected += 1
                        ordered += ["rejected", reason.rawValue]
                    }
                }
            }
        }
        let digest = try OperationFingerprint(kind: .forwardMessage, fields: [
            .init("identity", .text(command.identity.storageKey)),
            .init("manifestFingerprint", .bytes(command.fingerprint.digest)),
            .init("orderedResults", .orderedText(ordered))]).digest
        return try .init(childCount: command.childCount, succeededItemCount: succeeded,
            rejectedItemCount: rejected, cancelledItemCount: cancelled, resultDigest: digest)
    }
    private enum CodingKeys: String, CodingKey { case childCount, succeededItemCount, rejectedItemCount, cancelledItemCount, resultDigest }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(childCount: v.decode(UInt64.self, forKey: .childCount), succeededItemCount: v.decode(UInt64.self, forKey: .succeededItemCount), rejectedItemCount: v.decode(UInt64.self, forKey: .rejectedItemCount), cancelledItemCount: v.decode(UInt64.self, forKey: .cancelledItemCount), resultDigest: v.decode(Data.self, forKey: .resultDigest))
    }
}

public enum ForwardPlanRejection: String, Codable, Equatable, Sendable { case expiredUnsubmitted }
public enum ForwardPlanTerminalOutcome: Codable, Equatable, Sendable {
    case completed(ForwardPlanCompletionSummary), rejected(ForwardPlanRejection), closedBeforeStart
}
public struct ForwardPlanReceipt: Codable, Equatable, Sendable {
    public let identity: OperationIdentity
    public let fingerprint: OperationFingerprint
    public let outcome: ForwardPlanTerminalOutcome
    public let resolvedAtMilliseconds: UInt64
    public init(identity: OperationIdentity, fingerprint: OperationFingerprint, outcome: ForwardPlanTerminalOutcome, resolvedAtMilliseconds: UInt64) throws {
        guard identity.kind == .forwardMessage, case .account = identity.scope,
              resolvedAtMilliseconds > 0, resolvedAtMilliseconds <= UInt64(Int64.max) else { throw ForwardPlanValidationError.invalidReceipt }
        self.identity = identity
        self.fingerprint = fingerprint
        self.outcome = outcome
        self.resolvedAtMilliseconds = resolvedAtMilliseconds
    }
    public func validates(command: ForwardPlanOperationCommand) -> Bool {
        identity == (try? command.identity) && fingerprint == (try? command.fingerprint)
    }
    private enum CodingKeys: String, CodingKey { case identity, fingerprint, outcome, resolvedAtMilliseconds }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(identity: v.decode(OperationIdentity.self, forKey: .identity), fingerprint: v.decode(OperationFingerprint.self, forKey: .fingerprint), outcome: v.decode(ForwardPlanTerminalOutcome.self, forKey: .outcome), resolvedAtMilliseconds: v.decode(UInt64.self, forKey: .resolvedAtMilliseconds))
    }
}

public struct ForwardPlanResolvedResult: Codable, Equatable, Sendable {
    public let receipt: ForwardPlanReceipt
    public let progress: ForwardPlanProgress
    public init(receipt: ForwardPlanReceipt, progress: ForwardPlanProgress) throws {
        guard receipt.identity == progress.identity, receipt.fingerprint == progress.fingerprint,
              progress.executionState == .completed else { throw ForwardPlanValidationError.invalidReceipt }
        self.receipt = receipt
        self.progress = progress
    }
    public func validates(command: ForwardPlanOperationCommand) -> Bool {
        guard receipt.validates(command: command), progress.validates(command: command),
              progress.executionState == .completed else { return false }
        switch receipt.outcome {
        case .completed(let summary): return summary == (try? ForwardPlanCompletionSummary.derive(command: command, progress: progress))
        case .closedBeforeStart, .rejected:
            return progress.children.allSatisfy { if case .resolved(let result) = $0.state,
                case .cancelledBeforeStart = result.outcome { true } else { false } }
        }
    }
    private enum CodingKeys: String, CodingKey { case receipt, progress }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(receipt: v.decode(ForwardPlanReceipt.self, forKey: .receipt), progress: v.decode(ForwardPlanProgress.self, forKey: .progress))
    }
}

public enum ForwardPlanRecoveryAction: String, Codable, Equatable, Sendable { case query, closeIfUnstarted, cancelRemaining }

/// Recovery carries the original frozen manifest: a digest alone cannot enumerate
/// children when closing a parent that never reached the server. HTTP caps this at 64 KiB.
public struct ForwardPlanRecoveryRequest: Codable, Equatable, Sendable {
    public let command: ForwardPlanOperationCommand
    public let action: ForwardPlanRecoveryAction
    public var identity: OperationIdentity { get throws { try command.identity } }
    public var fingerprint: OperationFingerprint { get throws { try command.fingerprint } }
    public init(command: ForwardPlanOperationCommand, action: ForwardPlanRecoveryAction) throws {
        _ = try command.identity
        self.command = command; self.action = action
    }
    private enum CodingKeys: String, CodingKey { case command, action }
    public init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(command: v.decode(ForwardPlanOperationCommand.self, forKey: .command),
                      action: v.decode(ForwardPlanRecoveryAction.self, forKey: .action))
    }
}

/// Only bound original receipts are terminal evidence; progress carries independently validated child proofs.
public enum ForwardPlanRecoveryResult: Codable, Equatable, Sendable {
    case receipt(ForwardPlanResolvedResult), processing(ForwardPlanProgress)
    case deferred(MessageOperationRetryHint), unresolved, fingerprintConflict
}
