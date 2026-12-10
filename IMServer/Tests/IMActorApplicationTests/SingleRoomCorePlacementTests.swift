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

    @Test func multiShardCoreScopesIndependentWriterEpochsPerHostedShard() throws {
        let host = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let qualification = ActorServiceQualification.standalone()
        let placement = try SingleRoomCorePlacement(
            host: host,
            shardEpochs: ["rooms-00": 3, "rooms-01": 7],
            qualification: qualification
        )
        let room = RoomID(uuid: UUID())
        let owner0 = try RoomDataOwner(shardID: "rooms-00", epoch: 0)
        let owner1 = try RoomDataOwner(shardID: "rooms-01", epoch: 0)
        let grant0 = try placement.grant(roomID: room, owner: owner0)
        let grant1 = try placement.grant(roomID: room, owner: owner1)
        #expect(grant0.epoch == 3)
        #expect(grant1.epoch == 7)

        let validToken0 = try RoomActivationToken(roomID: room, owner: owner0, activationEpoch: grant0.activationEpoch(counter: 1), host: host)
        let validToken1 = try RoomActivationToken(roomID: room, owner: owner1, activationEpoch: grant1.activationEpoch(counter: 1), host: host)
        // Cross-shard epoch token must fail admission with staleActivation.
        let mismatchedEpochToken = try RoomActivationToken(roomID: room, owner: owner1, activationEpoch: grant0.activationEpoch(counter: 1), host: host)
        #expect(try placement.admission(for: validToken0)())
        #expect(try placement.admission(for: validToken1)())
        #expect(throws: RoomCallFailure.notAccepted(.staleActivation)) {
            _ = try placement.admission(for: mismatchedEpochToken)
        }
    }

    @Test func renewingOneShardQualificationDoesNotKeepExpiredSiblingShardAdmitted() async throws {
        let host = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let shard1Qualification = try ActorServiceQualification(localNodeID: "core-multi")
        let shard2Qualification = try ActorServiceQualification(localNodeID: "core-multi")
        let initialDeadline = ContinuousClock.now + .milliseconds(80)
        #expect(shard1Qualification.bindLease(validUntil: initialDeadline))
        #expect(shard2Qualification.bindLease(validUntil: initialDeadline))

        let placement = try SingleRoomCorePlacement(
            host: host,
            shardEpochs: ["shard-1": 1, "shard-2": 2],
            qualificationsByShard: [
                "shard-1": shard1Qualification,
                "shard-2": shard2Qualification,
            ]
        )
        #expect(placement.sharedAdmissionQualification == nil)

        let room = RoomID(uuid: UUID())
        let owner1 = try RoomDataOwner(shardID: "shard-1", epoch: 0)
        let owner2 = try RoomDataOwner(shardID: "shard-2", epoch: 0)
        let grant1 = try placement.grant(roomID: room, owner: owner1)
        let grant2 = try placement.grant(roomID: room, owner: owner2)
        let token1 = try RoomActivationToken(roomID: room, owner: owner1, activationEpoch: grant1.activationEpoch(counter: 1), host: host)
        let token2 = try RoomActivationToken(roomID: room, owner: owner2, activationEpoch: grant2.activationEpoch(counter: 1), host: host)
        let admission1 = try placement.admission(for: token1)
        let admission2 = try placement.admission(for: token2)
        #expect(admission1())
        #expect(admission2())

        // Renew only shard-1 past shard-2's lease expiry.
        #expect(shard1Qualification.renewLease(validUntil: ContinuousClock.now + .seconds(5)))
        try await Task.sleep(for: .milliseconds(120))

        // shard-1 remains admitted, while shard-2 is rejected for both new grants and active admissions.
        #expect(admission1())
        #expect(try placement.grant(roomID: room, owner: owner1) == grant1)
        #expect(!admission2())
        #expect(throws: RoomCallFailure.notAccepted(.unavailable)) {
            _ = try placement.grant(roomID: room, owner: owner2)
        }
    }
}
