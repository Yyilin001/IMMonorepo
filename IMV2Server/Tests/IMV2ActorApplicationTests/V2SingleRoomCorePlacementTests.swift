import Foundation
import IMV2ActorContracts
import IMV2Core
import Testing
@testable import IMV2ActorApplication

struct V2SingleRoomCorePlacementTests {
    @Test func fixedCoreScopesGrantsToConfiguredShardsAndItsProcessEpoch() throws {
        let host = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let current = try V2RoomActorPlacementGrant(host: host, epoch: 2)
        let previous = try V2RoomActorPlacementGrant(host: host, epoch: 1)
        let qualification = V2ActorServiceQualification.standalone()
        let placement = V2SingleRoomCorePlacement(authority: current, allowedShards: ["rooms"], qualification: qualification)
        let room = RoomID(uuid: UUID())
        let owner = try V2RoomDataOwner(shardID: "rooms", epoch: 1)
        let otherOwner = try V2RoomDataOwner(shardID: "other", epoch: 1)
        func token(_ grant: V2RoomActorPlacementGrant, _ owner: V2RoomDataOwner) throws -> V2RoomActivationToken {
            try .init(roomID: room, owner: owner, activationEpoch: grant.activationEpoch(counter: 1), host: grant.host)
        }
        #expect(try placement.grant(roomID: room, owner: owner) == current)
        #expect(throws: V2RoomCallFailure.notAccepted(.unavailable)) { try placement.grant(roomID: room, owner: otherOwner) }
        #expect(throws: V2RoomCallFailure.notAccepted(.staleActivation)) { try placement.admission(for: token(previous, owner)) }
        #expect(throws: V2RoomCallFailure.notAccepted(.staleActivation)) { try placement.admission(for: token(current, otherOwner)) }
        let admitted = try placement.admission(for: token(current, owner))
        #expect(admitted())
        qualification.revoke()
        #expect(!admitted())
        #expect(throws: V2RoomCallFailure.notAccepted(.unavailable)) { try placement.grant(roomID: room, owner: owner) }
    }
}
