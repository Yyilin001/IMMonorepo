import Foundation
import IMActorContracts
import IMCore
import Testing
@testable import IMActorApplication

struct SingleRoomCorePlacementTests {
    @Test func fixedCoreScopesGrantsToConfiguredShardsAndItsProcessEpoch() throws {
        let host = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let current = try RoomActorPlacementGrant(host: host, epoch: 2)
        let previous = try RoomActorPlacementGrant(host: host, epoch: 1)
        let qualification = ActorServiceQualification.standalone()
        let placement = SingleRoomCorePlacement(authority: current, allowedShards: ["rooms"], qualification: qualification)
        let room = RoomID(uuid: UUID())
        let owner = try RoomDataOwner(shardID: "rooms", epoch: 1)
        let otherOwner = try RoomDataOwner(shardID: "other", epoch: 1)
        func token(_ grant: RoomActorPlacementGrant, _ owner: RoomDataOwner) throws -> RoomActivationToken {
            try .init(roomID: room, owner: owner, activationEpoch: grant.activationEpoch(counter: 1), host: grant.host)
        }
        #expect(try placement.grant(roomID: room, owner: owner) == current)
        #expect(throws: RoomCallFailure.notAccepted(.unavailable)) { try placement.grant(roomID: room, owner: otherOwner) }
        #expect(throws: RoomCallFailure.notAccepted(.staleActivation)) { try placement.admission(for: token(previous, owner)) }
        #expect(throws: RoomCallFailure.notAccepted(.staleActivation)) { try placement.admission(for: token(current, otherOwner)) }
        let admitted = try placement.admission(for: token(current, owner))
        #expect(admitted())
        qualification.revoke()
        #expect(!admitted())
        #expect(throws: RoomCallFailure.notAccepted(.unavailable)) { try placement.grant(roomID: room, owner: owner) }
    }
}
