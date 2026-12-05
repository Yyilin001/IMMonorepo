import Crypto
import Distributed
@testable import IMActorSystem
import Foundation
import IMV2ActorContracts
import IMV2Core
@testable import IMV2ServerGateway
import IMV2ServerContracts
import IMV2ServerApplication
import NIOCore
import Synchronization
import Testing
@testable import IMV2ActorCluster

@Suite("Room subscription real Cluster transport", .serialized)
struct V2RoomSubscriptionNetworkTests {
    @Test("unknown delivery peers return retryable reset without spending the RPC budget on membership")
    func deliveryOpenDoesNotWaitForMembership() async throws {
        let system = try await makeSystem(name: "delivery-membership-budget", port: Int.random(in: 30_000...44_999))
        let keys = try Keys()
        let identity = V2GatewayRealtimeIdentity(nodeID: "gateway", serviceID: "gateway", incarnationID: UUID())
        let inbound = V2GatewayRealtimeInbound(identity: identity, signer: keys.gateway, trust: keys.trust,
            ingress: RejectingIngress(), serviceOwnerAccess: [keys.publisher.serviceID: ["rooms"]], limits: .init())
        let authority = V2GatewayRoomSubscriptionAuthority()
        let ingress = V2GatewayRoomSubscriptionIngress(authority: authority, offerEvent: { _, _ in }, offerHead: { _, _ in })
        let sender = V2RealtimeClusterSender(system: system, signer: keys.gateway, trust: keys.trust, limits: .init())
        let reference = Data([1, 2, 3])
        inbound.bindEndpointReference(reference)
        var failure: (any Error)?
        do {
            try await inbound.configureRoomSubscription(ingress)
            await inbound.startDeliveryLifecycle(system: system, sender: sender)
            let hello = RealtimeHello(serviceID: keys.publisher.serviceID, version: 1, callerIncarnation: UUID(),
                recipient: identity, handshakeID: UUID(), endpointDigest: Data(SHA256.hash(data: reference)))
            let grantPacket = try await inbound.openSession(keys.publisher.sign(hello, maximumBytes: 16_384))
            let grant = try keys.trust.verify(grantPacket, as: RealtimeGrant.self, maximumBytes: 16_384).0
            let delivery = V2RoomDeliverySession(host: .init(hostID: .init(uuid: UUID()), incarnationID: UUID()),
                gateway: identity, generation: 1)
            // The endpoint is the actual local listener, but incarnation zero
            // can never be a generated native member. No unrelated port is contacted.
            let absent = IMNode(id: system.node.id, incarnationID: UUID(), endpoint: system.node.endpoint)
            let began = ContinuousClock.now
            for sequence in UInt64(1)...4 {
                let call = RoomDeliverySessionCall(serviceID: keys.publisher.serviceID, version: 1,
                    callerIncarnation: hello.callerIncarnation, recipient: identity, sessionID: grant.sessionID,
                    sequence: sequence, attemptID: UUID(), sourceNode: absent, sourceShardID: "rooms",
                    pulse: .init(session: delivery, kind: .open, sequence: 1))
                let packet = try await inbound.deliverySession(keys.publisher.sign(call, maximumBytes: 16_384))
                let reply = try keys.trust.verify(packet, as: RoomDeliverySessionReply.self, maximumBytes: 16_384).0
                #expect(reply.result == .resetRequired)
                #expect(authority.sessionGate(delivery, serviceID: "publisher") == nil)
            }
            #expect(began.duration(to: .now) < .seconds(1))
            #expect(await inbound.deliveryPeerJoinRequestCount == 1)
            // A retry can establish the same uninstalled generation once its
            // exact peer is observed; the rejected opens grant no authority.
            var accepted = false, sequence: UInt64 = 5
            let limit = ContinuousClock.now + .seconds(2)
            while !accepted {
                let call = RoomDeliverySessionCall(serviceID: keys.publisher.serviceID, version: 1,
                    callerIncarnation: hello.callerIncarnation, recipient: identity, sessionID: grant.sessionID,
                    sequence: sequence, attemptID: UUID(), sourceNode: system.node, sourceShardID: "rooms",
                    pulse: .init(session: delivery, kind: .open, sequence: 1))
                let packet = try await inbound.deliverySession(keys.publisher.sign(call, maximumBytes: 16_384))
                let reply = try keys.trust.verify(packet, as: RoomDeliverySessionReply.self, maximumBytes: 16_384).0
                accepted = reply.result == .accepted
                try #require(ContinuousClock.now < limit)
                sequence += 1
                if !accepted { try await Task.sleep(for: .milliseconds(5)) }
            }
            #expect(authority.sessionGate(delivery, serviceID: "publisher") != nil)
        } catch { failure = error }
        await inbound.stop()
        #expect(await sender.stop(deadline: .now + .seconds(2)))
        await authority.shutdown()
        try await system.shutdown()
        if let failure { throw failure }
    }

