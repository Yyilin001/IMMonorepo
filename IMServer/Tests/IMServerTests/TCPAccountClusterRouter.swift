import Crypto
import Distributed
import IMActorSystem
import Foundation
import IMActorContracts
import IMCore
import IMServerGateway
import IMServerContracts
import Testing
@testable import IMActorCluster

/// Uses the production signed distributed callback path between separate TCP nodes.
/// The owning TCP fixture joins every transport and IMActorSystem during cleanup.
actor TCPAccountClusterRouter {
    private let systems: [IMActorSystem]
    private let transports: [RealtimeTransportHandle]
    private init(systems: [IMActorSystem], transports: [RealtimeTransportHandle]) {
        self.systems = systems; self.transports = transports
    }

    static func start(ingresses: [GatewayRoomSubscriptionIngress],
                      journalHandlers: [any RealtimeJournalProjectionHandler] = []) async throws -> TCPAccountClusterRouter {
        precondition(journalHandlers.isEmpty || journalHandlers.count == ingresses.count)
        let keys = (0...ingresses.count).map { _ in Curve25519.Signing.PrivateKey() }
        let ids = try (0...ingresses.count).map { try ActorServiceID($0 == 0 ? "owner" : "tcp-gateway-\($0)") }
        let trust = try ActorTrustStore(services: zip(ids, keys).enumerated().map { index, pair in
            try .init(serviceID: pair.0, publicKey: pair.1.publicKey.rawRepresentation,
                permissions: index == 0 ? [.realtimePublish, .realtimeReceive] : [.realtimeReceive])
        })
        var systems: [IMActorSystem] = [], transports: [RealtimeTransportHandle] = []
        var ports: Set<Int> = []
        do {
            for index in ids.indices {
                var port = Int.random(in: 30_000...60_000)
                while !ports.insert(port).inserted { port = Int.random(in: 30_000...60_000) }
                let name = "account-tcp-\(UUID().uuidString)"
                var settings = IMActorSystemSettings(name: name, host: "127.0.0.1", port: port)
                settings.threadPoolSize = 1;
                settings.errorTypes = [ActorAuthenticationError.self]

                let system = try await ActorRPCManifest.makeSystem(name, settings: settings)
                systems.append(system)
                let signer = try ActorSigningIdentity(serviceID: ids[index], privateKey: keys[index].rawRepresentation)
                let transport = try buildRealtimeTransport(system: system,
                    identity: .init(nodeID: ids[index].rawValue, serviceID: ids[index].rawValue, incarnationID: UUID()),
                    address: "127.0.0.1", port: port, signer: signer, trust: trust, ingress: RejectingIngress(),
                    serviceOwnerAccess: [ids[0]: ["tcp-rooms", "room-a"]], limits: .init(callTimeout: .seconds(5)))
                transports.append(transport)
                if index > 0 {
                    try await transport.configureRoomSubscription(ingresses[index - 1])
                    if !journalHandlers.isEmpty { try await transport.configureJournalProjection(journalHandlers[index - 1]) }
                    let actorID = try ActorProtobuf.decode(IMActorSystem.ActorID.self, from: transport.descriptor.endpointReference)
                    let remote = try GatewayRealtimeEndpoint.resolve(id: actorID, using: systems[0])
                    try #require(__isRemoteActor(remote))
                    systems[0].connect(host: "127.0.0.1", port: port)
                }
            }
            return .init(systems: systems, transports: transports)
        } catch {
            for transport in transports { _ = await transport.stop(deadline: .now + .seconds(2)) }
            for system in systems { try? await system.shutdown() }
            throw error
        }
    }

    func send(_ delivery: RoomSubscriptionDelivery, gateway: Int) async throws -> RoomSubscriptionDeliveryResult {
        try await transports[0].sendRoomSubscription(delivery, sourceShardID: delivery.fence.activation.owner.shardID,
            to: transports[gateway + 1].descriptor)
    }

    func descriptor(gateway: Int) -> GatewayRealtimeDescriptor {
        transports[gateway + 1].descriptor
    }

    func publisherIdentity() -> GatewayRealtimeIdentity {
        transports[0].descriptor.identity
    }

    func stop() async {
        for transport in transports { #expect(await transport.stop(deadline: .now + .seconds(2))) }
        for system in systems { try? await system.shutdown() }
    }
    func sendMembership(user: IMCore.UserID, room: IMCore.RoomID, gateway: Int,
                        version: UInt64 = 1, source: RealtimeJournalSource? = nil,
                        sequence: Int64 = 1, sourceLease: RealtimePartitionLease? = nil, coldBaseline: Bool = false) async throws -> RealtimeJournalProjectionResult {
        let target = transports[gateway + 1].descriptor
        let fence = RealtimeJournalProjectionFence(publisherIncarnationID: transports[0].descriptor.identity.incarnationID,
            sourceLeaseEpoch: sourceLease?.epoch ?? 1, sourceLeaseToken: sourceLease?.token ?? UUID(),
            sourceLeaseExpiresAt: sourceLease.map { Date().addingTimeInterval($0.remainingLeaseSeconds) } ?? .distantFuture,
            routingPartitionEpoch: 1, routingLeaseToken: UUID(), sessionID: UUID(), interestGeneration: 1,
            gatewayIncarnationID: target.identity.incarnationID)
        return try await transports[0].sendJournalProjection(.init(
            source: source ?? .init(sourceID: "tcp-rooms", incarnationID: UUID(), partitionID: 1), fence: fence,
            payload: coldBaseline ? .baseline(minimumCut: sequence) : .changes(fromExclusive: sequence - 1, throughInclusive: sequence, entries: [
                .init(sequence: sequence, change: .userControlInvalidation(userID: user, controlVersion: version,
                    deviceID: nil, membershipRoomID: room))])), to: target)
    }
    private struct RejectingIngress: RealtimeIngress {
        func offer(_ batch: RealtimeBatch) -> RealtimeAcceptance { .stale }
    }
}
