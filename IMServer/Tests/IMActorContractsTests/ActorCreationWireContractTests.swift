import Foundation
import IMActorContracts
import IMCore
import Testing

@Suite("actor creation wire contract")
struct ActorCreationWireContractTests {
    @Test func coordinatorAndOwnerLanesKeepStableIdentity() throws {
        let actor = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let operation = GroupRoomOperationID(uuid: UUID())
        let identity = try OperationIdentity(accountID: actor, scope: .account(actor), operation: .groupRoom(operation))
        let intent = try GroupCreationIntent(identity: identity, title: "Team", capacityClass: .standard,
            initialMemberCount: 0, audienceDigest: GroupCreationAudience.digest([]), firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
        let placement = ActorGroupCreationIntentWire(actorUserID: actor, operationID: operation, roomID: room,
            eventID: EventID(uuid: UUID()), roomShardID: "room-a", routeEpoch: 0,
            requestFingerprint: try intent.fingerprint.digest, audienceMemberCount: 1, state: .prepared)
        let create = ActorRoomBootstrapCommand.provenGroup(.init(intent: intent, placement: placement))
        let decoded = try JSONDecoder().decode(ActorRoomBootstrapCommand.self, from: JSONEncoder().encode(create))
        #expect(decoded == create)
        #expect(decoded.roomID == room)
        #expect(decoded.retryPolicy == .durableIdempotent)
    }
}
