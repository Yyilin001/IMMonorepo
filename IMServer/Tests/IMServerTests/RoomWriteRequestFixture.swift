import IMServerContracts
import IMServerInfrastructure

extension PostgresRoomWriteStore {
    /// Test convenience; calls the persistent boundary without a scheduling layer.
    func accept(_ request: RoomWriteRequest) async throws -> SendMessageOutcome {
        try await accept(command: request.command, capacityProfile: request.capacityProfile,
            identifiers: request.identifiers, now: request.now)
    }
}
