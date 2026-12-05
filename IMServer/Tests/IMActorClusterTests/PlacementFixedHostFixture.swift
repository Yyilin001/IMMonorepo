import IMActorContracts
import IMCore

/// Fixed committed placement for transport-only tests. The control-log suites
/// exercise withdrawal, epoch changes and registration with the real runtime.
struct PlacementFixedHostFixture: RoomActorPlacementRouting {
    let host: ActorHostIdentity
    func grant(roomID: RoomID, owner: RoomDataOwner) throws -> RoomActorPlacementGrant {
        try .init(host: host, epoch: 1)
    }
    func admission(for token: RoomActivationToken) throws -> @Sendable () -> Bool {
        guard try RoomActorPlacementGrant(host: host, epoch: 1).matches(token) else {
            throw RoomCallFailure.notAccepted(.staleActivation)
        }
        return { true }
    }
}
