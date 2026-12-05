
/// Network reply carries only the authenticated query and its outcome. The
/// storage epoch and execution pin are checked together inside the Core.
public struct CoreRoomQueryReply: Codable, Equatable, Sendable {
    public enum Outcome: Codable, Equatable, Sendable {
        case result(RoomResponse)
        case failure(RoomCallFailure)
    }
    public let query: ActorRoomRecoveryItemQuery
    public let outcome: Outcome
    public init(query: ActorRoomRecoveryItemQuery, outcome: Outcome) {
        self.query = query
        self.outcome = outcome
    }
}
