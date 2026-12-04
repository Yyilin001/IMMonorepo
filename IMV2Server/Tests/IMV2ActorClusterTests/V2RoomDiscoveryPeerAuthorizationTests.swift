import Crypto
import Foundation
import IMV2ActorContracts
import Testing
@testable import IMV2ActorCluster

@Suite("Room discovery peer authorization")
struct V2RoomDiscoveryPeerAuthorizationTests {
    @Test func decodedPeerEnforcesCapacity() throws {
        let ra = try V2RoomDiscoveryPeer(hostID: .init(uuid: UUID()), serviceID: .init("a"),
            address: "a.test", port: 7337, accessibleShardIDs: ["rooms"], maximumRooms: 100)
        var malformed = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ra)) as? [String: Any])
        malformed["maximumRooms"] = 0
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(V2RoomDiscoveryPeer.self, from: JSONSerialization.data(withJSONObject: malformed))
        }
    }

    @Test func roomRouteScopesCannotExceedTrustedHostAuthorization() throws {
        let host = V2ActorHostID(uuid: UUID())
        let key = Curve25519.Signing.PrivateKey()
        let service = try V2ActorServiceID("host")
        let trust = try V2ActorTrustStore(services: [.init(serviceID: service,
            publicKey: key.publicKey.rawRepresentation, permissions: [], hostedIDs: [host], sourceIDs: ["rooms", "other"])])
        let route = try V2RoomDiscoveryPeer(hostID: host, serviceID: service,
            address: "host.test", port: 7337, accessibleShardIDs: ["rooms"], maximumRooms: 100)
        try trust.validateRoomRoster([route], configured: [host: ["rooms"]])
        #expect(throws: V2ActorAuthenticationError.forbidden) {
            try trust.validateRoomRoster([route], configured: [host: []])
        }
        // Bootstrap identities need explicit local scope, even if their signed
        // record has source IDs. Only admitted identities use dynamic fallback.
        #expect(throws: V2ActorAuthenticationError.forbidden) {
            try trust.validateRoomRoster([route], configured: [:])
        }
        let oversized = try V2RoomDiscoveryPeer(hostID: host, serviceID: service,
            address: "host.test", port: 7337, accessibleShardIDs: ["rooms", "other"], maximumRooms: 100)
        #expect(throws: V2ActorAuthenticationError.forbidden) {
            try trust.validateRoomRoster([oversized], configured: [host: ["rooms"]])
        }
    }
}
