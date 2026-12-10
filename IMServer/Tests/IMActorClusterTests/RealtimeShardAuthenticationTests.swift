import Crypto
import IMActorSystem
import Foundation
import Synchronization
import IMActorContracts
import IMCore
import Testing
@testable import IMActorCluster

@Suite("Realtime partition signed calls and actual drain")
struct RealtimeShardAuthenticationTests {
    @Test("adding ingress keeps the fixed Core discovery binding and changing owner invalidates it")
    func fixedCoreIngressExtension() throws {
        let roster = ["a": "a", "b": "b"]
        let digest = try realtimeOwnerDigest(roster: roster, fixedOwnerNodeID: "a")
        #expect(try digest == realtimeOwnerDigest(roster: roster, allowedOwnerNodeIDs: ["a"]))
        #expect(throws: ActorAuthenticationError.invalidConfiguration) {
            try realtimeOwnerDigest(roster: roster, fixedOwnerNodeID: "missing")
        }
        #expect(try digest != realtimeOwnerDigest(roster: ["a": "changed"], fixedOwnerNodeID: "a"))
        let extended = roster.merging(["c": "c"]) { _, new in new }
        #expect(try digest == realtimeOwnerDigest(roster: extended, fixedOwnerNodeID: "a"))
        #expect(try digest != realtimeOwnerDigest(roster: extended, fixedOwnerNodeID: "b"))

