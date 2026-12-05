import IMCore

public enum RoomLatestVisibleResult: Equatable, Sendable {
    case snapshot(RoomLatestVisible)
    case unavailable
    case retry
}

public protocol RoomLatestVisibleReading: Sendable {
    func latestVisible(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomLatestVisibleResult]
}
