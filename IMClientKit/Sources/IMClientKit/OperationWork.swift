import Foundation
import IMCore

public enum OperationWorkError: Error, Equatable, Sendable {
    case invalidRecord, accountMismatch, identityConflict, capacityExceeded
    case dependencyUnavailable, staleClaim, invalidTransition
}

/// Admission limits apply to active semantic payloads, not rebuildable UI caches.
public struct OperationWorkLimits: Sendable {
    public let maximumActiveCount: Int
    public let maximumPayloadBytes: Int64
    public let maximumDependencies: Int
    public init(maximumActiveCount: Int = 2_000, maximumPayloadBytes: Int64 = 32 * 1_024 * 1_024,
                maximumDependencies: Int = 32) {
        precondition(maximumActiveCount > 0 && maximumPayloadBytes > 0 && (0...32).contains(maximumDependencies))
        self.maximumActiveCount = maximumActiveCount
        self.maximumPayloadBytes = maximumPayloadBytes
        self.maximumDependencies = maximumDependencies
    }
}

/// Immutable submission metadata. Domain payloads are inserted in the same SQLite transaction.
struct NewOperationWork: Sendable {
    let id: UUID
    let intentID: UUID
    let identity: OperationIdentity
    let fingerprint: OperationFingerprint
    let orderingKey: String
    let payloadBytes: Int64
    let admissionDeadline: Date?
    let dependencyIDs: [UUID]

    init(id: UUID = UUID(), intentID: UUID, identity: OperationIdentity,
         fingerprint: OperationFingerprint, orderingKey: String, payloadBytes: Int64,
         admissionDeadline: Date?, dependencyIDs: [UUID] = []) throws {
        guard !orderingKey.isEmpty, orderingKey.utf8.count <= 512,
              !orderingKey.unicodeScalars.contains(where: { $0.value < 32 }), payloadBytes >= 0,
              dependencyIDs.count <= 32, Set(dependencyIDs).count == dependencyIDs.count,
              !dependencyIDs.contains(id), admissionDeadline.map({ $0.timeIntervalSince1970.isFinite }) ?? true
        else { throw OperationWorkError.invalidRecord }
        self.id = id; self.intentID = intentID; self.identity = identity; self.fingerprint = fingerprint
        self.orderingKey = orderingKey; self.payloadBytes = payloadBytes
        self.admissionDeadline = admissionDeadline; self.dependencyIDs = dependencyIDs
    }
}

/// A read snapshot never grants permission to send; obtain a durable claim first.
public struct OperationWork: Equatable, Sendable {
    public let id: UUID
    public let intentID: UUID
    public let identity: OperationIdentity
    public let fingerprint: OperationFingerprint
    public let orderingKey: String
    public let localSequence: Int64
    public let execution: OperationExecutionState
    public let scheduling: OperationSchedulingState
    public let submissionStarted: Bool
    public let attemptCount: Int
    public let submissionRoundAttempts: Int
    public let reconciliationRoundAttempts: Int
    public let submissionRoundDeadline: Date?
    public let reconciliationRoundDeadline: Date?
    public let nextAction: OperationWorkAction
    public let nextActionAt: Date
    public let admissionDeadline: Date?
    public let lastErrorCode: String?
    public let revision: Int64
}

public enum OperationWorkAction: String, Equatable, Sendable { case submit, reconcile }

/// Constructed only by the store after its write-ahead transaction commits.
public struct OperationWorkClaim: Sendable {
    public let work: OperationWork
    public let action: OperationWorkAction
    public let ownerID: UUID
    let claimID: UUID
}

public enum OperationWorkClaimResult: Sendable {
    case claimed(OperationWorkClaim)
    case unavailable
    case expiredUnsubmitted
    case needsAttention
}

/// Only a domain adapter that has checked the remote identity, fingerprint and
/// receipt semantics may construct this value. It is not a wire-decoding type.
struct VerifiedOperationOutcome: Sendable {
    let identity: OperationIdentity
    let fingerprint: OperationFingerprint
    let state: OperationExecutionState
    let canonicalReceipt: Data

    init<Receipt: Encodable & Sendable>(identity: OperationIdentity, fingerprint: OperationFingerprint,
                                      state: OperationExecutionState, receipt: Receipt) throws {
        guard [.committed, .rejected, .conflicted, .closed].contains(state) else {
            throw OperationWorkError.invalidTransition
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(receipt)
        guard !bytes.isEmpty, bytes.count <= 65_536 else { throw OperationWorkError.invalidRecord }
        self.identity = identity; self.fingerprint = fingerprint; self.state = state; canonicalReceipt = bytes
    }
}
