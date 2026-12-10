import Foundation
import IMCore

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

public protocol UserSyncWakeStore: Sendable {
    func highWatermark(userID: UserID) async throws -> UInt64
    func highWatermarks(userIDs: [UserID]) async throws -> [UserID: UInt64]
}

public extension UserSyncWakeStore {
    func highWatermark(userID: UserID) async throws -> UInt64 {
        try await highWatermarks(userIDs: [userID])[userID] ?? 0
    }
}

public protocol UserSyncWakePublishing: Sendable {
    func publish(_ wake: UserSyncWake) async throws
    func notifyCommitted(userID: UserID, highWatermark: UInt64) async
    func notifyCommitted(_ wakes: [UserSyncWake]) async
}
