import Foundation

/// A publication was rejected by a known bounded capacity gate. This does not
/// classify transport failures, retired routes, or unknown delivery outcomes.
public enum RealtimePublicationBackpressure: Error, Equatable, Sendable {
    case globalRPCs, peerRPCs, receiverQueue
}

public enum RealtimeDirectoryError: Error, Equatable, Sendable {
    case invalidInput, corruptPersistenceState, capacityExceeded, incarnationConflict, authorityLost, revisionConflict, wrongOwner
}

public struct UserSyncWake: Equatable, Sendable {
    public let userID: String
    public let highWatermark: UInt64
    public init(userID: String, highWatermark: UInt64) { self.userID = userID; self.highWatermark = highWatermark }
}
public struct UserSyncWakeLease: Equatable, Sendable {
    public let wake: UserSyncWake
    public let revision: Int64
    public let claimToken: UUID
    public let attempt: Int
    public init(wake: UserSyncWake, revision: Int64, claimToken: UUID, attempt: Int) {
        self.wake = wake; self.revision = revision; self.claimToken = claimToken; self.attempt = attempt
    }
}
public protocol UserSyncWakeStore: Sendable {
    func claimPending(now: Date, leaseDuration: TimeInterval, limit: Int) async throws -> [UserSyncWakeLease]
    /// Confirm at most 32 accepted hints with their original revision/token fences.
    func markPublished(_ leases: [UserSyncWakeLease]) async throws
    func scheduleRetry(_ lease: UserSyncWakeLease, nextAttemptAt: Date) async throws
}
public protocol UserSyncWakePublishing: Sendable {
    func publish(_ wake: UserSyncWake) async throws
}
