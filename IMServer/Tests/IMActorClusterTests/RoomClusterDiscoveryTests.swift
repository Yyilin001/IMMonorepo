import Crypto
import Distributed
@testable import IMActorSystem
import Foundation
import IMActorContracts
import NIOCore
import NIOPosix
import Synchronization
import Testing
@testable import IMActorCluster

@Suite("Room Cluster signed discovery", .serialized)
struct RoomClusterDiscoveryTests {
    @Test("discovery accepts 1..64 unique Core hosts and rejects empty, duplicate, or oversized rosters")
    func configuredCoreRosterBounds() throws {
        func peer(port: Int = 10020) throws -> RoomDiscoveryPeer {
            try .init(hostID: .init(uuid: UUID()), serviceID: .init("room-core"), address: "localhost",
                      port: port, accessibleShardIDs: ["rooms"], maximumRooms: 256)
        }
        let a = try peer(port: 10020), b = try peer(port: 10021)
        #expect(try RoomDiscoveryConfiguration(peers: [a]).peers == [a])
        #expect(try RoomDiscoveryConfiguration(peers: [a, b]).peers == [a, b])
        #expect(throws: ActorAuthenticationError.invalidConfiguration) {
            try RoomDiscoveryConfiguration(peers: [])
        }
        #expect(throws: ActorAuthenticationError.invalidConfiguration) {
            try RoomDiscoveryConfiguration(peers: [a, a])
        }
        let tooMany = try (0..<65).map { try peer(port: 10100 + $0) }
        #expect(throws: ActorAuthenticationError.invalidConfiguration) {
            try RoomDiscoveryConfiguration(peers: tooMany)
        }
    }

    @Test("a TCP peer that closes or stalls before handshake cannot block a later host incarnation",
          arguments: [true, false])
    func rejoinAfterHandshakeFailure(closeImmediately: Bool) async throws {
        let port = Int.random(in: 30_000...60_000)
        let callerPort = Int.random(in: 30_000...60_000)
        let hostID = try ActorHostID("closed-handshake-host")
        let hostKey = Curve25519.Signing.PrivateKey()
        let callerKey = Curve25519.Signing.PrivateKey()
        let hostSigner = try ActorSigningIdentity(serviceID: .init("closed-host-service"),
                                                     privateKey: hostKey.rawRepresentation)
        let callerSigner = try ActorSigningIdentity(serviceID: .init("closed-caller-service"),
                                                       privateKey: callerKey.rawRepresentation)
        let trust = try ActorTrustStore(services: [
            .init(serviceID: hostSigner.serviceID, publicKey: hostKey.publicKey.rawRepresentation,
                  permissions: [], hostedIDs: [hostID]),
            .init(serviceID: callerSigner.serviceID, publicKey: callerKey.publicKey.rawRepresentation,
                  permissions: [.roomCoordination]),
        ])
        let runtime = try RoomRuntimeConfiguration(
            maximumActiveRooms: 4, maximumConcurrentRestores: 2,
            maximumActivationWaitersPerRoom: 2, maximumPendingActivations: 4,
            maximumActivationWaitersPerHost: 4, maximumConcurrentResolutions: 2,
            maximumConcurrentReservations: 2)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let accepted = Mutex(0)
        let disconnected = Mutex(false)
        let dropper = try await ServerBootstrap(group: group)
            // The real Cluster listener and its accepted sockets use SO_REUSEADDR.
            // Match both here: on Linux an accepted fake-peer socket can remain
            // in TIME_WAIT after the handshake watchdog closes it, otherwise
            // the replacement IMActorSystem cannot bind this same port.
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                accepted.withLock { $0 += 1 }
                channel.closeFuture.whenComplete { _ in disconnected.withLock { $0 = true } }
                return closeImmediately ? channel.close() : channel.eventLoop.makeSucceededFuture(())
            }
            .bind(host: "127.0.0.1", port: port).get()
        do {
            let callerSystem = try await makeSystem(port: callerPort)
            let caller = RoomClusterClient(system: callerSystem, signer: callerSigner,
                                             trust: trust, limits: try .init(), configuration: runtime)
            let peer = try RoomDiscoveryPeer(hostID: hostID, serviceID: hostSigner.serviceID,
                                               address: "127.0.0.1", port: port,
                                               accessibleShardIDs: ["pinned-shard"], maximumRooms: 1)
            let discovery = RoomClusterDiscovery(system: callerSystem, client: caller,
                trust: trust, configuration: try .init(peers: [peer], pollInterval: .milliseconds(100)))
            await discovery.start()
            try await waitUntil(discovery: discovery) { accepted.withLock { $0 > 0 } }
            // The stalled case must end through the initiating handshake's own
            // watchdog. Closing the fake listener first would hide that bug.
            try await waitUntil(discovery: discovery, timeout: .seconds(14)) {
                disconnected.withLock { $0 }
            }
            try await dropper.close().get()

            let hostSystem = try await makeSystem(port: port)
            let published = try await publish(hostID: hostID, signer: hostSigner,
                                              system: hostSystem, port: port, availableRooms: 1)
            defer { withExtendedLifetime(published) {} }
            try await waitUntil(discovery: discovery, timeout: .seconds(25)) {
                (try? caller.fixedCore(hostID)) == published.descriptor.identity
            }
            await discovery.stop()
            #expect(await discovery.quiesce(deadline: .now + .seconds(5)))
            await caller.stop()
            #expect(await caller.quiesce(deadline: .now + .seconds(2)))
            try await callerSystem.shutdown()
            try await hostSystem.shutdown()
            try await group.shutdownGracefully()
        } catch {
            try? await dropper.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    @Test("two real IMActorSystems discover a signed endpoint and replace its incarnation",
          arguments: ["127.0.0.1", "localhost"])
    func discoversRestartedHost(address: String) async throws {
        let port = Int.random(in: 30_000...60_000)
        let callerPort = Int.random(in: 30_000...60_000)
        let hostID = try ActorHostID("discovery-host")
        let hostKey = Curve25519.Signing.PrivateKey()
        let callerKey = Curve25519.Signing.PrivateKey()
        let hostSigner = try ActorSigningIdentity(serviceID: .init("discovery-service"),
                                                     privateKey: hostKey.rawRepresentation)
        let callerSigner = try ActorSigningIdentity(serviceID: .init("discovery-caller"),
                                                       privateKey: callerKey.rawRepresentation)
        let trust = try ActorTrustStore(services: [
            .init(serviceID: hostSigner.serviceID, publicKey: hostKey.publicKey.rawRepresentation,
                  permissions: [], hostedIDs: [hostID]),
            .init(serviceID: callerSigner.serviceID, publicKey: callerKey.publicKey.rawRepresentation,
                  permissions: [.roomCoordination]),
        ])
        let limits = try ActorAuthenticationLimits()
        let runtime = try RoomRuntimeConfiguration(
            maximumActiveRooms: 4, maximumConcurrentRestores: 2,
            maximumActivationWaitersPerRoom: 2, maximumPendingActivations: 4,
            maximumActivationWaitersPerHost: 4, maximumConcurrentResolutions: 2,
            maximumConcurrentReservations: 2, maximumSessionOpenAttempts: 2
        )
        let callerSystem = try await makeSystem(port: callerPort, address: address)
        let caller = RoomClusterClient(system: callerSystem, signer: callerSigner,
                                         trust: trust, limits: limits, configuration: runtime)
        let peer = try RoomDiscoveryPeer(hostID: hostID, serviceID: hostSigner.serviceID,
                                           address: address, port: port,
                                           accessibleShardIDs: ["pinned-shard"], maximumRooms: 2)
        let discovery = RoomClusterDiscovery(system: callerSystem, client: caller,
            trust: trust, configuration: try .init(peers: [peer], pollInterval: .milliseconds(100)))

        var hostSystem = try await makeSystem(port: port, address: address)
        let first = try await publish(hostID: hostID, signer: hostSigner,
                                      system: hostSystem, port: port, availableRooms: 4)
        defer { withExtendedLifetime(first) {} }
        await discovery.start()
        try await waitUntil(discovery: discovery) {
            (try? caller.fixedCore(hostID)) == first.descriptor.identity
        }
        let initial = try #require(caller.routingSnapshot().descriptors[hostID])
        #expect(initial.accessibleShardIDs == ["pinned-shard"])
        #expect(initial.availableRooms == 2)
        for _ in 0..<3 { await discovery.pollOnce() }
        #expect(caller.routingSnapshot().healthyHostIDs().count == 1)

        #expect(first.descriptor.endpointID.node == first.beacon.id.node)
        #expect(callerSystem.peerSnapshot.available[first.beacon.id.node] == true)
        // Close real connections without changing the peer's physical identity.
        callerSystem.retire(node: first.beacon.id.node)
        try await waitUntil(discovery: discovery) {
            guard callerSystem.peerSnapshot.available[first.beacon.id.node] == true else { return false }
            return (try? caller.fixedCore(hostID)) == first.descriptor.identity
        }

        try await hostSystem.shutdown()
        hostSystem = try await makeSystem(port: port, address: address)
        let second = try await publish(hostID: hostID, signer: hostSigner,
                                       system: hostSystem, port: port, availableRooms: 1)
        defer { withExtendedLifetime(second) {} }
        #expect(second.descriptor.identity.incarnationID != first.descriptor.identity.incarnationID)
        try await waitUntil(discovery: discovery, timeout: .seconds(20)) {
            (try? caller.fixedCore(hostID)) == second.descriptor.identity
        }
        let replacement = try #require(caller.routingSnapshot().descriptors[hostID])
        #expect(replacement.availableRooms == 1)
        #expect(caller.routingSnapshot().healthyHostIDs().count == 1)

        try await hostSystem.shutdown()
        hostSystem = try await makeSystem(port: port, address: address)
        let third = try await publish(hostID: hostID, signer: hostSigner,
                                      system: hostSystem, port: port, availableRooms: 2)
        defer { withExtendedLifetime(third) {} }
        try await waitUntil(discovery: discovery, timeout: .seconds(20)) {
            (try? caller.fixedCore(hostID)) == third.descriptor.identity
        }
        try await waitUntil(discovery: discovery) {
            await discovery.snapshot().pendingRetiredNodes == 0
        }
        #expect(caller.routingSnapshot().healthyHostIDs().count == 1)
        #expect(await caller.retiredDescriptorCount() == 0)
        await discovery.stop()
        #expect(await discovery.quiesce(deadline: .now + .seconds(5)))
        await caller.stop()
        #expect(await caller.quiesce(deadline: .now + .seconds(2)))
        try await callerSystem.shutdown()
        try await hostSystem.shutdown()
    }

    @Test("lookup over its hard candidate limit skips all probes and registration")
    func oversizedLookup() async throws {
        let port = Int.random(in: 30_000...60_000)
        let callerPort = Int.random(in: 30_000...60_000)
        let hostID = try ActorHostID("crowded-host")
        let key = Curve25519.Signing.PrivateKey()
        let signer = try ActorSigningIdentity(serviceID: .init("crowded-service"),
                                                privateKey: key.rawRepresentation)
        let trust = try ActorTrustStore(services: [
            .init(serviceID: signer.serviceID, publicKey: key.publicKey.rawRepresentation,
                  permissions: [], hostedIDs: [hostID])
        ])
        let runtime = try RoomRuntimeConfiguration(
            maximumActiveRooms: 2, maximumConcurrentRestores: 1,
            maximumActivationWaitersPerRoom: 1, maximumPendingActivations: 2,
            maximumActivationWaitersPerHost: 2, maximumConcurrentResolutions: 1,
            maximumConcurrentReservations: 1
        )
        let hostSystem = try await makeSystem(port: port)
        let callerSystem = try await makeSystem(port: callerPort)
        let first = try await publish(hostID: hostID, signer: signer, system: hostSystem,
                              port: port, availableRooms: 1)
        let second = try await publish(hostID: hostID, signer: signer, system: hostSystem,
                              port: port, availableRooms: 1)
        defer { withExtendedLifetime((first, second)) {} }
        let caller = RoomClusterClient(system: callerSystem, signer: signer,
                                         trust: trust, limits: try .init(), configuration: runtime)
        let peer = try RoomDiscoveryPeer(hostID: hostID, serviceID: signer.serviceID,
                                           address: "127.0.0.1", port: port,
                                           accessibleShardIDs: ["pinned-shard"], maximumRooms: 1)
        let discovery = RoomClusterDiscovery(system: callerSystem, client: caller,
            trust: trust, configuration: try .init(peers: [peer], maximumCandidatesPerHost: 1))
        callerSystem.connect(host: "127.0.0.1", port: port)
        let keyForHost = RoomDiscoveryBeacon.key(for: hostID)
        let deadline = ContinuousClock.now + .seconds(10)
        while try await callerSystem.lookup(keyForHost, at: .init(host: "127.0.0.1", port: port)).count < 2 {
            guard ContinuousClock.now < deadline else {
                Issue.record("two Directory registrations did not arrive"); break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        await discovery.pollOnce()
        #expect(await discovery.snapshot().oversizedLookups == 1)
        #expect(caller.routingSnapshot().healthyHostIDs().isEmpty)
        await discovery.stop()
        await caller.stop()
        #expect(await caller.quiesce(deadline: .now + .seconds(2)))
        try await callerSystem.shutdown()
        try await hostSystem.shutdown()
    }

    @Test("a directory ActorID signed by a different service grants no candidate")
    func rejectsWrongSigner() async throws {
        let port = Int.random(in: 30_000...60_000)
        let callerPort = Int.random(in: 30_000...60_000)
        let hostID = try ActorHostID("signed-host")
        let correctKey = Curve25519.Signing.PrivateKey()
        let rogueKey = Curve25519.Signing.PrivateKey()
        let expected = try ActorServiceID("expected-host-service")
        let rogue = try ActorSigningIdentity(serviceID: .init("rogue-service"),
                                               privateKey: rogueKey.rawRepresentation)
        let trust = try ActorTrustStore(services: [
            .init(serviceID: expected, publicKey: correctKey.publicKey.rawRepresentation,
                  permissions: [], hostedIDs: [hostID]),
            .init(serviceID: rogue.serviceID, publicKey: rogueKey.publicKey.rawRepresentation,
                  permissions: [])
        ])
        let hostSystem = try await makeSystem(port: port)
        let callerSystem = try await makeSystem(port: callerPort)
        let published = try await publish(hostID: hostID, signer: rogue,
                                          system: hostSystem, port: port, availableRooms: 1)
        defer { withExtendedLifetime(published) {} }
        let runtime = try RoomRuntimeConfiguration(
            maximumActiveRooms: 2, maximumConcurrentRestores: 1,
            maximumActivationWaitersPerRoom: 1, maximumPendingActivations: 2,
            maximumActivationWaitersPerHost: 2, maximumConcurrentResolutions: 1,
            maximumConcurrentReservations: 1
        )
        let caller = RoomClusterClient(system: callerSystem, signer: rogue,
                                         trust: trust, limits: try .init(), configuration: runtime)
        let peer = try RoomDiscoveryPeer(hostID: hostID, serviceID: expected,
                                           address: "127.0.0.1", port: port,
                                           accessibleShardIDs: ["pinned-shard"], maximumRooms: 1)
        let discovery = RoomClusterDiscovery(system: callerSystem, client: caller,
            trust: trust, configuration: try .init(peers: [peer]))
        callerSystem.connect(host: "127.0.0.1", port: port)
        try await waitForLookup(system: callerSystem,
                                key: RoomDiscoveryBeacon.key(for: hostID), endpoint: .init(host: "127.0.0.1", port: port), count: 1)
        await discovery.pollOnce()
        #expect(caller.routingSnapshot().healthyHostIDs().isEmpty)
        await discovery.stop()
        await caller.stop()
        #expect(await caller.quiesce(deadline: .now + .seconds(2)))
        try await callerSystem.shutdown()
        try await hostSystem.shutdown()
    }

    private func makeSystem(port: Int, address: String = "127.0.0.1") async throws -> IMActorSystem {
        var settings = IMActorSystemSettings(name: "discovery-test", host: address, port: port)
        settings.threadPoolSize = 1


        settings.errorTypes = [ActorAuthenticationError.self]

        return try await ActorRPCManifest.makeSystem("discovery-test", settings: settings)
    }

    private func publish(hostID: ActorHostID, signer: ActorSigningIdentity,
                         system: IMActorSystem, port: Int,
                         availableRooms: Int) async throws -> Published {
        let endpoint = DiscoveryTestEndpoint(actorSystem: system)
        let descriptor = try RoomClusterHostDescriptor(
            identity: .init(hostID: hostID, incarnationID: UUID()), endpointID: endpoint.id,
            address: endpoint.id.node.endpoint.host, port: port,
            accessibleShardIDs: ["untrusted-claim"], availableRooms: availableRooms, isHealthy: true)
        let beacon = RoomDiscoveryBeacon(actorSystem: system, descriptor: descriptor,
                                            signer: signer, state: .init())
        try system.publish(beacon, as: RoomDiscoveryBeacon.key(for: hostID))
        return .init(descriptor: descriptor, endpoint: endpoint, beacon: beacon)
    }

    private func waitUntil(discovery: RoomClusterDiscovery,
                           timeout: Duration = .seconds(10),
                           condition: @escaping () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                throw ActorAuthenticationError.overloaded
            }
            await discovery.pollOnce()
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitForLookup(system: IMActorSystem,
                               key: IMServiceKey<RoomDiscoveryBeacon>,
                               endpoint: IMEndpoint, count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while try await system.lookup(key, at: endpoint).count < count {
            guard ContinuousClock.now < deadline else {
                throw ActorAuthenticationError.overloaded
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

private struct Published {
    let descriptor: RoomClusterHostDescriptor
    let endpoint: DiscoveryTestEndpoint
    let beacon: RoomDiscoveryBeacon
}

private distributed actor DiscoveryTestEndpoint {
    typealias ActorSystem = IMActorSystem
}