        let multiDigest = try realtimeOwnerDigest(roster: roster, allowedOwnerNodeIDs: ["a", "b"])
        #expect(try multiDigest == realtimeOwnerDigest(roster: extended, allowedOwnerNodeIDs: ["b", "a"]))
        #expect(try multiDigest == realtimeOwnerDigest(roster: extended, fixedOwnerNodeID: encodeRealtimeOwnerNodeIDs(["a", "b"])))
        #expect(multiDigest != digest)
    }

    @Test("an unreachable Gateway neither interrupts the Core nor restores revoked authority")
    func gatewayOutageDoesNotChangeCoreAuthority() async throws {
        let f = try Fixture(), core = f.token.host
        let port = Int.random(in: 30_000...44_999)
        var settings = IMActorSystemSettings(name: "fixed-core", host: "127.0.0.1", port: port)
        settings.threadPoolSize = 1
        let system = try await ActorRPCManifest.makeSystem("fixed-core", settings: settings)
        let authority = try ActorServiceQualification(localNodeID: core.nodeID)
        let generation = try #require(authority.snapshot()).generation
        let peers: [RealtimeShardDiscoveryPeer] = [
            .init(nodeID: core.nodeID, serviceID: core.serviceID, address: "127.0.0.1", port: port),
            .init(nodeID: f.gateway.nodeID, serviceID: f.gateway.serviceID, address: "127.0.0.1", port: Int.random(in: 45_000...60_000))
        ]
        var handle: RealtimeShardTransportHandle?
        do {
            let transport = try buildRealtimeShardTransport(system: system, identity: core,
                address: "127.0.0.1", port: port, signer: f.receiver, trust: f.trust, serving: f.serving,
                serviceOwnerAccess: [f.caller.serviceID: ["rooms"]], discoveryPeers: peers, limits: .init(),
                serviceQualification: authority, fixedOwnerNodeID: core.nodeID)
            handle = transport
            try await transport.start()
            func waitForPoll(after previous: UInt64) async throws {
                let deadline = ContinuousClock.now + .seconds(15)
                while await transport.metricsSnapshot().discoveryPasses <= previous {
                    guard ContinuousClock.now < deadline else { throw ActorAuthenticationError.sessionExpired }
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            try await waitForPoll(after: 0)
            #expect(await transport.reachableNodeIDs() == [core.nodeID])
            #expect(authority.snapshot()?.generation == generation)
            authority.revoke()
            await #expect(throws: ActorAuthenticationError.forbidden) {
                try await transport.installPartitions([.init(token: f.token, remainingLeaseMilliseconds: 30_000)])
            }
            try await waitForPoll(after: transport.metricsSnapshot().discoveryPasses)
            #expect(authority.snapshot() == nil)
            #expect(await transport.stop(deadline: .now + .seconds(3)))
        } catch {
            _ = await handle?.stop(deadline: .now + .seconds(3))
            try? await system.shutdown()
            throw error
        }
        try await system.shutdown()
    }

    @Test func uuidTopicKeysNormalizeEveryEntryAndPreserveOpaqueCase() throws {
        let upper = "EED841A8-28BD-5C9D-8BDC-896DAEDCF9A3", lower = upper.lowercased()
        let direct = RealtimeTopicKey(kind: .userSync, id: upper)
        let other = RealtimeTopicKey(kind: .userSync, id: lower)
        #expect(direct == other && direct.id == lower && direct.partitionID() == other.partitionID())
        struct RawTopic: Encodable { let kind: RealtimeTopicKind; let id: String }
        let wire = try ActorProtobuf.encode(RawTopic(kind: .userSync, id: upper))
        let decoded = try ActorProtobuf.decode(RealtimeTopicKey.self, from: wire)
        #expect(decoded == direct)
        let encoded = try ActorProtobuf.encode(decoded)
        #expect(try ActorProtobuf.decode(RealtimeTopicKey.self, from: encoded) == other)
        let topic = RealtimeTopic(kind: .userSync, id: upper, owner: try .init(shardID: "users", epoch: 0))
        #expect(RealtimeTopicKey(topic) == direct)
        #expect(Set([direct, other, decoded]).count == 1)
        #expect(RealtimeTopicKey(kind: .userSync, id: "Opaque-User").id == "Opaque-User")
        #expect(RealtimeTopicKey(kind: .userSync, id: "Opaque-User") != .init(kind: .userSync, id: "opaque-user"))
    }

    @Test func partitionEncodingIsStableAndOwnerIndependent() throws {
        #expect(RealtimeTopicKey(kind: .roomEvents, id: "room-1").partitionID() == 255)
        #expect(RealtimeTopicKey(kind: .userSync, id: "user-1").partitionID() == 27)
        let a = RealtimeTopic(kind: .roomEvents, id: "room-1", owner: try .init(shardID: "a", epoch: 1))
        let b = RealtimeTopic(kind: .roomEvents, id: "room-1", owner: try .init(shardID: "b", epoch: 99))
        #expect(RealtimeTopicKey(a) == RealtimeTopicKey(b))
    }

    @Test func cachedLeaseDurationUsesItsOriginalMonotonicDeadline() throws {
        let f = try Fixture()
        let descriptor = RealtimeShardDescriptor(token: f.token, endpointReference: Data([1]),
            address: "localhost", port: 7337, remainingLeaseMilliseconds: 10_000)
        let began = ContinuousClock.now, deadline = began + .seconds(10)
        #expect(realtimeShardDescriptorSnapshot(descriptor, expiresAt: deadline, now: began + .seconds(3))?.remainingLeaseMilliseconds == 7_000)
        #expect(realtimeShardDescriptorSnapshot(descriptor, expiresAt: deadline, now: deadline) == nil)
        #expect(realtimeShardDescriptorSnapshot(descriptor, expiresAt: deadline, now: deadline + .seconds(1)) == nil)
        #expect(realtimeShardDescriptorSnapshot(descriptor, expiresAt: began + .seconds(20), now: began + .seconds(3))?.remainingLeaseMilliseconds == 10_000)
    }

    @Test(arguments: [false, true]) func controlIdentityPublishAuthorityAndReplay(dynamic: Bool) async throws {
        let f = try Fixture(dynamic: dynamic)
        let grant = try await f.open()
        let request = f.control()
        let packet = try f.packet(.control(request), grant: grant, sequence: 1)
        let response = try await f.inbound.exchange(packet)
        let (reply, _) = try f.trust.verify(response, as: ShardReply.self, maximumBytes: 16_384)
        guard case .control(let result) = reply.result else { Issue.record("wrong reply kind"); return }
        #expect(result.appliedRevision == 0) // Renewal does not mutate the subscription revision.
        await #expect(throws: ActorAuthenticationError.replay) { try await f.inbound.exchange(packet) }
        let substituted = RealtimeShardControlRequest(token: f.token,
            session: .init(gateway: .init(identity: .init(nodeID: "other", serviceID: "other", incarnationID: f.gateway.incarnationID),
                endpointReference: Data([1]), address: "localhost", port: 7337), sessionID: UUID(), sessionGeneration: 1),
            baseRevision: 0, nextRevision: 0, mutation: .renew, payloadFingerprint: Data(repeating: 0, count: 32))
        await #expect(throws: ActorAuthenticationError.wrongRecipient) {
            try await f.inbound.exchange(f.packet(.control(substituted), grant: grant, sequence: 2))
        }
        let forbidden = RealtimeShardPublishRequest(token: f.token,
            topic: .init(kind: .roomEvents, id: f.room.rawValue, owner: try .init(shardID: "forbidden", epoch: 0)),
            payload: .roomWake(roomID: f.room, highWatermark: 1))
        await #expect(throws: ActorAuthenticationError.forbidden) {
            try await f.inbound.exchange(f.packet(.publish(forbidden), grant: grant, sequence: 2))
        }
        let publish = RealtimeShardPublishRequest(token: f.token,
            topic: .init(kind: .roomEvents, id: f.room.rawValue, owner: try .init(shardID: "rooms", epoch: 0)),
            payload: .roomWake(roomID: f.room, highWatermark: 1))
        let published = try await f.inbound.exchange(f.packet(.publish(publish), grant: grant, sequence: 2))
        let (publishedReply, _) = try f.trust.verify(published, as: ShardReply.self, maximumBytes: 16_384)
        guard case .publish(let acceptance) = publishedReply.result else { Issue.record("wrong publish reply"); return }
        #expect(acceptance == .acceptedAsWatermark)
        #expect(await f.serving.calls == 2)
    }

    @Test func stopKeepsActuallyStartedControlUntilItsReplyCompletes() async throws {
        let f = try Fixture(held: true)
        let grant = try await f.open()
        let packet = try f.packet(.control(f.control()), grant: grant, sequence: 1)
        let actual = Task { try await f.inbound.exchange(packet) }
        await f.serving.waitForEntry()
        #expect(await f.inbound.stop(deadline: .now) == false)
        await #expect(throws: ActorAuthenticationError.overloaded) {
            try await f.inbound.exchange(f.packet(.control(f.control()), grant: grant, sequence: 2))
        }
        await f.serving.release()
        let response = try await actual.value
        let (reply, _) = try f.trust.verify(response, as: ShardReply.self, maximumBytes: 16_384)
        #expect(reply.sequence == 1)
        #expect(await f.inbound.stop(deadline: .now + .seconds(1)))
    }

    @Test func discoveryAuthenticatesRequesterRosterAndRecipient() throws {
        let f = try Fixture(), digest = Data(repeating: 7, count: 32), challenge = UUID()
        let roster = [f.gateway.nodeID: f.gateway.serviceID, f.token.host.nodeID: f.token.host.serviceID]
        func verify(_ request: ShardDiscoveryRequest, signer: ActorSigningIdentity) throws -> ShardDiscoveryRequest {
            try verifyShardDiscoveryRequest(signer.sign(request, maximumBytes: 16_384), trust: f.trust,
                recipient: f.token.host, roster: roster, rosterDigest: digest, membershipRevision: 1)
        }
        let request = ShardDiscoveryRequest(requester: f.gateway, recipientNodeID: f.token.host.nodeID, challenge: challenge, rosterDigest: digest, membershipRevision: 1)
        let accepted = try verify(request, signer: f.caller)
        #expect(accepted.requester == f.gateway && accepted.challenge == challenge)
        for revision in [UInt64(0), 2, UInt64.max] {
            #expect(throws: ActorAuthenticationError.self) {
                try verify(.init(requester: f.gateway, recipientNodeID: f.token.host.nodeID,
                    challenge: challenge, rosterDigest: digest, membershipRevision: revision), signer: f.caller)
            }
        }
        #expect(throws: ActorAuthenticationError.self) {
            try verify(.init(requester: f.gateway, recipientNodeID: "other", challenge: challenge, rosterDigest: digest, membershipRevision: 1), signer: f.caller)
        }
        #expect(throws: ActorAuthenticationError.self) {
            try verify(.init(requester: f.gateway, recipientNodeID: f.token.host.nodeID, challenge: challenge, rosterDigest: Data(), membershipRevision: 1), signer: f.caller)
        }
        #expect(throws: ActorAuthenticationError.self) {
            try verify(.init(requester: f.token.host, recipientNodeID: f.token.host.nodeID, challenge: challenge, rosterDigest: digest, membershipRevision: 1), signer: f.caller)
        }
    }

    @Test func discoveryAllowsCallerOnlyRealtimePublisherOutsideRosterAndRejectsUnauthorizedService() throws {
        let digest = Data(repeating: 9, count: 32), challenge = UUID()
        let receiverKey = Curve25519.Signing.PrivateKey()
        let accountKey = Curve25519.Signing.PrivateKey()
        let unauthorizedKey = Curve25519.Signing.PrivateKey()

        let receiver = try ActorSigningIdentity(serviceID: ActorServiceID("partition"), privateKey: receiverKey.rawRepresentation)
        let accountCaller = try ActorSigningIdentity(serviceID: ActorServiceID("account"), privateKey: accountKey.rawRepresentation)
        let unauthorizedCaller = try ActorSigningIdentity(serviceID: ActorServiceID("policy-only"), privateKey: unauthorizedKey.rawRepresentation)

        let trust = try ActorTrustStore(services: [
            try ActorTrustedService(
                serviceID: receiver.serviceID,
                publicKey: receiverKey.publicKey.rawRepresentation,
                permissions: [.realtimePublish, .realtimeReceive],
                gatewayNodeIDs: ["partition-node"]
            ),
            try ActorTrustedService(
                serviceID: accountCaller.serviceID,
                publicKey: accountKey.publicKey.rawRepresentation,
                permissions: [.realtimePublish],
                gatewayNodeIDs: []
            ),
            try ActorTrustedService(
                serviceID: unauthorizedCaller.serviceID,
                publicKey: unauthorizedKey.publicKey.rawRepresentation,
                permissions: [.policyMutation],
                gatewayNodeIDs: []
            ),
        ])

        let recipient = GatewayRealtimeIdentity(nodeID: "partition-node", serviceID: "partition", incarnationID: UUID())
        let roster = ["partition-node": "partition", "gateway-node": "gateway"]

        // Caller-only account service with .realtimePublish permission (not in Gateway roster) succeeds.
        let accountIdentity = GatewayRealtimeIdentity(nodeID: "account", serviceID: "account", incarnationID: UUID())
        let accountRequest = ShardDiscoveryRequest(
            requester: accountIdentity,
            recipientNodeID: recipient.nodeID,
            challenge: challenge,
            rosterDigest: digest,
            membershipRevision: 1
        )
        let verified = try verifyShardDiscoveryRequest(
            accountCaller.sign(accountRequest, maximumBytes: 16_384),
            trust: trust,
            recipient: recipient,
            roster: roster,
            rosterDigest: digest,
            membershipRevision: 1
        )
        #expect(verified.requester == accountIdentity && verified.challenge == challenge)

        // Caller-only service claiming a roster nodeID that belongs to a different service is rejected.
        let spoofedRosterNode = GatewayRealtimeIdentity(nodeID: "gateway-node", serviceID: "account", incarnationID: UUID())
        #expect(throws: ActorAuthenticationError.self) {
            try verifyShardDiscoveryRequest(
                accountCaller.sign(
                    ShardDiscoveryRequest(
                        requester: spoofedRosterNode,
                        recipientNodeID: recipient.nodeID,
                        challenge: challenge,
                        rosterDigest: digest,
                        membershipRevision: 1
                    ),
                    maximumBytes: 16_384
                ),
                trust: trust,
                recipient: recipient,
                roster: roster,
                rosterDigest: digest,
                membershipRevision: 1
            )
        }

        // Service without .realtimePublish or .realtimeReceive permission is rejected.
        let unauthorizedIdentity = GatewayRealtimeIdentity(nodeID: "policy-only", serviceID: "policy-only", incarnationID: UUID())
        #expect(throws: ActorAuthenticationError.forbidden) {
            try verifyShardDiscoveryRequest(
                unauthorizedCaller.sign(
                    ShardDiscoveryRequest(
                        requester: unauthorizedIdentity,
                        recipientNodeID: recipient.nodeID,
                        challenge: challenge,
                        rosterDigest: digest,
                        membershipRevision: 1
                    ),
                    maximumBytes: 16_384
                ),
                trust: trust,
                recipient: recipient,
                roster: roster,
                rosterDigest: digest,
                membershipRevision: 1
            )
        }
    }

    @Test func softReferenceSuspensionDrainsAndReauthenticatesSameIncarnation() async throws {
        let f = try Fixture(held: true)
        let port = Int.random(in: 30_000...60_000)
        var settings = IMActorSystemSettings(name: "shard-soft-reference", host: "127.0.0.1", port: port)
        settings.threadPoolSize = 1

        let system = try await ActorRPCManifest.makeSystem("shard-soft-reference", settings: settings)
        let inbound = RealtimeShardInbound(identity: f.token.host, signer: f.receiver, trust: f.trust,
            serving: f.serving, serviceOwnerAccess: [f.caller.serviceID: ["rooms"]], limits: .init())
        let endpoint = RealtimeShardEndpoint(actorSystem: system, service: inbound)
        let bytes = try ActorProtobuf.encode(endpoint.id); inbound.bindEndpointReference(bytes)
        let target = GatewayRealtimeDescriptor(identity: f.token.host, endpointReference: bytes, address: "127.0.0.1", port: port)
        let sender = try RealtimeShardSender(system: system, signer: f.caller, trust: f.trust, limits: .init(), incarnation: f.gateway.incarnationID)
        do { _ = try await sender.exchange(.control(f.control()), to: target); Issue.record("first-use reference was automatically admitted") }
        catch { #expect(error as? ActorAuthenticationError == .sessionExpired) }
        try await sender.installAuthenticatedReference(target)
        let first = Task { try await sender.exchange(.control(f.control()), to: target) }
        await f.serving.waitForEntry()
        #expect(!(await sender.beginRetirement(f.token.host, reference: bytes)))
        do { _ = try await sender.exchange(.control(f.control()), to: target); Issue.record("suspended reference accepted a new call") }
        catch { #expect(error as? ActorAuthenticationError == .sessionExpired) }
        let successorIdentity = GatewayRealtimeIdentity(nodeID: f.token.host.nodeID, serviceID: f.token.host.serviceID, incarnationID: UUID())
        let successor = GatewayRealtimeDescriptor(identity: successorIdentity, endpointReference: bytes, address: "127.0.0.1", port: port)
        try await sender.installAuthenticatedReference(successor, observation: 2)
        do { try await sender.installAuthenticatedReference(target, observation: 1); Issue.record("late discovery replaced current admission") }
        catch { #expect(error as? ActorAuthenticationError == .sessionExpired) }
        #expect(await sender.beginRetirement(successorIdentity, reference: bytes))
        #expect(!(await sender.beginRetirement(f.token.host, reference: bytes)))
        do { _ = try await sender.exchange(.control(f.control()), to: successor); Issue.record("old retirement reopened successor admission") }
        catch { #expect(error as? ActorAuthenticationError == .sessionExpired) }
        await f.serving.release()
        _ = try await first.value // A dispatched old-generation reply remains valid.

        #expect(await sender.beginRetirement(f.token.host, reference: bytes))
        try await sender.installAuthenticatedReference(target, observation: 3)
        let topic = RealtimeTopic(kind: .roomEvents, id: f.room.rawValue, owner: try .init(shardID: "rooms", epoch: 1))
        let second = try await sender.exchange(.publish(.init(token: f.token, topic: topic, payload: .roomWake(roomID: f.room, highWatermark: 1))), to: target)
        if case .publish(.acceptedAsWatermark) = second {} else { Issue.record("same-incarnation reauthenticated call failed") }
        #expect(await f.serving.calls == 2)
        #expect(await sender.stop(deadline: .now + .seconds(2)))
        #expect(await inbound.stop(deadline: .now + .seconds(2)))
        try await system.shutdown()
    }

    @Test func samePartitionMissesShareSignedDiscoveryDespitePartialCancellation() async throws {
        let revision: UInt64 = 1
        let f = try Fixture()
        let callerPort = Int.random(in: 30_000...44_999), peerPort = Int.random(in: 45_000...60_000)
        var callerSettings = IMActorSystemSettings(name: "shard-miss-caller", host: "127.0.0.1", port: callerPort)
        callerSettings.threadPoolSize = 1;
        var peerSettings = IMActorSystemSettings(name: "shard-miss-peer", host: "127.0.0.1", port: peerPort)
        peerSettings.threadPoolSize = 1;
        let callerSystem = try await ActorRPCManifest.makeSystem("shard-miss-caller", settings: callerSettings)
        let peerSystem = try await ActorRPCManifest.makeSystem("shard-miss-peer", settings: peerSettings)
        let peers: [RealtimeShardDiscoveryPeer] = [
            .init(nodeID: f.gateway.nodeID, serviceID: f.gateway.serviceID, address: "127.0.0.1", port: callerPort),
            .init(nodeID: f.token.host.nodeID, serviceID: f.token.host.serviceID, address: "127.0.0.1", port: peerPort)
        ]
        let roster = Dictionary(uniqueKeysWithValues: peers.map { ($0.nodeID, $0.serviceID) })
        let qualification = try ActorServiceQualification(localNodeID: f.gateway.nodeID)
        let digest = try realtimeOwnerDigest(roster: roster, fixedOwnerNodeID: f.token.host.nodeID)
        let inbound = RealtimeShardInbound(identity: f.token.host, signer: f.receiver, trust: f.trust,
            serving: f.serving, serviceOwnerAccess: [f.caller.serviceID: ["rooms"]], limits: .init())
        let endpoint = RealtimeShardEndpoint(actorSystem: peerSystem, service: inbound)
        let reference = try ActorProtobuf.encode(endpoint.id); inbound.bindEndpointReference(reference)
        let publisher = RealtimeShardPublisher(identity: f.token.host, signer: f.receiver, endpointID: endpoint.id,
            endpointReference: reference, trust: f.trust, roster: roster, rosterDigest: digest, membershipRevision: revision)
        try await publisher.install([.init(token: f.token, remainingLeaseMilliseconds: 30_000)], membershipRevision: revision)
        let beacon = RealtimeShardDiscoveryBeacon(actorSystem: peerSystem, publisher: publisher)
        try peerSystem.publish(beacon, as: RealtimeShardDiscoveryBeacon.key(nodeID: f.token.host.nodeID))
        callerSystem.connect(host: "127.0.0.1", port: peerPort)
        let transport = try buildRealtimeShardTransport(system: callerSystem, identity: f.gateway,
            address: "127.0.0.1", port: callerPort, signer: f.caller, trust: f.trust,
            serving: f.serving, serviceOwnerAccess: [f.caller.serviceID: ["rooms"]], discoveryPeers: peers, limits: .init(),
            serviceQualification: qualification, fixedOwnerNodeID: f.token.host.nodeID)
        let generation = try #require(qualification.snapshot()).generation
        await #expect(throws: ActorAuthenticationError.forbidden) {
            try await transport.installPartitions([.init(token: f.token, remainingLeaseMilliseconds: 30_000)])
        }
        let barrier = SignedDiscoveryExecutorBarrier()
        var held: Task<Bool, Never>?
        var calls: [Task<RealtimeShardDescriptor, any Error>] = []
        do {
            let readyDeadline = ContinuousClock.now + .seconds(10)
            while try await callerSystem.lookup(RealtimeShardDiscoveryBeacon.key(nodeID: f.token.host.nodeID), at: peerSystem.node.endpoint).isEmpty {
                guard ContinuousClock.now < readyDeadline else { throw ActorAuthenticationError.sessionExpired }
                await Task.yield()
            }
            held = Task { await publisher.holdExecutorForSignedDiscovery(barrier) }
            while !barrier.entered.withLock({ $0 }) { await Task.yield() }
            try await transport.start()
            calls = (0..<100).map { _ in Task { try await transport.resolve(partitionID: f.token.partitionID) } }
            let entryDeadline = ContinuousClock.now + .seconds(1)
            while await transport.metricsSnapshot().cacheMisses < 100 {
                guard ContinuousClock.now < entryDeadline else { throw ActorAuthenticationError.sessionExpired }
                await Task.yield()
            }
            let heldMetrics = await transport.metricsSnapshot()
            // discoveryPasses counts settled passes (pollFinished), not starts.
            // The signed-response executor is still held, so this one actual
            // pass must be active and none may have completed yet.
            #expect(heldMetrics.discoveryPasses == 0, "settled passes while held: \(heldMetrics.discoveryPasses)")
            #expect(heldMetrics.discoveryActive == 1, "active passes while held: \(heldMetrics.discoveryActive)")
            for call in calls.prefix(25) { call.cancel() }
            for call in calls.prefix(25) {
                do { _ = try await call.value; Issue.record("cancelled discovery waiter resolved") }
                catch { #expect(error is CancellationError) }
            }
            #expect(await transport.metricsSnapshot().discoveryActive == 1)
            barrier.release.signal()
            #expect(await held?.value == true)
            for call in calls.dropFirst(25) { #expect(try await call.value.token == f.token) }
            let result = await transport.metricsSnapshot()
            #expect(result.cacheMisses == 100 && result.cachedPartitions == 1)
            #expect(result.discoveryPasses == 1)
            let topic = RealtimeTopic(kind: .roomEvents, id: f.room.rawValue,
                owner: try .init(shardID: "rooms", epoch: 0))
            let callsBefore = await f.serving.calls
            for sequence in 1...10_000 {
                let cached = try await transport.resolve(partitionID: f.token.partitionID)
                #expect(cached.token == f.token)
                let reply = try await transport.publish(cached, request: .init(token: cached.token,
                    topic: topic, payload: .roomWake(roomID: f.room, highWatermark: UInt64(sequence))))
                #expect(reply == .acceptedAsWatermark)
            }
            let hot = await transport.metricsSnapshot()
            #expect(hot.cacheHits == result.cacheHits + 10_000)
            #expect(hot.cacheMisses == result.cacheMisses)
            #expect(await f.serving.calls == callsBefore + 10_000)
            #expect(qualification.snapshot()?.generation == generation)
            // Periodic discovery runs independently; the exact hit/miss counts
            // establish that these calls did not enter cold discovery.
            #expect(await transport.stop(deadline: .now + .seconds(2)))
            #expect(qualification.snapshot() == nil)
            let settled = await transport.metricsSnapshot()
            #expect(settled.discoveryActive == 0 && settled.pendingHandshakes == 0)
            #expect(await inbound.stop(deadline: .now + .seconds(2)))
            try await callerSystem.shutdown(); try await peerSystem.shutdown()
        } catch {
            barrier.release.signal()
            _ = await held?.value
            for call in calls { call.cancel() }
            for call in calls { _ = await call.result }
            _ = await transport.stop(deadline: .now + .seconds(2))
            _ = await inbound.stop(deadline: .now + .seconds(2))
            try? await callerSystem.shutdown(); try? await peerSystem.shutdown()
            throw error
        }
    }

    @Test(arguments: ["release", "cancel", "retire", "stop", "deadline", "queueFull"])
    func controlsWaitForActualPeerCapacity(action: String) async throws {
        let f = try Fixture(held: true)
        let port = Int.random(in: 30_000...60_000)
        var settings = IMActorSystemSettings(name: "control-admission-\(action)", host: "127.0.0.1", port: port)
        settings.threadPoolSize = 1

        let system = try await ActorRPCManifest.makeSystem("control-admission-\(action)", settings: settings)
        let inbound = RealtimeShardInbound(identity: f.token.host, signer: f.receiver, trust: f.trust,
            serving: f.serving, serviceOwnerAccess: [f.caller.serviceID: ["rooms"]], limits: .init())
        let endpoint = RealtimeShardEndpoint(actorSystem: system, service: inbound)
        let bytes = try ActorProtobuf.encode(endpoint.id); inbound.bindEndpointReference(bytes)
        let target = GatewayRealtimeDescriptor(identity: f.token.host, endpointReference: bytes,
            address: "127.0.0.1", port: port)
        let sender = try RealtimeShardSender(system: system, signer: f.caller, trust: f.trust,
            limits: .init(callTimeout: .seconds(10)), incarnation: f.gateway.incarnationID)
        var calls: [Task<ShardResult, any Error>] = []
        do {
            try await sender.installAuthenticatedReference(target)
            for _ in 0..<2 { calls.append(Task { try await sender.exchange(.control(f.control()), to: target) }) }
            try await waitForControlState { await f.serving.calls == 2 }
            let count = action == "queueFull" ? 256 : 1
            for _ in 0..<count {
                calls.append(Task {
                    try await sender.exchange(.control(f.control()), to: target,
                        admissionDeadline: action == "deadline" ? .now + .milliseconds(100) : nil)
                })
            }
            try await waitForControlState { await sender.metrics().9 == count }
            let held = await sender.metrics()
            #expect(held.0 == 2 && held.2 == 2 && held.6 == 0)
            switch action {
            case "cancel":
                calls[2].cancel()
                await #expect(throws: CancellationError.self) { try await calls[2].value }
            case "retire":
                #expect(!(await sender.beginRetirement(f.token.host, reference: bytes)))
                await #expect(throws: ActorAuthenticationError.sessionExpired) { try await calls[2].value }
            case "stop":
                #expect(!(await sender.stop(deadline: .now)))
                await #expect(throws: ActorAuthenticationError.overloaded) { try await calls[2].value }
            case "deadline":
                await #expect(throws: ActorAuthenticationError.overloaded) { try await calls[2].value }
                #expect(await sender.metrics().8[.control]?[.queueTimeout] == 1)
            case "queueFull":
                await #expect(throws: ActorAuthenticationError.overloaded) {
                    try await sender.exchange(.control(f.control()), to: target)
                }
                #expect(await sender.metrics().8[.control]?[.queueFull] == 1)
                for call in calls.dropFirst(2) { call.cancel() }
                for call in calls.dropFirst(2) { _ = await call.result }
            default: break
            }
            if action != "release" { try await waitForControlState { await sender.metrics().9 == 0 } }
            // A cancelled/expired waiter must not release either dispatched RPC.
            #expect(await sender.metrics().2 == 2)
            await f.serving.release()
            for call in calls.prefix(2) { _ = try await call.value }
            if action == "release" {
                _ = try await calls[2].value
                #expect(await f.serving.calls == 3)
                #expect(await sender.metrics().6 == 0)
            } else { #expect(await f.serving.calls == 2) }
            #expect(await sender.metrics().9 == 0)
            #expect(await sender.stop(deadline: .now + .seconds(2)))
            #expect(await inbound.stop(deadline: .now + .seconds(2)))
            try await system.shutdown()
        } catch {
            for call in calls { call.cancel() }
            await f.serving.release()
            for call in calls { _ = await call.result }
            _ = await sender.stop(deadline: .now + .seconds(2))
            _ = await inbound.stop(deadline: .now + .seconds(2))
            try? await system.shutdown()
            throw error
        }
    }
    private func waitForControlState(_ ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await ready()) {
            guard ContinuousClock.now < deadline else { throw ActorAuthenticationError.overloaded }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private struct Fixture: Sendable {
        let caller: ActorSigningIdentity
        let receiver: ActorSigningIdentity
        let trust: ActorTrustStore
        let gateway: GatewayRealtimeIdentity
        let token: RealtimeShardToken
        let room: RoomID
        let serving: Serving
        let inbound: RealtimeShardInbound
        init(held: Bool = false, dynamic: Bool = false) throws {
            let room = RoomID(uuid: UUID()); self.room = room
            let callerKey = Curve25519.Signing.PrivateKey(), receiverKey = Curve25519.Signing.PrivateKey()
            caller = try .init(serviceID: ActorServiceID("gateway"), privateKey: callerKey.rawRepresentation)
            receiver = try ActorSigningIdentity(serviceID: ActorServiceID("partition"), privateKey: receiverKey.rawRepresentation)
            let callerTrust = try ActorTrustedService(serviceID: caller.serviceID, publicKey: callerKey.publicKey.rawRepresentation,
                permissions: [.realtimePublish, .realtimeReceive], gatewayNodeIDs: ["gateway-node"], sourceIDs: ["rooms"])
            let authorityKey = Curve25519.Signing.PrivateKey(), authorityID = try ActorServiceID("authority"), deployment = UUID()
            let authority = try ActorSigningIdentity(serviceID: authorityID, privateKey: authorityKey.rawRepresentation)
            var services = [try ActorTrustedService(serviceID: receiver.serviceID, publicKey: receiverKey.publicKey.rawRepresentation,
                permissions: [.realtimePublish, .realtimeReceive], gatewayNodeIDs: ["partition-node"]),
                try ActorTrustedService(serviceID: authorityID, publicKey: authorityKey.publicKey.rawRepresentation, permissions: [])]
            if !dynamic { services.append(callerTrust) }
            trust = try .init(services: services, admissionAuthority: .init(deploymentID: deployment, serviceID: authorityID))
            gateway = .init(nodeID: "gateway-node", serviceID: "gateway", incarnationID: UUID())
            let identity = GatewayRealtimeIdentity(nodeID: "partition-node", serviceID: "partition", incarnationID: UUID())
            token = .init(partitionID: RealtimeTopicKey(kind: .roomEvents, id: room.rawValue).partitionID(), host: identity, epoch: 1, leaseToken: UUID())
            serving = Serving(held: held)
            inbound = .init(identity: identity, signer: receiver, trust: trust, serving: serving,
                serviceOwnerAccess: dynamic ? [:] : [caller.serviceID: ["rooms"]], limits: .init())
            inbound.bindEndpointReference(Data([7]))
            if dynamic {
                try trust.admitAuthorizedServices(authority.sign(ActorTrustAdmission(deploymentID: deployment,
                    services: [callerTrust]), maximumBytes: 262_144))
            }
        }
        func open() async throws -> RealtimeGrant {
            let hello = RealtimeHello(serviceID: caller.serviceID, version: 1, callerIncarnation: gateway.incarnationID,
                recipient: token.host, handshakeID: UUID(), endpointDigest: Data(SHA256.hash(data: Data([7]))))
            let response = try await inbound.openSession(caller.sign(hello, maximumBytes: 16_384))
            return try trust.verify(response, as: RealtimeGrant.self, maximumBytes: 16_384).0
        }
        func control() -> RealtimeShardControlRequest {
            .init(token: token, session: .init(gateway: .init(identity: gateway, endpointReference: Data([1]),
                address: "localhost", port: 7337), sessionID: UUID(), sessionGeneration: 1),
                baseRevision: 0, nextRevision: 0, mutation: .renew, payloadFingerprint: Data(repeating: 0, count: 32))
        }
        func packet(_ operation: ShardOperation, grant: RealtimeGrant, sequence: UInt64) throws -> ActorSignedPacket {
            try caller.sign(ShardCall(serviceID: caller.serviceID, version: 1, callerIncarnation: gateway.incarnationID,
                recipient: token.host, sessionID: grant.sessionID, sequence: sequence, attemptID: UUID(), operation: operation), maximumBytes: 262_144)
        }
    }
    private actor Serving: RealtimeShardServing {
        let held: Bool
        var calls = 0
        var entryWaiters: [CheckedContinuation<Void, Never>] = []
        var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        var released = false
        init(held: Bool) { self.held = held }
        func waitForEntry() async { if calls > 0 { return }; await withCheckedContinuation { entryWaiters.append($0) } }
        func release() { released = true; releaseWaiters.forEach { $0.resume() }; releaseWaiters.removeAll() }
        func control(_ request: RealtimeShardControlRequest) async throws -> RealtimeShardControlReply {
            calls += 1; entryWaiters.forEach { $0.resume() }; entryWaiters.removeAll()
            if held && !released { await withCheckedContinuation { releaseWaiters.append($0) } }
            return .init(appliedRevision: request.nextRevision, remainingSessionMilliseconds: 10_000, status: .applied)
        }
        func publish(_ request: RealtimeShardPublishRequest) async throws -> RealtimeShardPublishReply {
            calls += 1; return .acceptedAsWatermark
        }
    }
}

// Test-only actor-executor barrier. The production signed advertisement and
// verification execute unchanged after release; no discovery result is mocked.
private final class SignedDiscoveryExecutorBarrier: @unchecked Sendable {
    let entered = Mutex(false)
    let release = DispatchSemaphore(value: 0)
}
private extension RealtimeShardPublisher {
    func holdExecutorForSignedDiscovery(_ barrier: SignedDiscoveryExecutorBarrier) -> Bool {
        barrier.entered.withLock { $0 = true }
        return barrier.release.wait(timeout: .now() + 2) == .success
    }
}
