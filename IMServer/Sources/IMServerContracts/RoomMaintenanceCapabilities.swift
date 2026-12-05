import Foundation
import IMActorContracts
import IMCore

/// Window mode releases readers after their grace window; permanent mode
/// includes all historical readers when choosing the trim floor.
public enum RoomLogRetentionMode: String, Equatable, Sendable {
    case window
    case permanent
}

package protocol RoomMaintenancePersisting: Sendable {
    func execute(_ command: RoomMaintenanceCommand,
                 token: RoomActivationToken, now: Date) async throws -> RoomMaintenanceResult
}

public enum RoomMaintenanceError: Error, Equatable, Sendable {
    case unexpectedResult
}

public protocol RoomMaintenanceScanning: Sendable {
    func retentionCandidates(limit: Int) async throws -> [RoomID]
    func bookkeepingCandidates(limit: Int, now: Date, retention: TimeInterval, idempotencyRetention: TimeInterval) async throws -> [RoomID]
}

public protocol RoomMaintenanceInvoking: Sendable {
    func invoke(_ command: RoomMaintenanceCommand,
                deadline: ContinuousClock.Instant) async throws -> RoomMaintenanceResult
}

public struct RoomActorMaintenanceReport: Equatable, Sendable {
    public let scannedRooms: Int
    public let advancedFloors: Int
    public let deletedEvents: Int
    public let deletedReviewJobs: Int
    public let deletedOperationRows: Int

    public init(scannedRooms: Int, advancedFloors: Int = 0, deletedEvents: Int = 0,
                deletedReviewJobs: Int = 0, deletedOperationRows: Int = 0) {
        self.scannedRooms = scannedRooms
        self.advancedFloors = advancedFloors
        self.deletedEvents = deletedEvents
        self.deletedReviewJobs = deletedReviewJobs
        self.deletedOperationRows = deletedOperationRows
    }
}