    @Test("ordinary callbacks share global sixteen and per-peer two admission")
    func sharedCallbackAdmission() async throws {
        let system = try await makeSystem(name: "callback-budget", port: Int.random(in: 30_000...44_999))
        let keys = try Keys()
        let sender = V2RealtimeClusterSender(system: system, signer: keys.publisher,
            trust: keys.trust, limits: .init(maximumConcurrentCalls: 16))
        let peers = (0..<9).map { V2GatewayRealtimeIdentity(nodeID: "peer-\($0)",
            serviceID: "gateway", incarnationID: UUID()) }
        // A message prefix on the same Gateway cannot consume an ordinary
        // per-peer slot. All actual calls still consume a global slot.
        for _ in 0..<4 { try await sender.acquireRoomMessages(to: peers[0]) }
        await #expect(throws: V2ActorAuthenticationError.overloaded) {
            try await sender.acquireRoomMessages(to: peers[0])
        }
        try await sender.acquireCallback(to: peers[0])
        await sender.releaseCallback(to: peers[0])
        for _ in 0..<4 { await sender.releaseRoomMessages(to: peers[0]) }
        for peer in peers.prefix(8) {
            try await sender.acquireCallback(to: peer)
            try await sender.acquireCallback(to: peer)
        }
        await #expect(throws: V2ActorAuthenticationError.overloaded) {
            try await sender.acquireCallback(to: peers[8])
        }
        await sender.releaseCallback(to: peers[0])
        try await sender.acquireCallback(to: peers[8])
        // Leave global capacity available so this rejection proves the peer cap.
        await sender.releaseCallback(to: peers[8])
        await #expect(throws: V2ActorAuthenticationError.overloaded) {
            try await sender.acquireCallback(to: peers[1])
        }
        // A shutdown deadline does not settle outstanding ownership. The
        // sender stays closed until those invocation owners release it.
        #expect(await sender.stop(deadline: .now) == false)
        await #expect(throws: V2ActorAuthenticationError.overloaded) {
            try await sender.acquireCallback(to: peers[8])
        }
        await sender.releaseCallback(to: peers[0])
        for peer in peers[1..<8] {
            await sender.releaseCallback(to: peer)
            await sender.releaseCallback(to: peer)
        }
        #expect(await sender.stop(deadline: .now + .seconds(1)))
        await #expect(throws: V2ActorAuthenticationError.overloaded) {
            try await sender.acquireCallback(to: peers[0])
        }
        try await system.shutdown()
    }

    @Test("signed room callbacks commit actual gateway authority over TCP and reject retired node identity", arguments: [false, true])
    func remoteRoomSubscriptionAuthority(binary: Bool) async throws {
        let callerPort = Int.random(in: 30_000...44_999), peerPort = Int.random(in: 45_000...60_000)
        let keys = try Keys()
        let callerSystem = try await makeSystem(name: "room-subscription-caller", port: callerPort, binary: binary)
        var peerSystem = try await makeSystem(name: "room-subscription-peer", port: peerPort)
        var callerHandle: V2RealtimeTransportHandle?
        var peerHandle: V2RealtimeTransportHandle?
        var failure: (any Error)?
        do {
            let caller = try buildRealtimeTransport(system: callerSystem,
                identity: .init(nodeID: "publisher", serviceID: "publisher", incarnationID: UUID()),
                address: "127.0.0.1", port: callerPort, signer: keys.publisher, trust: keys.trust,
                ingress: RejectingIngress(), serviceOwnerAccess: [keys.publisher.serviceID: ["rooms"]],
                limits: .init(callTimeout: .seconds(5)))
            callerHandle = caller
            let first = try makePeer(system: peerSystem, port: peerPort, keys: keys)
            peerHandle = first
            let room = RoomID(uuid: UUID()), user = UserID(uuid: UUID())
            let dataOwner = try V2RoomDataOwner(shardID: "rooms", epoch: 0)
            let ownerHost = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
            let activation = V2RoomActivationToken(roomID: room, owner: dataOwner,
                activationEpoch: try .init(1), host: ownerHost)
            let fence = V2RoomSubscriptionFence(activation: activation, subscriptionID: UUID(),
                generation: 1, baselineSequence: 0)
            let authority = V2GatewayRoomSubscriptionAuthority()
            let connection = UUID(), lifecycle = UUID()
            #expect(await authority.registerFixtureConnection(connection, userID: user, lifecycle: lifecycle))
            #expect(await authority.registerRoomInterest(connectionID: connection, lifecycle: lifecycle,
                roomID: room, scopeGeneration: 1))
            let offered = Mutex<[V2GatewayRoomSubscriptionAuthority.Permit]>([])
            let ingress = V2GatewayRoomSubscriptionIngress(authority: authority,
                offerEvent: { _, permits in offered.withLock { $0.append(contentsOf: permits) } }, offerHead: { _, _ in })
            try await first.configureRoomSubscription(ingress)
            let session = V2RoomDeliverySession(host: ownerHost, gateway: first.descriptor.identity, generation: 1)
            // The native Actor incarnation intentionally differs from the
            // transport MAC session's caller incarnation.
            #expect(try await caller.sendDeliverySession(.init(session: session, kind: .open, sequence: 1),
                sourceShardID: "rooms", to: first.descriptor) == .accepted)
            #expect(await ingress.install(fence: fence, sourceShardID: "rooms", serviceID: "publisher", session: session))
            let targetID = try V2ActorProtobuf.decode(IMActorSystem.ActorID.self, from: first.descriptor.endpointReference)
            let remote = try V2GatewayRealtimeEndpoint.resolve(id: targetID, using: callerSystem)
            #expect(__isRemoteActor(remote))
            #expect(targetID.node != callerSystem.node)
            callerSystem.connect(host: "127.0.0.1", port: peerPort)
            let member = V2RoomSubscriptionMember(userID: user, memberRevision: 1)
            let baseline = V2RoomSubscriptionDelivery(fence: fence, deliverySequence: 1, authorizationSequence: 1, payload: .baseline(members: [member]))
            #expect(try await caller.sendRoomSubscription(baseline, sourceShardID: "rooms", to: first.descriptor) == .appliedThrough(1))
            #expect(callerSystem.peerSnapshot.available[targetID.node] == true)
            #expect(targetID.node.endpoint.port == peerPort)
            let event = V2RealtimeRoomEvent(roomID: room, highWatermark: 1, sourceEventID: EventID(uuid: UUID()),
                roomSequence: 1, projectionKind: "message", payload: Data("remote".utf8), recipientUserIDs: [user])
            let delivery = V2RoomSubscriptionDelivery(fence: fence, deliverySequence: 2, authorizationSequence: 1, payload: .event(event, members: [member]))
            #expect(try await caller.sendRoomSubscription(delivery, sourceShardID: "rooms", to: first.descriptor) == .appliedThrough(2))
            #expect(offered.withLock { $0.count } == 1)
            // A second room installs a large grant over real signed remote calls.
            // No foreground room interest is registered for this room.
            let largeRoom = RoomID(uuid: UUID())
            let largeActivation = V2RoomActivationToken(roomID: largeRoom, owner: dataOwner,
                activationEpoch: try .init(1), host: ownerHost)
            let largeFence = V2RoomSubscriptionFence(activation: largeActivation, subscriptionID: UUID(),
                generation: 1, baselineSequence: 0)
            try #require(await ingress.install(fence: largeFence, sourceShardID: "rooms", serviceID: "publisher", session: session))
            let largeMembers = [member] + (1..<513).map { _ in V2RoomSubscriptionMember(userID: .init(uuid: UUID()), memberRevision: 1) }
            let firstPage = V2RoomSubscriptionDelivery(fence: largeFence, deliverySequence: 1, authorizationSequence: 1,
                payload: .baselinePage(index: 0, totalMembers: 513, members: Array(largeMembers.prefix(512))))
            #expect(try await caller.sendRoomSubscription(firstPage, sourceShardID: "rooms", to: first.descriptor) == .appliedThrough(1))
            await #expect(throws: V2RoomRecoveryReadError.topologyChanged) {
                try await authority.validateDeviceProgress(connectionID: connection, userID: user, reports: [(largeRoom, 0)])
            }
            let lastPage = V2RoomSubscriptionDelivery(fence: largeFence, deliverySequence: 2, authorizationSequence: 2,
                payload: .baselinePage(index: 1, totalMembers: 513, members: [largeMembers[512]]))
            #expect(try await caller.sendRoomSubscription(lastPage, sourceShardID: "rooms", to: first.descriptor) == .appliedThrough(2))
            #expect(try await authority.validateDeviceProgress(connectionID: connection, userID: user,
                reports: [(largeRoom, 0)]).count == 1)
            let permit = try #require(offered.withLock { $0.first })
            #expect(permit.connectionID == connection && permit.lifecycle == lifecycle)
            let initiallyAuthorized = await authority.enqueueFixtureIfCurrent(permit, enqueue: {})
            #expect(initiallyAuthorized)
            // New signed attempt after a lost ACK returns the actual checkpoint
            // without offering the body again.
            #expect(try await caller.sendRoomSubscription(delivery, sourceShardID: "rooms", to: first.descriptor) == .appliedThrough(2))
            #expect(offered.withLock { $0.count } == 1)
            await #expect(throws: V2ActorAuthenticationError.invalidRequest) {
                try await caller.sendRoomSubscription(delivery, sourceShardID: "other", to: first.descriptor)
            }
            let revoke = V2RoomSubscriptionDelivery(fence: fence, deliverySequence: 3, authorizationSequence: 2,
                payload: .revoke(userID: user, memberRevision: 2))
            #expect(try await caller.sendRoomSubscription(revoke, sourceShardID: "rooms", to: first.descriptor) == .appliedThrough(3))
            let authorizedAfterRevoke = await authority.enqueueFixtureIfCurrent(permit, enqueue: {})
            #expect(!authorizedAfterRevoke)

            // The native activation moves while the data owner remains epoch 0.
            // A fresh room activation starts its subscription generation at 1.
            let nextHost = V2ActorHostIdentity(hostID: ownerHost.hostID, incarnationID: UUID())
            let nextActivation = V2RoomActivationToken(roomID: room, owner: dataOwner,
                activationEpoch: try .init(2), host: nextHost)
            let nextFence = V2RoomSubscriptionFence(activation: nextActivation, subscriptionID: UUID(),
                generation: 1, baselineSequence: 1)
            let nextSession = V2RoomDeliverySession(host: nextHost, gateway: first.descriptor.identity, generation: 1)
            #expect(try await caller.sendDeliverySession(.init(session: nextSession, kind: .open, sequence: 1),
                sourceShardID: "rooms", to: first.descriptor) == .accepted)
            #expect(await ingress.install(fence: nextFence, sourceShardID: "rooms", serviceID: "publisher", session: nextSession))
            let nextBaseline = V2RoomSubscriptionDelivery(fence: nextFence, deliverySequence: 1, authorizationSequence: 1,
                payload: .baseline(members: [member]))
            #expect(try await caller.sendRoomSubscription(nextBaseline, sourceShardID: "rooms", to: first.descriptor) == .appliedThrough(1))
            let nextEvent = V2RealtimeRoomEvent(roomID: room, highWatermark: 2, sourceEventID: EventID(uuid: UUID()),
                roomSequence: 2, projectionKind: "message", payload: Data("new-activation".utf8), recipientUserIDs: [user])
            let nextDelivery = V2RoomSubscriptionDelivery(fence: nextFence, deliverySequence: 2, authorizationSequence: 1,
                payload: .event(nextEvent, members: [member]))
            #expect(try await caller.sendRoomSubscription(nextDelivery, sourceShardID: "rooms", to: first.descriptor) == .appliedThrough(2))
            #expect(offered.withLock { $0.count } == 2)
            #expect(try await caller.sendRoomSubscription(delivery, sourceShardID: "rooms", to: first.descriptor) == .stale)
            let conflictingActivation = V2RoomActivationToken(roomID: room, owner: dataOwner,
                activationEpoch: try .init(2), host: .init(hostID: nextHost.hostID, incarnationID: UUID()))
            let conflictingFence = V2RoomSubscriptionFence(activation: conflictingActivation, subscriptionID: UUID(),
                generation: 2, baselineSequence: 1)
            #expect(!(await ingress.installTestSession(fence: conflictingFence, sourceShardID: "rooms", serviceID: "publisher")))
            #expect(try await caller.sendRoomSubscription(.init(fence: conflictingFence, deliverySequence: 1, authorizationSequence: 1,
                payload: .baseline(members: [member])), sourceShardID: "rooms", to: first.descriptor) == .stale)
            #expect(offered.withLock { $0.count } == 2)

            let batchDeliveries = (3...4).map { sequence -> V2RoomSubscriptionDelivery in
                let value = UInt64(sequence)
                let event = V2RealtimeRoomEvent(roomID: room, highWatermark: value, sourceEventID: EventID(uuid: UUID()),
                    roomSequence: value, projectionKind: "message", payload: Data("batch-\(sequence)".utf8), recipientUserIDs: [user])
                return .init(fence: nextFence, deliverySequence: value, authorizationSequence: 1, payload: .event(event, members: [member]))
            }
            let batch = V2RoomSubscriptionDeliveryBatch(deliveries: batchDeliveries)
            let batchResult = try await caller.sendRoomSubscriptionBatch(batch, sourceShardID: "rooms", to: first.descriptor)
            #expect(batchResult.receipts == [.init(fence: nextFence, result: .appliedThrough(4))])
            #expect(offered.withLock { $0.count } == 4)
            // A lost batch ACK retries every exact control; the cumulative
            // receipt must not repeat either body publication.
            let retriedBatch = try await caller.sendRoomSubscriptionBatch(batch, sourceShardID: "rooms", to: first.descriptor)
            #expect(retriedBatch == batchResult)
            #expect(offered.withLock { $0.count } == 4)

            let oldDescriptor = first.descriptor
            #expect(await first.stop(deadline: .now + .seconds(2)))
            peerHandle = nil
            try await peerSystem.shutdown()
            peerSystem = try await makeSystem(name: "room-subscription-peer", port: peerPort)
            let replacement = try makePeer(system: peerSystem, port: peerPort, keys: keys)
            peerHandle = replacement
            let newID = try V2ActorProtobuf.decode(IMActorSystem.ActorID.self, from: replacement.descriptor.endpointReference)
            #expect(newID.node != targetID.node)
            #expect(replacement.descriptor.identity.incarnationID != oldDescriptor.identity.incarnationID)
            let replacementAuthority = V2GatewayRoomSubscriptionAuthority()
            let replacementIngress = V2GatewayRoomSubscriptionIngress(authority: replacementAuthority,
                offerEvent: { _, _ in }, offerHead: { _, _ in })
            #expect(await replacementIngress.installTestSession(fence: nextFence, sourceShardID: "rooms", serviceID: "publisher"))
            try await replacement.configureRoomSubscription(replacementIngress)
            // Resolution and handshake use the replacement's real node UID and
            // endpoint bytes; cached old-incarnation sessions cannot substitute.
            #expect(try await caller.sendRoomSubscription(nextBaseline, sourceShardID: "rooms", to: replacement.descriptor) == .appliedThrough(1))
            let retiredIdentity = V2GatewayRealtimeDescriptor(identity: oldDescriptor.identity,
                endpointReference: replacement.descriptor.endpointReference, address: "127.0.0.1", port: peerPort)
            await #expect(throws: V2ActorAuthenticationError.wrongRecipient) {
                try await caller.sendRoomSubscription(nextBaseline, sourceShardID: "rooms", to: retiredIdentity)
            }
            #expect(try await caller.sendRoomSubscription(nextBaseline, sourceShardID: "rooms", to: replacement.descriptor) == .appliedThrough(1))
        } catch { failure = error }
        if let peerHandle { #expect(await peerHandle.stop(deadline: .now + .seconds(2))) }
        if let callerHandle { #expect(await callerHandle.stop(deadline: .now + .seconds(2))) }
        try await peerSystem.shutdown()
        try await callerSystem.shutdown()
        if let failure { throw failure }
    }

    @Test("repeated rejected journal receipts leave room delivery authentication available")
    func rejectedJournalReceiptsDoNotExhaustRoomSessions() async throws {
        let callerPort = Int.random(in: 30_000...44_999), peerPort = Int.random(in: 45_000...60_000)
        let keys = try Keys()
        let callerSystem = try await makeSystem(name: "journal-receipt-owner", port: callerPort)
        let peerSystem = try await makeSystem(name: "journal-receipt-gateway", port: peerPort)
        let caller = try buildRealtimeTransport(system: callerSystem,
            identity: .init(nodeID: "publisher", serviceID: "publisher", incarnationID: UUID()),
            address: "127.0.0.1", port: callerPort, signer: keys.publisher, trust: keys.trust,
            ingress: RejectingIngress(), serviceOwnerAccess: [keys.publisher.serviceID: ["rooms"]], limits: .init())
        let peer = try makePeer(system: peerSystem, port: peerPort, keys: keys)
        let authority = V2GatewayRoomSubscriptionAuthority()
        let ingress = V2GatewayRoomSubscriptionIngress(authority: authority, offerEvent: { _, _ in }, offerHead: { _, _ in })
        let sessionHost = V2RoomDeliverySessionHost()
        var failure: (any Error)?
        do {
            try await peer.configureRoomSubscription(ingress)
            try await peer.configureJournalProjection(AheadJournalReceipt())
            await sessionHost.configure(send: { pulse, shard, target in
                try await caller.sendDeliverySession(pulse, sourceShardID: shard, to: target)
            }, hostReady: { true })
            let token = V2RoomActivationToken(roomID: .init(uuid: UUID()), owner: try .init(shardID: "rooms", epoch: 0),
                activationEpoch: try .init(1), host: .init(hostID: .init(uuid: UUID()), incarnationID: UUID()))
            let first = try await sessionHost.retain(activation: token, gateway: peer.descriptor)
            let source = V2RealtimeJournalSource(sourceID: "rooms", incarnationID: UUID(), partitionID: 0)
            let fence = V2RealtimeJournalProjectionFence(publisherIncarnationID: token.host.incarnationID,
                sourceLeaseEpoch: 1, sourceLeaseToken: UUID(), sourceLeaseExpiresAt: .distantFuture,
                routingPartitionEpoch: 1, routingLeaseToken: UUID(), sessionID: UUID(), interestGeneration: 1,
                gatewayIncarnationID: peer.descriptor.identity.incarnationID)
            let batch = V2RealtimeJournalProjectionBatch(source: source, fence: fence,
                payload: .changes(fromExclusive: 0, throughInclusive: 1, entries: []))
            for _ in 0..<8 {
                await #expect(throws: V2ActorAuthenticationError.wrongRecipient) {
                    try await caller.sendJournalProjection(batch, to: peer.descriptor)
                }
            }
            // An old implementation spends one of the Gateway's eight
            // authentication slots after each wrong journal checkpoint.
            await sessionHost.controlFailed(host: first.host, gateway: first.gateway)
            let replacement = try await sessionHost.retain(activation: token, gateway: peer.descriptor)
            #expect(replacement.generation > first.generation)
            #expect(authority.sessionGate(replacement, serviceID: "publisher")?.isReady() == true)
        } catch { failure = error }
        await sessionHost.close()
        #expect(await peer.stop(deadline: .now + .seconds(2)))
        #expect(await caller.stop(deadline: .now + .seconds(2)))
        await authority.shutdown()
        try await peerSystem.shutdown(); try await callerSystem.shutdown()
        if let failure { throw failure }
    }

    @Test("native peer loss retires idle authorization; recovery requires a successor and new baseline", arguments: [false, true])
    func nativePeerLifecycleRetiresIdleSession(unilateral: Bool) async throws {
        let callerPort = Int.random(in: 30_000...44_999), peerPort = Int.random(in: 45_000...60_000)
        let keys = try Keys(), user = UserID(uuid: UUID())
        let callerSystem = try await makeSystem(name: "session-owner", port: callerPort)
        let peerSystem = try await makeSystem(name: "session-gateway", port: peerPort)
        let caller = try buildRealtimeTransport(system: callerSystem,
            identity: .init(nodeID: "publisher", serviceID: "publisher", incarnationID: UUID()),
            address: "127.0.0.1", port: callerPort, signer: keys.publisher, trust: keys.trust,
            ingress: RejectingIngress(), serviceOwnerAccess: [keys.publisher.serviceID: ["rooms"]], limits: .init())
        let peer = try makePeer(system: peerSystem, port: peerPort, keys: keys)
        let authority = V2GatewayRoomSubscriptionAuthority()
        let ingress = V2GatewayRoomSubscriptionIngress(authority: authority, offerEvent: { _, _ in }, offerHead: { _, _ in })
        let sessions = V2RoomDeliverySessionHost()
        var failure: (any Error)?
        do {
            try await peer.configureRoomSubscription(ingress)
            await caller.configureRoomDeliveryPeerFailure { host, gateway in
                await sessions.peerUnavailable(host: host, gateway: gateway)
            }
            await sessions.configure(send: { pulse, shard, target in
                try await caller.sendDeliverySession(pulse, sourceShardID: shard, to: target)
            }, hostReady: { true })
            let token = V2RoomActivationToken(roomID: .init(uuid: UUID()), owner: try .init(shardID: "rooms", epoch: 0),
                activationEpoch: try .init(1), host: .init(hostID: .init(uuid: UUID()), incarnationID: UUID()))
            let old = try await sessions.retain(activation: token, gateway: peer.descriptor)
            let oldGate = try #require(authority.sessionGate(old, serviceID: "publisher"))
            let fence = V2RoomSubscriptionFence(activation: token, subscriptionID: UUID(), generation: 1, baselineSequence: 0)
            try #require(await ingress.install(fence: fence, sourceShardID: "rooms", serviceID: "publisher", session: old))
            let connection = UUID(), lifecycle = UUID()
            try #require(await authority.registerFixtureConnection(connection, userID: user, lifecycle: lifecycle))
            let member = V2RoomSubscriptionMember(userID: user, memberRevision: 0)
            #expect(try await caller.sendRoomSubscription(.init(fence: fence, deliverySequence: 1, authorizationSequence: 1,
                payload: .baseline(members: [member])), sourceShardID: "rooms", to: peer.descriptor) == .appliedThrough(1))
            let oldPermit = try #require(await authority.captureOnlinePermits(roomID: token.roomID).first)
            #expect(await authority.enqueueFixtureIfCurrent(oldPermit) {})

            // Drive the actual native event stream deterministically. This is
            // an unreachable notification, not a fabricated permission change.
            let sourceNode = callerSystem.node, gatewayNode = peerSystem.node
            peerSystem.peerChanged(sourceNode, available: false)
            if !unilateral {
                callerSystem.peerChanged(gatewayNode, available: false)
            }
            let limit = ContinuousClock.now + .seconds(3)
            while oldGate.isReady() {
                try #require(ContinuousClock.now < limit); try await Task.sleep(for: .milliseconds(1))
            }
            #expect(!(await authority.enqueueFixtureIfCurrent(oldPermit) {}))
            #expect(authority.applyDeliverySession(.init(session: old, kind: .open, sequence: 3), serviceID: "publisher") == .resetRequired)

            peerSystem.peerChanged(sourceNode, available: true)
            if !unilateral {
                callerSystem.peerChanged(gatewayNode, available: true)
            } else {
                #expect(try await sessions.retain(activation: token, gateway: peer.descriptor) == old)
            }
            var fresh: V2RoomDeliverySession?
            while fresh == nil {
                if let result = try? await sessions.retain(activation: token, gateway: peer.descriptor,
                    replacing: unilateral ? old : nil), result.generation > old.generation {
                    fresh = result
                }
                try #require(ContinuousClock.now < limit)
                if fresh == nil { try await Task.sleep(for: .milliseconds(5)) }
            }
            let successor = try #require(fresh)
            #expect(!oldGate.isReady())
            #expect(await authority.requiresBaseline(fence: fence))
            #expect(!(await ingress.install(fence: fence, sourceShardID: "rooms", serviceID: "publisher", session: successor)))
            let newFence = V2RoomSubscriptionFence(activation: token, subscriptionID: UUID(), generation: 2, baselineSequence: 0)
            try #require(await ingress.install(fence: newFence, sourceShardID: "rooms", serviceID: "publisher",
                session: successor, afterAuthoritativeReset: true))
            #expect(try await caller.sendRoomSubscription(.init(fence: newFence, deliverySequence: 1, authorizationSequence: 1,
                payload: .baseline(members: [member])), sourceShardID: "rooms", to: peer.descriptor) == .appliedThrough(1))
            let freshGate = try #require(authority.sessionGate(successor, serviceID: "publisher"))
            // Exercise real cluster downing as well as reachability updates.
            peerSystem.retire(node: sourceNode)
            while freshGate.isReady() {
                try #require(ContinuousClock.now < limit); try await Task.sleep(for: .milliseconds(1))
            }
            #expect(!(await authority.enqueueFixtureIfCurrent(oldPermit) {}))
        } catch { failure = error }
        await sessions.close()
        #expect(await peer.stop(deadline: .now + .seconds(2)))
        #expect(await caller.stop(deadline: .now + .seconds(2)))
        await authority.shutdown()
        try await peerSystem.shutdown(); try await callerSystem.shutdown()
        if let failure { throw failure }
    }

    @Test("retired history resets a real Owner and installs its baseline over signed TCP")
    func retiredHistoryRealOwnerReset() async throws {
        let callerPort = Int.random(in: 30_000...44_999), peerPort = Int.random(in: 45_000...60_000)
        let keys = try Keys(), user = UserID(uuid: UUID())
        let callerSystem = try await makeSystem(name: "retired-owner", port: callerPort)
        let peerSystem = try await makeSystem(name: "retired-gateway", port: peerPort)
        let caller = try buildRealtimeTransport(system: callerSystem,
            identity: .init(nodeID: "publisher", serviceID: "publisher", incarnationID: UUID()),
            address: "127.0.0.1", port: callerPort, signer: keys.publisher, trust: keys.trust,
            ingress: RejectingIngress(), serviceOwnerAccess: [keys.publisher.serviceID: ["rooms"]],
            limits: .init(callTimeout: .seconds(5)))
        let peer = try makePeer(system: peerSystem, port: peerPort, keys: keys)
        let authority = V2GatewayRoomSubscriptionAuthority(maximumRooms: 1, maximumRetiredRooms: 1)
        let ingress = V2GatewayRoomSubscriptionIngress(authority: authority, maximumRooms: 1,
            offerEvent: { _, _ in }, offerHead: { _, _ in })
        let signals = AsyncStream<(RoomID, V2GatewayRealtimeIdentity)>.makeStream()
        let pump = V2RoomSubscriptionDeliveryPump(maximumEntries: 3, maximumCalls: 1,
            send: { delivery, shard, target in
                try await caller.sendRoomSubscription(delivery, sourceShardID: shard, to: target)
            })
        let forwarding = Task {
            for await (room, gateway) in signals.stream { await pump.signal(.init(roomID: room, gateway: gateway)) }
        }
        var owners: [RoomID: V2RoomSubscriptionOwner] = [:]
        var coordinator: V2GatewayRoomSubscriptionCoordinator?
        var failure: (any Error)?
        do {
            try await peer.configureRoomSubscription(ingress)
            let endpointID = try V2ActorProtobuf.decode(IMActorSystem.ActorID.self, from: peer.descriptor.endpointReference)
            let remote = try V2GatewayRealtimeEndpoint.resolve(id: endpointID, using: callerSystem)
            #expect(__isRemoteActor(remote))
            #expect(endpointID.node != callerSystem.node)
            callerSystem.connect(host: "127.0.0.1", port: peerPort)
            #expect(await authority.registerFixtureConnection(UUID(), userID: user, lifecycle: UUID()))
            let owner = try V2RoomDataOwner(shardID: "rooms", epoch: 0)
            let rooms = (0..<3).map { _ in RoomID(uuid: UUID()) }
            let publisherHost = V2ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
            let tokens = try Dictionary(uniqueKeysWithValues: rooms.map { room in
                (room, V2RoomActivationToken(roomID: room, owner: owner, activationEpoch: try .init(1),
                    host: publisherHost))
            })
            for room in rooms {
                owners[room] = try await V2RoomSubscriptionOwner.restore(
                    source: EmptySubscriptionSource(room: room, owner: owner), roomID: room,
                    owner: owner, activation: tokens[room]!, deadline: .now + .seconds(10), trackedUserIDs: [],
                    notifyChanged: { signals.continuation.yield((room, $0)) })
            }
            let services = owners, resets = Mutex(0), ordinary = Mutex<[RoomID: V2RoomSubscriptionFence]>([:])
            let ports = V2GatewayRoomSubscriptionPorts(gateway: peer.descriptor,
                publisher: { .init(host: publisherHost, authenticatedServiceID: "publisher") },
                subscribe: { command, deadline in
                    let token = tokens[command.roomID]!
                    let grant = try await services[command.roomID]!.subscribe(gateway: peer.descriptor.identity,
                        userID: user, token: token, deadline: deadline)
                    ordinary.withLock { $0[command.roomID] = grant.fence }
                    return .granted(.init(fence: grant.fence, memberRevision: grant.memberRevision,
                        userBaselineSequence: grant.baselineSequence, deliverySession: testNetworkDeliverySession(fence: grant.fence, gateway: peer.descriptor.identity, authority: authority)))
                }, reset: { command, deadline in
                    let token = tokens[command.roomID]!
                    resets.withLock { $0 += 1 }
                    let grant = try await services[command.roomID]!.resetGrant(gateway: peer.descriptor.identity,
                        userID: user, expectedFence: command.expectedFence, token: token, deadline: deadline)
                    return .granted(.init(fence: grant.fence, memberRevision: grant.memberRevision,
                        userBaselineSequence: grant.baselineSequence, deliverySession: testNetworkDeliverySession(fence: grant.fence, gateway: peer.descriptor.identity, authority: authority)))
                },  activate: { command, deadline in
                    let token = tokens[command.roomID]!
                    let activated = try await services[command.roomID]!.activate(to: pump,
                        descriptor: peer.descriptor, userID: user, fence: command.fence, token: token, deadline: deadline)
                    return activated ? .activated : .failure(.stale)
                }, unsubscribe: { command, deadline in
                    let token = tokens[command.roomID]!
                    try await services[command.roomID]!.unsubscribe(gateway: peer.descriptor.identity,
                        userID: user, memberRevision: command.memberRevision, expectedFence: command.expectedFence, token: token, deadline: deadline)
                    return .unsubscribed
                })
            coordinator = try V2GatewayRoomSubscriptionCoordinator(ports: ports, ingress: ingress, maximumRelations: 1)
            await pump.start()
            for (index, room) in rooms.enumerated() {
                let reference = UUID()
                let grant = try await coordinator!.acquire(roomID: room, userID: user, reference: reference)
                let end = ContinuousClock.now + .seconds(5)
                while await authority.captureOnlinePermits(roomID: room).isEmpty && ContinuousClock.now < end {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(await authority.captureOnlinePermits(roomID: room).count == 1)
                if index == 0 {
                    #expect(callerSystem.peerSnapshot.available[endpointID.node] == true)
                    #expect(endpointID.node.endpoint.port == peerPort)
                }
                if index == 2 {
                    #expect(resets.withLock { $0 } == 1)
                    let old = try #require(ordinary.withLock { $0[room] })
                    #expect(grant.fence.generation > old.generation)
                    #expect(try await caller.sendRoomSubscription(.init(fence: old, deliverySequence: 1,
                        authorizationSequence: 1, payload: .baseline(members: [.init(userID: user, memberRevision: 0)])),
                        sourceShardID: "rooms", to: peer.descriptor) == .stale)
                }
                await coordinator!.release(reference: reference)
            }
        } catch { failure = error }
        await coordinator?.shutdown()
        for service in owners.values { try? await service.close() }
        signals.continuation.finish(); await forwarding.value
        await pump.close()
        #expect(await peer.stop(deadline: .now + .seconds(2)))
        #expect(await caller.stop(deadline: .now + .seconds(2)))
        try await peerSystem.shutdown(); try await callerSystem.shutdown()
        if let failure { throw failure }
    }

    private func makeSystem(name: String, port: Int, binary: Bool = false) async throws -> IMActorSystem {
        var settings = IMActorSystemSettings(name: name, host: "127.0.0.1", port: port)
        settings.threadPoolSize = 1;

        settings.errorTypes = [V2ActorAuthenticationError.self]

        return try await V2ActorRPCManifest.makeSystem(name, settings: settings)
    }
    private func makePeer(system: IMActorSystem, port: Int, keys: Keys) throws -> V2RealtimeTransportHandle {
        try buildRealtimeTransport(system: system,
            identity: .init(nodeID: "gateway", serviceID: "gateway", incarnationID: UUID()),
            address: "127.0.0.1", port: port, signer: keys.gateway, trust: keys.trust,
            ingress: RejectingIngress(), serviceOwnerAccess: [keys.publisher.serviceID: ["rooms"]],
            limits: .init(callTimeout: .seconds(5)))
    }
    private struct Keys {
        let publisher: V2ActorSigningIdentity
        let gateway: V2ActorSigningIdentity
        let trust: V2ActorTrustStore
        init() throws {
            let p = Curve25519.Signing.PrivateKey(), g = Curve25519.Signing.PrivateKey()
            publisher = try .init(serviceID: .init("publisher"), privateKey: p.rawRepresentation)
            gateway = try .init(serviceID: .init("gateway"), privateKey: g.rawRepresentation)
            trust = try .init(services: [
                .init(serviceID: publisher.serviceID, publicKey: p.publicKey.rawRepresentation,
                      permissions: [.realtimePublish, .realtimeReceive]),
                .init(serviceID: gateway.serviceID, publicKey: g.publicKey.rawRepresentation, permissions: [.realtimeReceive])
            ])
        }
    }
    private struct AheadJournalReceipt: V2RealtimeJournalProjectionHandler {
        func applyJournalProjection(_ batch: V2RealtimeJournalProjectionBatch,
                                    authenticatedServiceID: String) -> V2RealtimeJournalProjectionResult {
            guard case .changes(_, let through, _) = batch.payload else { return .stale }
            return .applied(.init(batchID: batch.batchID, source: batch.source, fence: batch.fence,
                appliedThrough: through + 1, snapshotInstalled: false))
        }
    }
    private struct RejectingIngress: V2RealtimeIngress {
        func offer(_ batch: V2RealtimeBatch) -> V2RealtimeAcceptance { .stale }
    }
}

private struct EmptySubscriptionSource: V2RoomSubscriptionSource {
    let room: RoomID
    let owner: V2RoomDataOwner
    func snapshot(roomID: RoomID, owner: V2RoomDataOwner, trackedUserIDs: Set<UserID>) async throws -> V2RoomSubscriptionSourceSnapshot {
        .init(roomID: room, owner: self.owner, highWatermark: 0, membershipRevision: 0,
            roomControlVersion: 0,
            members: trackedUserIDs.map { .init(userID: $0, memberRevision: 0, authorized: true) })
    }
    func read(roomID: RoomID, owner: V2RoomDataOwner, afterRoomSequence: UInt64,
        trackedUserIDs: Set<UserID>, limit: Int) async throws -> V2RoomSubscriptionSourcePage {
        .init(roomID: room, owner: self.owner, afterRoomSequence: afterRoomSequence, highWatermark: 0, records: [])
    }
}
