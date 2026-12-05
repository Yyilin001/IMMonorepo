import Foundation
import IMActorContracts

/// Local immutable input created only inside the Host-approved pure-pull
/// callback. It carries no substitute for the PostgreSQL viewer/token fence.
package struct GrantedRoomLogPull: Sendable {
    package let id: UUID
    package let token: RoomActivationToken
    package let query: ActorRoomLogPullWire
    package let callDeadline: ContinuousClock.Instant

    package init(id: UUID = UUID(), token: RoomActivationToken,
                 query: ActorRoomLogPullWire, callDeadline: ContinuousClock.Instant) {
        self.id = id; self.token = token; self.query = query; self.callDeadline = callDeadline
    }
}
