import Crypto
import Foundation
import IMActorContracts
import IMCore
import Testing
@testable import IMActorCluster

@Suite("Authenticated Protobuf boundary")
struct ActorBinaryBodyTests {
    @Test(arguments: [false, true])
    func signedRoundTrip(userPrincipal: Bool) throws {
        let key = Curve25519.Signing.PrivateKey(), service = try ActorServiceID("binary-body")
        let host = ActorHostIdentity(hostID: try .init("owner"), incarnationID: UUID())
        let token = RoomActivationToken(roomID: .init(uuid: UUID()), owner: try .init(shardID: "owner", epoch: 1),
            activationEpoch: try .init(1), host: host)
        let call = ActorAuthenticatedCall(serviceID: service, callerIncarnation: UUID(), recipient: host,
            sessionID: UUID(), sequence: UInt64.max, attemptID: UUID(), traceID: UUID(),
            remainingBudget: try .init(ActorMilliseconds.maximum),
            principal: userPrincipal ? .user(.init(uuid: UUID())) : .service, request: .policyPressure(endpoint: token.owner.shardID))
        let signer = try ActorSigningIdentity(serviceID: service, privateKey: key.rawRepresentation)
        let trust = try ActorTrustStore(services: [.init(serviceID: service,
            publicKey: key.publicKey.rawRepresentation, permissions: [], hostedIDs: [host.hostID])])
        for binary in [false, true] {
            let packet = try signer.sign(call, maximumBytes: 65_536)
            #expect(try ActorProtobuf.decode(ActorAuthenticatedCall.self, from: packet.body) == call)
            #expect(try trust.verify(packet, as: ActorAuthenticatedCall.self, maximumBytes: 65_536).0 == call)
            let reply = ActorAuthenticatedReply(call: call, response: .acknowledged)
            let response = try signer.sign(reply, maximumBytes: 65_536)
            #expect(try trust.verify(response, as: ActorAuthenticatedReply.self, maximumBytes: 65_536).0 == reply)
            #expect(try trust.verifyReply(response, for: call, maximumBytes: 65_536) == .acknowledged)
            let wrong = ActorAuthenticatedReply(version: ActorSessionHello.protocolVersion, host: host, sessionID: call.sessionID,
                sequence: call.sequence, attemptID: UUID(), response: .acknowledged)
            #expect(throws: ActorAuthenticationError.wrongRecipient) {
                try trust.verifyReply(signer.sign(wrong, maximumBytes: 65_536),
                    for: call, maximumBytes: 65_536)
            }
        }
        let encoded = try ActorProtobuf.encode(call)
        var prefixed = Data([0]); prefixed.append(encoded)
        #expect(try ActorProtobuf.decode(ActorAuthenticatedCall.self, from: prefixed.dropFirst()) == call)
        var trailing = encoded; trailing.append(0)
        #expect(throws: (any Error).self) { try ActorProtobuf.decode(ActorAuthenticatedCall.self, from: trailing) }
        let packet = try signer.sign(call, maximumBytes: 65_536)
        var altered = packet.body; altered[6] ^= 1
        #expect(throws: ActorAuthenticationError.invalidSignature) {
            try trust.verify(.init(signerID: service, body: altered, signature: packet.signature),
                as: ActorAuthenticatedCall.self, maximumBytes: 65_536)
        }
        // A valid signature cannot choose another declared authenticated type.
        #expect(throws: ActorAuthenticationError.invalidRequest) {
            try trust.verify(packet, as: ActorSessionHello.self, maximumBytes: 65_536)
        }
        #expect(throws: ActorAuthenticationError.oversized) {
            try signer.sign(call, maximumBytes: encoded.count - 1)
        }
        let version = ActorAuthenticatedReply(version: -1, host: host, sessionID: call.sessionID,
            sequence: 0, attemptID: call.attemptID, response: .acknowledged)
        #expect(try ActorProtobuf.decode(ActorAuthenticatedReply.self, from: ActorProtobuf.encode(version)) == version)
    }
}
