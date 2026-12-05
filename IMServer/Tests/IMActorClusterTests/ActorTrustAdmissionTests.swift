import Crypto
import Foundation
import IMActorContracts
import Testing
@testable import IMActorCluster

@Suite("Deployment-pinned signed service admission")
struct ActorTrustAdmissionTests {
    @Test func signedScopesDoNotOverrideLocalRestrictionsOrGrantExtraRoles() throws {
        let fixture = try Fixture()
        let key = Curve25519.Signing.PrivateKey(), id = try ActorServiceID("scoped-newcomer")
        let service = try ActorTrustedService(serviceID: id, publicKey: key.publicKey.rawRepresentation,
            permissions: [.policyMutation], sourceIDs: ["room-a", "room-b"])
        #expect(fixture.trust.authorizedSources(for: id, configured: nil).isEmpty)
        try fixture.trust.admitAuthorizedServices(fixture.packet([service]))
        #expect(fixture.trust.authorizedSources(for: id, configured: nil, requiring: [.policyMutation]) == ["room-a", "room-b"])
        #expect(fixture.trust.authorizedSources(for: id, configured: nil, requiring: [.roomCoordination]).isEmpty)
        #expect(fixture.trust.authorizedSources(for: id, configured: ["room-a"]) == ["room-a"])
        #expect(fixture.trust.authorizedSources(for: id, configured: []).isEmpty)
        let changed = try ActorTrustedService(serviceID: id, publicKey: key.publicKey.rawRepresentation,
            permissions: [.policyMutation], sourceIDs: ["room-c"])
        #expect(throws: ActorAuthenticationError.forbidden) {
            try fixture.trust.admitAuthorizedServices(fixture.packet([changed]))
        }
        let bootstrap = try ActorTrustStore(services: [service])
        #expect(bootstrap.authorizedSources(for: id, configured: nil).isEmpty)
    }

    private struct Identity {
        let signer: ActorSigningIdentity
        let trusted: ActorTrustedService
        init(_ name: String, permissions: Set<ActorServicePermission> = [],
             hosts: Set<ActorHostID> = [], gateways: Set<String> = []) throws {
            let key = Curve25519.Signing.PrivateKey(), id = try ActorServiceID(name)
            signer = try .init(serviceID: id, privateKey: key.rawRepresentation)
            trusted = try .init(serviceID: id, publicKey: key.publicKey.rawRepresentation,
                permissions: permissions, hostedIDs: hosts, gatewayNodeIDs: gateways)
        }
    }
    private struct Fixture {
        let deployment = UUID()
        let authority: Identity
        let existing: Identity
        let trust: ActorTrustStore
        init() throws {
            authority = try Identity("membership-authority")
            existing = try Identity("existing", permissions: [.userRoomCalls])
            trust = try .init(services: [authority.trusted, existing.trusted],
                admissionAuthority: .init(deploymentID: deployment, serviceID: authority.signer.serviceID))
        }
        func packet(_ services: [ActorTrustedService], deployment: UUID? = nil) throws -> ActorSignedPacket {
            try authority.signer.sign(ActorTrustAdmission(deploymentID: deployment ?? self.deployment,
                services: services), maximumBytes: 262_144)
        }
    }

    @Test func existingAuthenticatorSeesAuthorizedNewIdentityWithoutRestart() throws {
        let fixture = try Fixture(), copy = fixture.trust
        let host = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        let authenticator = ActorSessionAuthenticator(host: host, trust: copy, limits: try .init())
        let newcomer = try Identity("newcomer", permissions: [.userRoomCalls])
        let hello = ActorSessionHello(serviceID: newcomer.signer.serviceID, callerIncarnation: UUID(),
            recipient: host, handshakeID: UUID())
        let packet = try newcomer.signer.sign(hello, maximumBytes: 16_384)
        #expect(throws: ActorAuthenticationError.unknownService) { try authenticator.openSession(packet) }
        try fixture.trust.admitAuthorizedServices(fixture.packet([newcomer.trusted]))
        let grant = try authenticator.openSession(packet)
        #expect(grant.serviceID == newcomer.signer.serviceID)
        #expect(try copy.configuredService(newcomer.signer.serviceID).permissions == [.userRoomCalls])
        let authorityHello = ActorSessionHello(serviceID: fixture.authority.signer.serviceID,
            callerIncarnation: UUID(), recipient: host, handshakeID: UUID())
        #expect(throws: ActorAuthenticationError.forbidden) {
            try authenticator.openSession(fixture.authority.signer.sign(authorityHello, maximumBytes: 16_384))
        }
    }

    @Test func ordinaryServicesAndOtherDeploymentsCannotGrantTrust() throws {
        let fixture = try Fixture(), newcomer = try Identity("newcomer", permissions: [.userRoomCalls])
        let document = ActorTrustAdmission(deploymentID: fixture.deployment, services: [newcomer.trusted])
        #expect(throws: ActorAuthenticationError.forbidden) {
            try fixture.trust.admitAuthorizedServices(fixture.existing.signer.sign(document, maximumBytes: 262_144))
        }
        #expect(throws: ActorAuthenticationError.invalidRequest) {
            try fixture.trust.admitAuthorizedServices(fixture.packet([newcomer.trusted], deployment: UUID()))
        }
        let impostor = try Identity("membership-authority")
        #expect(throws: ActorAuthenticationError.invalidSignature) {
            try fixture.trust.admitAuthorizedServices(impostor.signer.sign(document, maximumBytes: 262_144))
        }
        #expect(throws: ActorAuthenticationError.unknownService) { try fixture.trust.configuredService(newcomer.signer.serviceID) }
    }

    @Test func batchValidationIsAtomicAndCannotStealHostOrGateway() throws {
        let fixture = try Fixture(), host = ActorHostID(uuid: UUID())
        let first = try Identity("first", permissions: [.realtimeReceive], hosts: [host], gateways: ["node"])
        try fixture.trust.admitAuthorizedServices(fixture.packet([first.trusted]))
        let valid = try Identity("valid", permissions: [.userRoomCalls])
        let collision = try Identity("collision", permissions: [.realtimeReceive], hosts: [host])
        #expect(throws: ActorAuthenticationError.invalidConfiguration) {
            try fixture.trust.admitAuthorizedServices(fixture.packet([valid.trusted, collision.trusted]))
        }
        #expect(throws: ActorAuthenticationError.unknownService) { try fixture.trust.configuredService(valid.signer.serviceID) }
        let gatewayCollision = try Identity("gateway-collision", permissions: [.realtimeReceive], gateways: ["node"])
        #expect(throws: ActorAuthenticationError.invalidConfiguration) {
            try fixture.trust.admitAuthorizedServices(fixture.packet([gatewayCollision.trusted]))
        }
        #expect(try fixture.trust.configuredHostServiceID(for: host) == first.signer.serviceID)
    }

    @Test func existingKeysAndPermissionsAreImmutable() throws {
        let fixture = try Fixture(), old = fixture.existing.trusted
        let replacement = try Identity("existing", permissions: [.userRoomCalls])
        let escalated = try ActorTrustedService(serviceID: old.serviceID,
            publicKey: old.publicKey.rawRepresentation, permissions: [.roomMaintenance])
        for change in [replacement.trusted, escalated] {
            #expect(throws: ActorAuthenticationError.forbidden) {
                try fixture.trust.admitAuthorizedServices(fixture.packet([change]))
            }
        }
        #expect(try fixture.trust.configuredService(old.serviceID).permissions == old.permissions)
    }

    @Test func concurrentExactReplaysShareOneTrustStore() async throws {
        let fixture = try Fixture(), newcomer = try Identity("newcomer", permissions: [.userRoomCalls])
        let packet = try fixture.packet([newcomer.trusted]), trust = fixture.trust
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<32 { group.addTask { try trust.admitAuthorizedServices(packet) } }
            try await group.waitForAll()
        }
        #expect(try fixture.trust.configuredService(newcomer.signer.serviceID).permissions == [.userRoomCalls])
    }

    @Test func bootstrapMustExplicitlyPinDedicatedAuthority() throws {
        let fixture = try Fixture()
        let disabled = try ActorTrustStore(services: [fixture.authority.trusted, fixture.existing.trusted])
        #expect(throws: ActorAuthenticationError.forbidden) {
            try disabled.admitAuthorizedServices(fixture.packet([fixture.existing.trusted]))
        }
        #expect(throws: ActorAuthenticationError.invalidConfiguration) {
            try ActorTrustStore(services: [fixture.existing.trusted],
                admissionAuthority: .init(deploymentID: fixture.deployment, serviceID: fixture.existing.signer.serviceID))
        }
        #expect(throws: ActorAuthenticationError.invalidRequest) {
            try fixture.trust.admitAuthorizedServices(fixture.packet([]))
        }
    }
}
