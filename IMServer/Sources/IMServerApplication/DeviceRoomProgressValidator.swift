import IMCore
import IMServerContracts

/// One-shot current-room authorization for durable progress reporting. A
/// background catch-up needs no live subscription; this grants no content access
/// and the resulting diagnostic cursor is never a room-log retention authority.
public enum DeviceRoomProgressValidationError: Error, Sendable { case temporarilyUnavailable }

public struct DeviceRoomProgressValidator: Sendable {
    private let states: any RoomStateReading
    public init(states: any RoomStateReading) { self.states = states }

    public func validate(userID: UserID, reports: [(RoomID, UInt64)]) async throws -> [DeviceRoomProgress] {
        guard !reports.isEmpty, reports.count <= 64, Set(reports.map { $0.0 }).count == reports.count,
              reports.allSatisfy({ $0.0.uuidValue != nil && $0.1 <= UInt64(Int64.max) }) else {
            throw RoomRecoveryReadError.invalidRequest
        }
        let authorized = try await states.states(roomIDs: reports.map { $0.0 }, actorUserID: userID)
        return try reports.map { room, sequence in
            switch authorized[room] {
            case .state(let state):
                guard state.roomID == room else { throw RoomRecoveryReadError.corruptPersistence }
                return try .init(roomID: room, appliedThrough: sequence, authorizedHighWatermark: state.head)
            case .unavailable: throw RoomRecoveryReadError.invalidCursor
            case .retry: throw DeviceRoomProgressValidationError.temporarilyUnavailable
            case nil: throw RoomRecoveryReadError.corruptPersistence
            }
        }
    }
}
