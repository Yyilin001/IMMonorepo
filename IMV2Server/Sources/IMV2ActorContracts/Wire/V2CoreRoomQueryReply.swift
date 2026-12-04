import IMV2Core

/// Network reply carries only the authenticated query and its outcome. The
/// storage epoch and execution pin are checked together inside the Core.
public struct V2CoreRoomQueryReply: Codable, Equatable, Sendable {
    public enum Outcome: Codable, Equatable, Sendable {
        case result(V2RoomResponse)
        case failure(V2RoomCallFailure)
    }
    public let query: V2ActorRoomRecoveryItemQuery
    public let outcome: Outcome
    public init(query: V2ActorRoomRecoveryItemQuery, outcome: Outcome) {
        self.query = query
        self.outcome = outcome
    }
}
