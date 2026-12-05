import IMServerContracts
import Foundation
import IMCore

/// Executes a proven direct-room operation against its owner. Receipt lookup,
/// pair locks, authority reads and proof writes remain one store operation.
public protocol DirectRoomBootstrapExecuting: Sendable {
    func submitDirectRoomOperation(_ command: DirectRoomOperationCommand,
        roomID: RoomID, roomShardID: String, capacityProfile: CapacityProfile,
        now: Date) async throws -> DirectRoomOperationResult
    func recoverDirectRoomOperation(_ request: DirectRoomOperationRecoveryRequest,
        now: Date) async throws -> DirectRoomOperationResult
}

/// Staging and final creation retain their existing owner transactions and
/// persisted operation identity in the concrete adapter.
public protocol GroupRoomBootstrapExecuting: Sendable {
    func stageControlValidatedAudience(intent: GroupRoomCreationIntent,
        page: GroupRoomCreationManifestPage, now: Date) async throws
    func createProvenGroup(intent: GroupCreationIntent, placement: GroupRoomCreationIntent,
        capacityProfile: CapacityProfile, now: Date) async throws -> GroupCreationOperationResult
}
