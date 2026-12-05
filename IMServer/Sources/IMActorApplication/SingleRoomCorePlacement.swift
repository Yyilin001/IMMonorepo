import IMActorContracts
import IMCore

/// The caller supplies a durable process epoch after acquiring exclusive Core
/// admission. Room activation and eviction still belong to the existing Host.
struct SingleRoomCorePlacement: RoomActorPlacementRouting {
    let authority: RoomActorPlacementGrant
    let allowedShards: Set<String>
    let qualification: ActorServiceQualification

    var sharedAdmissionQualification: ActorServiceQualification? { qualification }

    func grant(roomID: RoomID, owner: RoomDataOwner) throws -> RoomActorPlacementGrant {
        guard allowedShards.contains(owner.shardID), qualification.snapshot() != nil else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        return authority
    }

    func admission(for token: RoomActivationToken) throws -> @Sendable () -> Bool {
        guard allowedShards.contains(token.owner.shardID), authority.matches(token) else {
            throw RoomCallFailure.notAccepted(.staleActivation)
        }
        return { qualification.snapshot() != nil }
    }
}
