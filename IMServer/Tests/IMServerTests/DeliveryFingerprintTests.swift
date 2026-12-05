import Foundation
import IMCore
import IMActorContracts
import Testing
@testable import IMServerGateway

@Suite("Delivery fingerprint canonical bytes")
struct DeliveryFingerprintTests {
    @Test func allPayloadsPreserveCanonicalDigest() throws {
        func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))! }
        let room = RoomID(uuid: id(1)), user = UserID(uuid: id(4))
        let activation = try RoomActivationToken(roomID: room, owner: .init(shardID: "rooms", epoch: 2),
            activationEpoch: .init(3), host: .init(hostID: .init("host"), incarnationID: id(2)))
        let fence = RoomSubscriptionFence(activation: activation, subscriptionID: id(3), generation: 4, baselineSequence: 5)
        let member = RoomSubscriptionMember(userID: user, memberRevision: 7)
        let event = RealtimeRoomEvent(roomID: room, highWatermark: 11, sourceEventID: .init(uuid: id(5)), roomSequence: 10,
            projectionKind: "消息😀", payload: Data([0,255,1]), recipientUserIDs: [.init(uuid: id(6)), user],
            groupMembershipRevision: 8, acceptedMembershipRevision: 9, excludedConnectionID: id(7))
        let payloads: [RoomSubscriptionPayload] = [.baseline(members: [member]), .baselinePage(index: 2, totalMembers: 1025, members: [member]),
            .grant(member: member, baselineSequence: 12), .broadcast(event), .event(event, members: [member]),
            .head(highWatermark: 13), .authorizationInvalidated, .revoke(userID: user, memberRevision: 14)]
        // Independently generated from the v1 tagged, length-prefixed, big-endian byte contract.
        let expected = [
            "c99b6e89bf04ccc8b016aa0ce1c150b1b7eeaf31cd623eb84fa22f3dcd0fc9be",
            "b720bbb4b2add7e8d91063df4671622f35afa72230c3d831d063e23ab633de4a",
            "792c2cc5b70b0310abd15855addc2e50571bd6bd618e82d5579acb23a9781f8c",
            "94aac564a35735fa28a4956a887a2d3d33997e7f9446aafa059945c2e2b10c13",
            "458a316ffdefc660ed581b538e9f24dd6cf11bf54d97d53b6b64b2681f886f45",
            "9e06bbefd1dc18abe3e867d0ba2604f2b54c90328b515666070bbabf53f8382e",
            "de89b8beb09e36b4694a4113fe30c7b747151e850e7c2ef8197329b406653f15",
            "7e18f10d3e898d57bbff0e1ea866d72a6e5435f12f7b6d59b71ac553a904e7d8",
        ]
        for (payload, digest) in zip(payloads, expected) {
            let delivery = RoomSubscriptionDelivery(fence: fence, deliverySequence: 6, authorizationSequence: 7, payload: payload)
            let actual = RoomSubscriptionDeliveryFingerprint.digest(delivery).map { String(format: "%02x", $0) }.joined()
            #expect(actual == digest)
        }
    }
}
