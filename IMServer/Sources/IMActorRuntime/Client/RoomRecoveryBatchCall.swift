import Foundation
import IMActorContracts

/// Local-only absolute budgets. The signed transport encodes only the remaining
/// common budget, after its actual dispatch admission has completed.
public struct RoomRecoveryBatchCallItem: Sendable {
    public let token: RoomActivationToken
    public let query: ActorRoomRecoveryItemQuery
    public let deadline: ContinuousClock.Instant
    public init(token: RoomActivationToken, query: ActorRoomRecoveryItemQuery,
                deadline: ContinuousClock.Instant) {
        self.token = token; self.query = query; self.deadline = deadline
    }
}

struct RoomRecoveryRetainedItem: Encodable, Sendable {
    let token: RoomActivationToken
    let query: ActorRoomRecoveryItemQuery
}

public struct RoomRecoveryBatchCallOutcome: Codable, Equatable, Sendable {
    public let token: RoomActivationToken
    public let query: ActorRoomRecoveryItemQuery
    public let outcome: CoreRoomQueryReply.Outcome
    public init(token: RoomActivationToken, query: ActorRoomRecoveryItemQuery,
                outcome: CoreRoomQueryReply.Outcome) {
        self.token = token
        self.query = query
        self.outcome = outcome
    }
}

/// Includes resolution failures without inventing a physical activation token.
public struct RoomRecoveryQueryOutcome: Sendable {
    public let query: ActorRoomRecoveryItemQuery
    public let result: Result<RoomResponse, RoomCallFailure>
    public init(query: ActorRoomRecoveryItemQuery, result: Result<RoomResponse, RoomCallFailure>) {
        self.query = query; self.result = result
    }
}
