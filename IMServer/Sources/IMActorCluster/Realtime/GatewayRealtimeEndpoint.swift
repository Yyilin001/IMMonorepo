import Crypto
import Synchronization
import Distributed
import IMActorSystem
import Foundation
import IMActorContracts

/// Complete bounded snapshots preserve reachability changes when a consumer lags.
struct RealtimePeerLifecycleChange: Sendable {
    let available: [IMNode: Bool]
    let invalidated: Set<IMNode>
    var invalidatesOpening: Bool { !invalidated.isEmpty }
    init(event: IMPeerSnapshot, previous: IMPeerSnapshot?) {
        available = event.available
        var changed = Set(event.lossRevisions.compactMap { node, revision in
            previous?.lossRevisions[node] != revision ? node : nil
        })
        if let previous { changed.formUnion(previous.available.keys.filter { event.available[$0] == nil }) }
        invalidated = changed
    }
}

struct RealtimeHello: Codable, Sendable {
    let serviceID: ActorServiceID
    let version: Int
    let callerIncarnation: UUID
    let recipient: GatewayRealtimeIdentity
    let handshakeID: UUID
    let endpointDigest: Data
    var agreementKey: Data? = nil
}
struct RealtimeGrant: Codable, Sendable {
    let hello: RealtimeHello
    let sessionID: UUID
    let remainingMilliseconds: Int64
    var agreementKey: Data? = nil
}
struct RealtimeCall: Codable, Sendable {
    let serviceID: ActorServiceID
    let version: Int
    let callerIncarnation: UUID
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let batch: RealtimeBatch
}
struct RealtimeReply: Codable, Sendable {
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let acceptance: RealtimeAcceptance
}

struct JournalProjectionCall: Codable, Sendable {
    let serviceID: ActorServiceID
    let version: Int
    let callerIncarnation: UUID
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let batch: RealtimeJournalProjectionBatch
}
struct JournalProjectionReply: Codable, Sendable {
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let result: RealtimeJournalProjectionResult
}

struct RoomSubscriptionCall: Codable, Sendable {
    let serviceID: ActorServiceID
    let version: Int
    let callerIncarnation: UUID
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let sourceShardID: String
    let delivery: RoomSubscriptionDelivery
}
struct RoomSubscriptionReply: Codable, Sendable {
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let result: RoomSubscriptionDeliveryResult
}

struct RoomSubscriptionBatchCall: Codable, Sendable {
    let serviceID: ActorServiceID
    let version: Int
    let callerIncarnation: UUID
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let sourceShardID: String
    let batch: RoomSubscriptionDeliveryBatch

}
struct RoomSubscriptionBatchReply: Codable, Sendable {
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let results: [RoomSubscriptionDeliveryResult]

    func result(for validated: ValidatedRoomSubscriptionBatch) throws -> RoomSubscriptionBatchResult {
        guard results.count == validated.rooms.count else { throw ActorAuthenticationError.wrongRecipient }
        return try .init(receipts: zip(validated.rooms, results).map { room, result in
            if case .appliedThrough(let sequence) = result, sequence != room.lastSequence {
                throw ActorAuthenticationError.wrongRecipient
            }
            return .init(fence: room.fence, result: result)
        })
    }
}

struct RoomDeliverySessionCall: Codable, Equatable, Sendable {
    let serviceID: ActorServiceID
    let version: Int
    let callerIncarnation: UUID
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let sourceNode: IMNode
    let sourceShardID: String
    let pulse: RoomDeliverySessionPulse
}
struct RoomDeliverySessionReply: Codable, Equatable, Sendable {
    let recipient: GatewayRealtimeIdentity
    let sessionID: UUID
    let sequence: UInt64
    let attemptID: UUID
    let result: RoomDeliverySessionResult
}

public distributed actor GatewayRealtimeEndpoint {
    public typealias ActorSystem = IMActorSystem
    private let service: GatewayRealtimeInbound
    init(actorSystem: IMActorSystem, service: GatewayRealtimeInbound) {
        self.actorSystem = actorSystem; self.service = service
    }
    public distributed func openSession(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await service.openSession(packet)
    }
    public distributed func deliverySession(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await service.deliverySession(packet)
    }
    public distributed func projectJournal(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await service.projectJournal(packet)
    }
    public distributed func deliverRoomSubscriptionBatch(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await service.deliverRoomSubscriptionBatch(packet)
    }
    public distributed func deliverRoomSubscription(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await service.deliverRoomSubscription(packet)
    }
    public distributed func exchange(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        try await service.exchange(packet)
    }
}

/// No SQL, client authorization, or socket waits occur on admission.
actor GatewayRealtimeInbound {
    let identity: GatewayRealtimeIdentity
    let signer: ActorSigningIdentity
    let trust: ActorTrustStore
    let ingress: any RealtimeIngress
    let limits: RealtimeTransportLimits
    let serviceOwnerAccess: [ActorServiceID: Set<String>]
    private nonisolated let endpointDigest = Mutex<Data?>(nil)
    private var sessions: [UUID: Session] = [:]
    private var accepting = true
    private var roomSubscriptionHandler: (any RoomSubscriptionHandler)?
    private var projectionHandler: (any RealtimeJournalProjectionHandler)?
    private var clusterSystem: IMActorSystem?
    private var lifecycleWorker: Task<Void, Never>?
    private var peerAvailability: [IMNode: Bool] = [:]
    package private(set) var deliveryPeerJoinRequestCount: UInt64 = 0
    private var deliveryPeerJoinRetryAt: [IMNode: ContinuousClock.Instant] = [:]
    private var lifecycleRevision: UInt64 = 0
    private struct DeliveryPeer {
        let session: RoomDeliverySession
        let serviceID: String
        let node: IMNode
    }
    private var deliveryPeers: [ActorHostIdentity: DeliveryPeer] = [:]
    // Actor-confined reference state avoids copying the replay window on every RPC.
    private final class Session {
        let service: ActorServiceID
        let incarnation: UUID
        let handshake: UUID
        let helloDigest: Data
        let expires: ContinuousClock.Instant
        let mac: ActorSessionMAC?
        let agreementKey: Data?
        var highest: UInt64 = 0
        var slots: [(sequence: UInt64, attemptID: UUID)?] = Array(repeating: nil, count: 1_024)
        var attempts: [UUID: UInt64] = [:]

        init(service: ActorServiceID, incarnation: UUID, handshake: UUID, helloDigest: Data, mac: ActorSessionMAC?, agreementKey: Data?, expires: ContinuousClock.Instant) {
            self.service = service; self.incarnation = incarnation; self.handshake = handshake; self.helloDigest = helloDigest; self.mac = mac; self.agreementKey = agreementKey; self.expires = expires
        }
        func accept(sequence: UInt64, attemptID: UUID) throws {
            let window = UInt64(slots.count)
            let lower = highest >= window ? highest - window + 1 : 1
            guard sequence > 0, sequence >= lower else { throw ActorAuthenticationError.replay }
            if let old = attempts[attemptID], old >= lower { throw ActorAuthenticationError.replay }
            let index = Int(sequence % window)
            guard slots[index]?.sequence != sequence else { throw ActorAuthenticationError.replay }
            if let old = slots[index], attempts[old.attemptID] == old.sequence { attempts.removeValue(forKey: old.attemptID) }
            highest = max(highest, sequence)
            slots[index] = (sequence, attemptID)
            attempts[attemptID] = sequence
        }
    }
    init(identity: GatewayRealtimeIdentity, signer: ActorSigningIdentity, trust: ActorTrustStore,
         ingress: any RealtimeIngress, serviceOwnerAccess: [ActorServiceID: Set<String>],
         limits: RealtimeTransportLimits) {
        self.identity = identity; self.signer = signer; self.trust = trust; self.ingress = ingress
        self.serviceOwnerAccess = serviceOwnerAccess; self.limits = limits
    }
    nonisolated func bindEndpointReference(_ bytes: Data) {
        endpointDigest.withLock { digest in
            precondition(digest == nil)
            digest = Data(SHA256.hash(data: bytes))
        }
    }
    func startDeliveryLifecycle(system: IMActorSystem, sender: RealtimeClusterSender) {
        guard lifecycleWorker == nil, accepting else { return }
        clusterSystem = system
        lifecycleWorker = Task { [weak self] in
            var previous: IMPeerSnapshot?
            for await event in system.peerEvents {
                guard !Task.isCancelled, let self else { return }
                let change = RealtimePeerLifecycleChange(event: event, previous: previous)
                previous = event
                await self.clusterChanged(change)
                await sender.clusterChanged(change)
            }
        }
    }
    func clusterChanged(_ change: RealtimePeerLifecycleChange) async {
        peerAvailability = change.available
        for node in change.available.keys { deliveryPeerJoinRetryAt.removeValue(forKey: node) }
        if change.invalidatesOpening { lifecycleRevision &+= 1 }
        let localUnavailable = clusterSystem.map { change.available[$0.node] == false || change.invalidated.contains($0.node) } ?? false
        let failed = deliveryPeers.values.filter { localUnavailable || change.available[$0.node] == false || change.invalidated.contains($0.node) }
        for peer in failed {
            deliveryPeers.removeValue(forKey: peer.session.host)
            _ = await roomSubscriptionHandler?.applyDeliverySession(.init(session: peer.session, kind: .retire, sequence: 2),
                authenticatedServiceID: peer.serviceID)
        }
    }
    func stop() async {
        accepting = false; lifecycleWorker?.cancel()
        for peer in deliveryPeers.values {
            _ = await roomSubscriptionHandler?.applyDeliverySession(.init(session: peer.session, kind: .retire, sequence: 2),
                authenticatedServiceID: peer.serviceID)
        }
        deliveryPeers.removeAll(); sessions.removeAll(); deliveryPeerJoinRetryAt.removeAll()
        await lifecycleWorker?.value; lifecycleWorker = nil
    }
    func openSession(_ packet: ActorSignedPacket) throws -> ActorSignedPacket {
        guard accepting else { throw ActorAuthenticationError.overloaded }
        let (hello, peer) = try trust.verify(packet, as: RealtimeHello.self, maximumBytes: 16_384)
        guard hello.serviceID == peer.serviceID else { throw ActorAuthenticationError.forbidden }
        guard hello.version == 1, hello.recipient == identity,
              endpointDigest.withLock({ $0 == hello.endpointDigest }) else { throw ActorAuthenticationError.wrongRecipient }
        guard peer.permissions.contains(.realtimePublish), !trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).isEmpty else {
            throw ActorAuthenticationError.forbidden
        }
        let now = ContinuousClock.now
        sessions = sessions.filter { $0.value.expires > now }
        let transcript = try ActorProtobuf.encode(hello)
        let helloDigest = Data(SHA256.hash(data: transcript))
        let id: UUID
        if let existing = sessions.first(where: { $0.value.service == peer.serviceID && $0.value.incarnation == hello.callerIncarnation && $0.value.handshake == hello.handshakeID }) {
            guard existing.value.helloDigest == helloDigest else { throw ActorAuthenticationError.invalidRequest }
            id = existing.key
        } else {
            guard sessions.count < 256, sessions.values.filter({ $0.service == peer.serviceID }).count < 8 else { throw ActorAuthenticationError.overloaded }
            id = UUID()
            let agreement = hello.agreementKey.map { _ in Curve25519.KeyAgreement.PrivateKey() }
            let mac = try agreement.map { try ActorSessionMAC(privateKey: $0, peerKey: hello.agreementKey!,
                transcript: transcript, sessionID: id, client: peer.serviceID, server: signer.serviceID) }
            sessions[id] = Session(service: peer.serviceID, incarnation: hello.callerIncarnation, handshake: hello.handshakeID, helloDigest: helloDigest, mac: mac, agreementKey: agreement?.publicKey.rawRepresentation, expires: now + .seconds(300))
        }
        let duration = now.duration(to: sessions[id]!.expires).components
        let remaining = duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000
        return try signer.sign(RealtimeGrant(hello: hello, sessionID: id, remainingMilliseconds: remaining, agreementKey: sessions[id]!.agreementKey), maximumBytes: 16_384)
    }
    private func verifySessionPacket<Body: Decodable & ActorSessionBoundCall & ActorMACBody>(_ packet: ActorSignedPacket,
        as type: Body.Type) throws -> (Body, ActorTrustedService) {
        if packet.signature.count == 32 {
            let id = try ActorSessionMAC.packetSessionID(packet)
            guard let session = sessions[id], session.expires > .now, let mac = session.mac else {
                throw ActorAuthenticationError.sessionExpired
            }
            let body = try mac.open(packet, as: type, reply: false, maximumBytes: limits.maximumPacketBytes)
            guard body.sessionID == id else { throw ActorAuthenticationError.wrongRecipient }
            return (body, try trust.configuredService(packet.signerID))
        }
        let (body, peer) = try trust.verify(packet, as: type, maximumBytes: limits.maximumPacketBytes)
        guard sessions[body.sessionID]?.mac == nil else { throw ActorAuthenticationError.invalidSignature }
        return (body, peer)
    }
    private func sessionReply<Body: Encodable & ActorMACBody>(_ body: Body, session: Session, maximumBytes: Int) throws -> ActorSignedPacket {
        if let mac = session.mac { return try mac.seal(body, reply: true, maximumBytes: maximumBytes) }
        return try signer.sign(body, maximumBytes: maximumBytes)
    }
    func configureJournalProjection(_ handler: any RealtimeJournalProjectionHandler) throws {
        guard accepting, projectionHandler == nil else { throw ActorAuthenticationError.invalidConfiguration }
        projectionHandler = handler
    }
    func configureRoomSubscription(_ handler: any RoomSubscriptionHandler) throws {
        guard accepting, roomSubscriptionHandler == nil else { throw ActorAuthenticationError.invalidConfiguration }
        roomSubscriptionHandler = handler
    }
    func deliverRoomSubscriptionBatch(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard accepting else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: RoomSubscriptionBatchCall.self)
        guard call.serviceID == peer.serviceID, peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).contains(call.sourceShardID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        guard call.version == 1, call.recipient == identity else { throw ActorAuthenticationError.wrongRecipient }
        guard let session = sessions[call.sessionID], session.expires > .now,
              session.service == peer.serviceID, session.incarnation == call.callerIncarnation else {
            throw ActorAuthenticationError.sessionExpired
        }
        let validated = try validateRoomSubscriptionBatch(call.batch, sourceShardID: call.sourceShardID, limits: limits)
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        let result = try await applyRoomSubscriptionBatch(validated, serviceID: peer.serviceID, sourceShardID: call.sourceShardID)
        return try sessionReply(RoomSubscriptionBatchReply(recipient: identity, sessionID: call.sessionID,
            sequence: call.sequence, attemptID: call.attemptID, results: try validated.orderedResults(result)), session: session, maximumBytes: limits.maximumPacketBytes)
    }
    // Only the native composition's exact local descriptor can reach this
    // typed boundary. Network callers still use authenticated session packets.
    func deliverLocalRoomSubscriptionBatch(_ validated: ValidatedRoomSubscriptionBatch,
                                           serviceID: ActorServiceID, sourceShardID: String) async throws -> RoomSubscriptionBatchResult {
        try Task.checkCancellation()
        guard accepting else { throw ActorAuthenticationError.overloaded }
        let peer = try trust.configuredService(serviceID)
        guard peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: serviceID, configured: serviceOwnerAccess[serviceID]).contains(sourceShardID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        return try await applyRoomSubscriptionBatch(validated, serviceID: serviceID, sourceShardID: sourceShardID)
    }
    private func applyRoomSubscriptionBatch(_ validated: ValidatedRoomSubscriptionBatch,
                                            serviceID: ActorServiceID, sourceShardID: String) async throws -> RoomSubscriptionBatchResult {
        let result = await roomSubscriptionHandler?.applyRoomSubscriptionBatch(validated,
            authenticatedServiceID: serviceID.rawValue, sourceShardID: sourceShardID)
            ?? RoomSubscriptionBatchResult(receipts: validated.rooms.map(\.fence).map { .init(fence: $0, result: .stale) })
        try validateRoomSubscriptionBatchReceipt(result, validated: validated)
        return result
    }
    func deliverySession(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard accepting else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: RoomDeliverySessionCall.self)
        guard call.serviceID == peer.serviceID, peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).contains(call.sourceShardID) == true,
              call.pulse.session.gateway == identity else { throw ActorAuthenticationError.forbidden }
        guard call.version == 1, call.recipient == identity else { throw ActorAuthenticationError.wrongRecipient }
        guard let session = sessions[call.sessionID], session.expires > .now,
              session.service == peer.serviceID, session.incarnation == call.callerIncarnation else {
            throw ActorAuthenticationError.sessionExpired
        }
        try call.pulse.session.validate()
        guard call.pulse.sequence > 0 else { throw ActorAuthenticationError.invalidConfiguration }
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        guard let system = clusterSystem, let handler = roomSubscriptionHandler else {
            throw ActorAuthenticationError.invalidConfiguration
        }
        let revision = lifecycleRevision
        if call.pulse.kind == .open {
            if let old = deliveryPeers[call.pulse.session.host],
               old.node != call.sourceNode { throw ActorAuthenticationError.wrongRecipient }
            guard deliveryPeers[call.pulse.session.host] != nil || deliveryPeers.count < 128 else {
                throw ActorAuthenticationError.overloaded
            }
            // Native events establish exact-incarnation liveness. An unknown
            // peer must not occupy the entire remote-call budget waiting for
            // gossip; reject this open without installing any authorization.
            guard peerAvailability[call.sourceNode] == true,
                  peerAvailability[system.node] != false else {
                if peerAvailability[call.sourceNode] == nil,
                   peerAvailability[system.node] != false {
                    requestDeliveryPeerJoin(call.sourceNode, system: system)
                }
                return try deliverySessionReply(.resetRequired, call: call, session: session)
            }
            deliveryPeerJoinRetryAt.removeValue(forKey: call.sourceNode)
        }
        var result = await handler.applyDeliverySession(call.pulse, authenticatedServiceID: peer.serviceID.rawValue)
        if call.pulse.kind == .open, revision != lifecycleRevision || !accepting {
            _ = await handler.applyDeliverySession(.init(session: call.pulse.session, kind: .retire, sequence: 2),
                authenticatedServiceID: peer.serviceID.rawValue)
            result = .resetRequired
        }
        if call.pulse.kind == .open, result == .accepted {
            deliveryPeers[call.pulse.session.host] = .init(session: call.pulse.session,
                serviceID: peer.serviceID.rawValue, node: call.sourceNode)
        }
        if call.pulse.kind == .retire, deliveryPeers[call.pulse.session.host]?.session == call.pulse.session {
            deliveryPeers.removeValue(forKey: call.pulse.session.host)
        }
        return try deliverySessionReply(result, call: call, session: session)
    }

    private func deliverySessionReply(_ result: RoomDeliverySessionResult, call: RoomDeliverySessionCall,
                                      session: Session) throws -> ActorSignedPacket {
        try sessionReply(RoomDeliverySessionReply(recipient: identity, sessionID: call.sessionID,
            sequence: call.sequence, attemptID: call.attemptID, result: result), session: session, maximumBytes: 16_384)
    }

    private func requestDeliveryPeerJoin(_ node: IMNode, system: IMActorSystem) {
        let now = ContinuousClock.now
        if let retryAt = deliveryPeerJoinRetryAt[node], retryAt > now { return }
        // Bounded establishment state, not a growing per-room or per-request
        // table. Expired attempts are reclaimed lazily on the cold path.
        if deliveryPeerJoinRetryAt.count >= 128 {
            deliveryPeerJoinRetryAt = deliveryPeerJoinRetryAt.filter { $0.value > now }
        }
        guard deliveryPeerJoinRetryAt[node] != nil || deliveryPeerJoinRetryAt.count < 128 else { return }
        deliveryPeerJoinRetryAt[node] = now + .seconds(1)
        deliveryPeerJoinRequestCount &+= 1
        system.connect(host: node.endpoint.host, port: node.endpoint.port)
    }
    func deliverRoomSubscription(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard accepting else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: RoomSubscriptionCall.self)
        guard call.serviceID == peer.serviceID, peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).contains(call.sourceShardID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        guard call.version == 1, call.recipient == identity else { throw ActorAuthenticationError.wrongRecipient }
        guard let session = sessions[call.sessionID], session.expires > .now,
              session.service == peer.serviceID, session.incarnation == call.callerIncarnation else {
            throw ActorAuthenticationError.sessionExpired
        }
        try validateRoomSubscriptionDelivery(call.delivery, sourceShardID: call.sourceShardID, limits: limits)
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        // Session authentication grants a transport call only. Exact room fence,
        // member authority and trusted lease deadlines belong to this handler.
        let result = await roomSubscriptionHandler?.applyRoomSubscription(call.delivery,
            authenticatedServiceID: peer.serviceID.rawValue, sourceShardID: call.sourceShardID) ?? .stale
        try validateRoomSubscriptionReceipt(result, delivery: call.delivery)
        return try sessionReply(RoomSubscriptionReply(recipient: identity, sessionID: call.sessionID,
            sequence: call.sequence, attemptID: call.attemptID, result: result), session: session, maximumBytes: 16_384)
    }
    func projectJournal(_ packet: ActorSignedPacket) throws -> ActorSignedPacket {
        guard accepting else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: JournalProjectionCall.self)
        guard call.serviceID == peer.serviceID, peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).contains(call.batch.source.sourceID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        guard call.version == 1, call.recipient == identity,
              call.batch.fence.gatewayIncarnationID == identity.incarnationID else { throw ActorAuthenticationError.wrongRecipient }
        guard let session = sessions[call.sessionID], session.expires > .now,
              session.service == peer.serviceID, session.incarnation == call.callerIncarnation else {
            throw ActorAuthenticationError.sessionExpired
        }
        try validateJournalProjectionBatch(call.batch, limits: limits)
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        // The trusted handler owns exact-token/cold-cut authorization and commits
        // synchronously. No publisher grant or queue acceptance creates authority.
        let result = projectionHandler?.applyJournalProjection(call.batch, authenticatedServiceID: peer.serviceID.rawValue) ?? .stale
        return try sessionReply(JournalProjectionReply(recipient: identity, sessionID: call.sessionID,
            sequence: call.sequence, attemptID: call.attemptID, result: result), session: session, maximumBytes: 16_384)
    }
    func exchange(_ packet: ActorSignedPacket) throws -> ActorSignedPacket {
        guard accepting else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: RealtimeCall.self)
        guard call.serviceID == peer.serviceID else { throw ActorAuthenticationError.forbidden }
        guard call.version == 1, call.recipient == identity, call.batch.recipient == identity else { throw ActorAuthenticationError.wrongRecipient }
        let owners = trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID])
        guard peer.permissions.contains(.realtimePublish), !owners.isEmpty,
              call.batch.deliveries.allSatisfy({ owners.contains($0.topic.owner.shardID) }) else { throw ActorAuthenticationError.forbidden }
        guard let session = sessions[call.sessionID], session.expires > .now,
              session.service == peer.serviceID, session.incarnation == call.callerIncarnation else { throw ActorAuthenticationError.sessionExpired }
        do { try call.batch.validate(limits: limits) }
        catch { throw ActorAuthenticationError.invalidRequest }
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        let acceptance = ingress.offer(call.batch)
        return try sessionReply(RealtimeReply(recipient: identity, sessionID: call.sessionID, sequence: call.sequence,
                                              attemptID: call.attemptID, acceptance: acceptance), session: session, maximumBytes: 16_384)
    }
}

public actor RealtimeClusterSender {
    private let system: IMActorSystem
    private let signer: ActorSigningIdentity
    private let trust: ActorTrustStore
    private let limits: RealtimeTransportLimits
    private let local: (descriptor: GatewayRealtimeDescriptor, inbound: GatewayRealtimeInbound)?
    private let incarnation = UUID()
    private var stopped = false
    private var active = 0
    private var roomDeliveryPeers: [RoomDeliverySession: IMNode] = [:]
    private var peerFailure: (@Sendable (ActorHostIdentity, GatewayRealtimeIdentity) async -> Void)?
    private var peerAvailability: [IMNode: Bool] = [:]
    public func configureRoomDeliveryPeerFailure(_ notify: @escaping @Sendable (ActorHostIdentity, GatewayRealtimeIdentity) async -> Void) {
        precondition(peerFailure == nil && !stopped); peerFailure = notify
    }
    func clusterChanged(_ change: RealtimePeerLifecycleChange) async {
        peerAvailability = change.available
        let localUnavailable = change.available[system.node] == false
        let failed = roomDeliveryPeers.filter { localUnavailable || change.available[$0.value] == false || change.invalidated.contains($0.value) }
        for (session, _) in failed {
            roomDeliveryPeers.removeValue(forKey: session)
            await peerFailure?(session.host, session.gateway)
        }
    }
    private var sessionCalls = 0
    private var sessionPeers: Set<GatewayRealtimeIdentity> = []
    private var authorizationCalls = 0
    private var authorizationPeers: [GatewayRealtimeIdentity: Int] = [:]
    private var messagePeers: [GatewayRealtimeIdentity: Int] = [:]
    private var peerActive: [GatewayRealtimeIdentity: Int] = [:]
    private var sessions: [GatewayRealtimeDescriptor: Session] = [:]
    private var openings: [GatewayRealtimeDescriptor: Task<Session, Error>] = [:]
    private struct Session: Sendable {
        let endpoint: GatewayRealtimeEndpoint
        let id: UUID
        let mac: ActorSessionMAC
        let expires: ContinuousClock.Instant
        var sequence: UInt64
    }
    init(system: IMActorSystem, signer: ActorSigningIdentity, trust: ActorTrustStore, limits: RealtimeTransportLimits,
         local: (GatewayRealtimeDescriptor, GatewayRealtimeInbound)? = nil) {
        self.system = system; self.signer = signer; self.trust = trust; self.limits = limits
        self.local = local
    }
    public func send(_ batch: RealtimeBatch, to target: GatewayRealtimeDescriptor) async throws -> RealtimeAcceptance {
        try Task.checkCancellation()
        try target.validate(); try batch.validate(limits: limits)
        // Reject unknown service/node destinations before ActorID resolution or network association.
        try trust.validateRealtimeReceiver(target.identity)
        guard target.identity == batch.recipient else { throw ActorAuthenticationError.wrongRecipient }
        try acquireCallback(to: target.identity)
        defer { releaseCallback(to: target.identity) }
        var session = try await session(for: target)
        try Task.checkCancellation()
        guard !stopped, session.expires > .now else { throw ActorAuthenticationError.sessionExpired }
        guard session.sequence < UInt64.max else { throw ActorAuthenticationError.sessionExpired }
        // Obtain the current counter after the handshake suspension; concurrent sends must not reuse it.
        session = sessions[target] ?? session
        guard session.sequence < UInt64.max else { throw ActorAuthenticationError.sessionExpired }
        session.sequence += 1; sessions[target] = session
        let call = RealtimeCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation, recipient: target.identity,
                                sessionID: session.id, sequence: session.sequence, attemptID: UUID(), batch: batch)
        let packet = try session.mac.seal(call, reply: false, maximumBytes: limits.maximumPacketBytes)
        do {
            let endpoint = session.endpoint
            let response = try await IMRemoteCall.with(timeout: limits.callTimeout) { try await endpoint.exchange(packet) }
            let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
            let reply = try session.mac.open(response, as: RealtimeReply.self, reply: true, maximumBytes: 16_384)
            try validatePeer(peer, target: target)
            guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
                  reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
            return reply.acceptance
        } catch {
            if let auth = error as? ActorAuthenticationError,
               auth == .sessionExpired || auth == .wrongRecipient, sessions[target]?.id == session.id {
                sessions.removeValue(forKey: target)
            }
            throw error
        }
    }
    public func sendJournalProjection(_ batch: RealtimeJournalProjectionBatch,
                                      to target: GatewayRealtimeDescriptor) async throws -> RealtimeJournalProjectionResult {
        try Task.checkCancellation()
        try target.validate()
        try validateJournalProjectionBatch(batch, limits: limits)
        try trust.validateRealtimeReceiver(target.identity)
        guard batch.fence.gatewayIncarnationID == target.identity.incarnationID else { throw ActorAuthenticationError.wrongRecipient }
        try acquireCallback(to: target.identity)
        defer { releaseCallback(to: target.identity) }
        var session = try await session(for: target)
        try Task.checkCancellation()
        guard !stopped, session.expires > .now else { throw ActorAuthenticationError.sessionExpired }
        session = sessions[target] ?? session
        guard session.sequence < UInt64.max else { throw ActorAuthenticationError.sessionExpired }
        session.sequence += 1; sessions[target] = session
        let call = JournalProjectionCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation,
            recipient: target.identity, sessionID: session.id, sequence: session.sequence, attemptID: UUID(), batch: batch)
        let packet = try session.mac.seal(call, reply: false, maximumBytes: limits.maximumPacketBytes)
        let result: RealtimeJournalProjectionResult
        do {
            let endpoint = session.endpoint
            let response = try await IMRemoteCall.with(timeout: limits.callTimeout) { try await endpoint.projectJournal(packet) }
            let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
            let reply = try session.mac.open(response, as: JournalProjectionReply.self, reply: true, maximumBytes: 16_384)
            try validatePeer(peer, target: target)
            guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
                  reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
            result = reply.result
        } catch {
            if let auth = error as? ActorAuthenticationError,
               auth == .sessionExpired || auth == .wrongRecipient, sessions[target]?.id == session.id {
                sessions.removeValue(forKey: target)
            }
            throw error
        }
        // A rejected journal receipt must not discard the authenticated
        // transport session shared with room subscriptions.
        try validateJournalProjectionReceipt(result, batch: batch)
        return result
    }
    public func sendRoomSubscription(_ delivery: RoomSubscriptionDelivery, sourceShardID: String,
                                     to target: GatewayRealtimeDescriptor) async throws -> RoomSubscriptionDeliveryResult {
        try Task.checkCancellation()
        try target.validate()
        try validateRoomSubscriptionDelivery(delivery, sourceShardID: sourceShardID, limits: limits)
        try trust.validateRealtimeReceiver(target.identity)
        try acquireCallback(to: target.identity)
        defer { releaseCallback(to: target.identity) }
        var session = try await session(for: target)
        try Task.checkCancellation()
        guard !stopped, session.expires > .now else { throw ActorAuthenticationError.sessionExpired }
        session = sessions[target] ?? session
        guard session.sequence < UInt64.max else { throw ActorAuthenticationError.sessionExpired }
        session.sequence += 1; sessions[target] = session
        let call = RoomSubscriptionCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation,
            recipient: target.identity, sessionID: session.id, sequence: session.sequence, attemptID: UUID(),
            sourceShardID: sourceShardID, delivery: delivery)
        let packet = try session.mac.seal(call, reply: false, maximumBytes: limits.maximumPacketBytes)
        do {
            let endpoint = session.endpoint
            let response = try await IMRemoteCall.with(timeout: limits.callTimeout) { try await endpoint.deliverRoomSubscription(packet) }
            let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
            let reply = try session.mac.open(response, as: RoomSubscriptionReply.self, reply: true, maximumBytes: 16_384)
            try validatePeer(peer, target: target)
            guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
                  reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
            try validateRoomSubscriptionReceipt(reply.result, delivery: delivery)
            return reply.result
        } catch {
            if let auth = error as? ActorAuthenticationError,
               auth == .sessionExpired || auth == .wrongRecipient, sessions[target]?.id == session.id {
                sessions.removeValue(forKey: target)
            }
            throw error
        }
    }
    public func sendRoomSubscriptionBatch(_ batch: RoomSubscriptionDeliveryBatch, sourceShardID: String,
                                          to target: GatewayRealtimeDescriptor) async throws -> RoomSubscriptionBatchResult {
        try Task.checkCancellation()
        try target.validate()
        let validated = try validateRoomSubscriptionBatch(batch, sourceShardID: sourceShardID, limits: limits)
        try trust.validateRealtimeReceiver(target.identity)
        let authorization = batch.deliveries.allSatisfy { $0.payload.isAuthorizationControl }
        if authorization { try acquireAuthorization(to: target.identity) }
        else { try acquireRoomMessages(to: target.identity) }
        defer {
            if authorization { releaseAuthorization(to: target.identity) }
            else { releaseRoomMessages(to: target.identity) }
        }
        if let local, target == local.descriptor {
            let serviceID = signer.serviceID
            return try await IMRemoteCall.with(timeout: limits.callTimeout) {
                try await local.inbound.deliverLocalRoomSubscriptionBatch(validated,
                    serviceID: serviceID, sourceShardID: sourceShardID)
            }
        }
        var session = try await session(for: target)
        try Task.checkCancellation()
        guard !stopped, session.expires > .now else { throw ActorAuthenticationError.sessionExpired }
        session = sessions[target] ?? session
        guard session.sequence < UInt64.max else { throw ActorAuthenticationError.sessionExpired }
        session.sequence += 1; sessions[target] = session
        let call = RoomSubscriptionBatchCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation,
            recipient: target.identity, sessionID: session.id, sequence: session.sequence, attemptID: UUID(),
            sourceShardID: sourceShardID, batch: batch)
        let packet = try session.mac.seal(call, reply: false, maximumBytes: limits.maximumPacketBytes)
        do {
            let endpoint = session.endpoint
            let response = try await IMRemoteCall.with(timeout: limits.callTimeout) { try await endpoint.deliverRoomSubscriptionBatch(packet) }
            let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
            let reply = try session.mac.open(response, as: RoomSubscriptionBatchReply.self, reply: true, maximumBytes: limits.maximumPacketBytes)
            try validatePeer(peer, target: target)
            guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
                  reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
            return try reply.result(for: validated)
        } catch {
            if let auth = error as? ActorAuthenticationError,
               auth == .sessionExpired || auth == .wrongRecipient, sessions[target]?.id == session.id {
                sessions.removeValue(forKey: target)
            }
            throw error
        }
    }
    public func sendDeliverySession(_ pulse: RoomDeliverySessionPulse, sourceShardID: String,
                                    to target: GatewayRealtimeDescriptor) async throws -> RoomDeliverySessionResult {
        try Task.checkCancellation(); try target.validate(); try pulse.session.validate()
        guard pulse.session.gateway == target.identity,
              pulse.sequence > 0, !sourceShardID.isEmpty else { throw ActorAuthenticationError.invalidConfiguration }
        try trust.validateRealtimeReceiver(target.identity)
        guard !stopped, sessionCalls < 8, !sessionPeers.contains(target.identity) else { throw ActorAuthenticationError.overloaded }
        sessionCalls += 1; sessionPeers.insert(target.identity)
        defer { sessionCalls -= 1; sessionPeers.remove(target.identity) }
        var session = try await session(for: target)
        try Task.checkCancellation()
        guard !stopped, session.expires > .now else { throw ActorAuthenticationError.sessionExpired }
        session = sessions[target] ?? session
        guard session.sequence < UInt64.max else { throw ActorAuthenticationError.sessionExpired }
        session.sequence += 1; sessions[target] = session
        let call = RoomDeliverySessionCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation,
            recipient: target.identity, sessionID: session.id, sequence: session.sequence, attemptID: UUID(),
            sourceNode: system.node, sourceShardID: sourceShardID, pulse: pulse)
        let packet = try session.mac.seal(call, reply: false, maximumBytes: 16_384)
        do {
        let endpoint = session.endpoint
        let response = try await IMRemoteCall.with(timeout: .seconds(2)) { try await endpoint.deliverySession(packet) }
        let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
        try validatePeer(peer, target: target)
        let reply = try session.mac.open(response, as: RoomDeliverySessionReply.self, reply: true, maximumBytes: 16_384)
        guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
              reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
        if reply.result == .accepted, pulse.kind == .open {
            guard !stopped, peerAvailability[endpoint.id.node] != false,
                  peerAvailability[system.node] != false else {
                throw ActorAuthenticationError.overloaded
            }
            roomDeliveryPeers = roomDeliveryPeers.filter { $0.key.host != pulse.session.host || $0.key.gateway != pulse.session.gateway }
            guard roomDeliveryPeers.count < 128 else { throw ActorAuthenticationError.overloaded }
            roomDeliveryPeers[pulse.session] = endpoint.id.node
        } else if pulse.kind == .retire { roomDeliveryPeers.removeValue(forKey: pulse.session) }
        return reply.result
        } catch {
            if let auth = error as? ActorAuthenticationError,
               auth == .sessionExpired || auth == .wrongRecipient, sessions[target]?.id == session.id {
                sessions.removeValue(forKey: target)
            }
            throw error
        }
    }
    // Every callback type shares these actual invocation counters. Admission
    // precedes handshake suspension; release belongs to the invocation's defer.
    func acquireCallback(to peer: GatewayRealtimeIdentity) throws {
        guard !stopped, active < limits.maximumConcurrentCalls,
              peerActive[peer, default: 0] < 2 else { throw ActorAuthenticationError.overloaded }
        active += 1; peerActive[peer, default: 0] += 1
    }
    func releaseCallback(to peer: GatewayRealtimeIdentity) {
        guard active > 0, let count = peerActive[peer], count > 0 else {
            assertionFailure("GatewayRealtimeEndpoint.releaseCallback underflow")
            return
        }
        active -= 1
        if count == 1 { peerActive.removeValue(forKey: peer) } else { peerActive[peer] = count - 1 }
    }
    func acquireRoomMessages(to peer: GatewayRealtimeIdentity) throws {
        guard !stopped, active < limits.maximumConcurrentCalls,
              messagePeers[peer, default: 0] < RealtimeTransportLimits.messageCallsPerPeer(global: limits.maximumConcurrentCalls)
        else { throw ActorAuthenticationError.overloaded }
        active += 1; messagePeers[peer, default: 0] += 1
    }
    func releaseRoomMessages(to peer: GatewayRealtimeIdentity) {
        guard active > 0, let count = messagePeers[peer], count > 0 else {
            assertionFailure("GatewayRealtimeEndpoint.releaseRoomMessages underflow")
            return
        }
        active -= 1
        if count == 1 { messagePeers.removeValue(forKey: peer) } else { messagePeers[peer] = count - 1 }
    }
    private func acquireAuthorization(to peer: GatewayRealtimeIdentity) throws {
        guard !stopped, authorizationCalls < 8, authorizationPeers[peer, default: 0] < 2 else { throw ActorAuthenticationError.overloaded }
        authorizationCalls += 1; authorizationPeers[peer, default: 0] += 1
    }
    private func releaseAuthorization(to peer: GatewayRealtimeIdentity) {
        guard authorizationCalls > 0, let count = authorizationPeers[peer], count > 0 else {
            assertionFailure("GatewayRealtimeEndpoint.releaseAuthorization underflow")
            return
        }
        authorizationCalls -= 1
        if count == 1 { authorizationPeers.removeValue(forKey: peer) } else { authorizationPeers[peer] = count - 1 }
    }
    private func session(for target: GatewayRealtimeDescriptor) async throws -> Session {
        if let cached = sessions[target], cached.expires > .now { return cached }
        if let opening = openings[target] { return try await opening.value }
        // A restarted stable node gets a new physical actor. Old in-flight calls
        // retain their captured session; retired cached generations must not
        // consume the whole 64-peer cache for five minutes.
        sessions = sessions.filter {
            $0.value.expires > .now && ($0.key.identity.nodeID != target.identity.nodeID || $0.key.identity == target.identity)
        }
        guard sessions.count + openings.count < limits.maximumPeers else { throw ActorAuthenticationError.overloaded }
        let system = self.system; let signer = self.signer; let trust = self.trust
        let limits = self.limits; let incarnation = self.incarnation
        let started = ContinuousClock.now
        let task = Task<Session, Error> {
            let id = try ActorProtobuf.decode(IMActorSystem.ActorID.self, from: target.endpointReference)
            guard id.node.endpoint.host == target.address, id.node.endpoint.port == target.port else { throw ActorAuthenticationError.wrongRecipient }
            system.connect(host: target.address, port: target.port)
            let endpoint = try GatewayRealtimeEndpoint.resolve(id: id, using: system)
            let agreement = Curve25519.KeyAgreement.PrivateKey()
            let hello = RealtimeHello(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation, recipient: target.identity, handshakeID: UUID(),
                                      endpointDigest: Data(SHA256.hash(data: target.endpointReference)), agreementKey: agreement.publicKey.rawRepresentation)
            let packet = try signer.sign(hello, maximumBytes: 16_384)
            let response = try await IMRemoteCall.with(timeout: limits.callTimeout) { try await endpoint.openSession(packet) }
            let (grant, peer) = try trust.verify(response, as: RealtimeGrant.self, maximumBytes: 16_384)
            guard peer.serviceID.rawValue == target.identity.serviceID, peer.permissions.contains(.realtimeReceive),
                  peer.gatewayNodeIDs.contains(target.identity.nodeID) || peer.serviceID.rawValue == target.identity.nodeID,
                  grant.hello.serviceID == signer.serviceID, grant.hello.version == 1, grant.hello.callerIncarnation == incarnation,
                  grant.hello.recipient == target.identity, grant.hello.handshakeID == hello.handshakeID,
                  grant.hello.endpointDigest == hello.endpointDigest, grant.hello.agreementKey == hello.agreementKey,
                  (1...300_000).contains(grant.remainingMilliseconds) else { throw ActorAuthenticationError.wrongRecipient }
            let mac = try ActorSessionMAC(privateKey: agreement, peerKey: grant.agreementKey ?? Data(),
                transcript: ActorProtobuf.encode(hello), sessionID: grant.sessionID,
                client: signer.serviceID, server: peer.serviceID)
            return Session(endpoint: endpoint, id: grant.sessionID, mac: mac, expires: started + .milliseconds(grant.remainingMilliseconds), sequence: 0)
        }
        openings[target] = task
        do {
            let result = try await task.value
            openings.removeValue(forKey: target)
            guard !stopped else { throw ActorAuthenticationError.overloaded }
            if let installed = sessions[target], installed.id == result.id { return installed }
            sessions[target] = result
            return result
        } catch { openings.removeValue(forKey: target); throw error }
    }
    private func validatePeer(_ peer: ActorTrustedService, target: GatewayRealtimeDescriptor) throws {
        guard peer.serviceID.rawValue == target.identity.serviceID, peer.permissions.contains(.realtimeReceive),
              peer.gatewayNodeIDs.contains(target.identity.nodeID) || peer.serviceID.rawValue == target.identity.nodeID else { throw ActorAuthenticationError.wrongRecipient }
    }
    public func stop(deadline: ContinuousClock.Instant) async -> Bool {
        stopped = true
        let peers = Array(roomDeliveryPeers.keys); roomDeliveryPeers.removeAll()
        for peer in peers { await peerFailure?(peer.host, peer.gateway) }
        while (active > 0 || authorizationCalls > 0 || sessionCalls > 0) && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { break }
        }
        guard active == 0, authorizationCalls == 0, sessionCalls == 0 else { return false }
        sessions.removeAll(); openings.removeAll()
        return true
    }
}

/// Node ownership keeps the local distributed actor alive until actual calls drain.
public final class RealtimeTransportHandle: Sendable {
    public let descriptor: GatewayRealtimeDescriptor
    public let sender: RealtimeClusterSender
    private let endpoint: GatewayRealtimeEndpoint
    private let inbound: GatewayRealtimeInbound
    private let system: IMActorSystem
    init(system: IMActorSystem, descriptor: GatewayRealtimeDescriptor, sender: RealtimeClusterSender,
         endpoint: GatewayRealtimeEndpoint, inbound: GatewayRealtimeInbound) {
        self.system = system; self.descriptor = descriptor; self.sender = sender; self.endpoint = endpoint; self.inbound = inbound
    }
    public func send(_ batch: RealtimeBatch, to target: GatewayRealtimeDescriptor) async throws -> RealtimeAcceptance {
        try await sender.send(batch, to: target)
    }
    public func sendDeliverySession(_ pulse: RoomDeliverySessionPulse, sourceShardID: String,
                                    to target: GatewayRealtimeDescriptor) async throws -> RoomDeliverySessionResult {
        try await sender.sendDeliverySession(pulse, sourceShardID: sourceShardID, to: target)
    }
    public func configureRoomSubscription(_ handler: any RoomSubscriptionHandler) async throws {
        try await inbound.configureRoomSubscription(handler)
        await inbound.startDeliveryLifecycle(system: system, sender: sender)
    }
    public func configureRoomDeliveryPeerFailure(_ notify: @escaping @Sendable (ActorHostIdentity, GatewayRealtimeIdentity) async -> Void) async {
        await sender.configureRoomDeliveryPeerFailure(notify)
        await inbound.startDeliveryLifecycle(system: system, sender: sender)
    }
    public func sendRoomSubscriptionBatch(_ batch: RoomSubscriptionDeliveryBatch, sourceShardID: String,
                                          to target: GatewayRealtimeDescriptor) async throws -> RoomSubscriptionBatchResult {
        try await sender.sendRoomSubscriptionBatch(batch, sourceShardID: sourceShardID, to: target)
    }
    public func sendRoomSubscription(_ delivery: RoomSubscriptionDelivery, sourceShardID: String,
                                     to target: GatewayRealtimeDescriptor) async throws -> RoomSubscriptionDeliveryResult {
        try await sender.sendRoomSubscription(delivery, sourceShardID: sourceShardID, to: target)
    }
    public func configureJournalProjection(_ handler: any RealtimeJournalProjectionHandler) async throws {
        try await inbound.configureJournalProjection(handler)
    }
    public func sendJournalProjection(_ batch: RealtimeJournalProjectionBatch,
                                      to target: GatewayRealtimeDescriptor) async throws -> RealtimeJournalProjectionResult {
        try await sender.sendJournalProjection(batch, to: target)
    }
    public func stop(deadline: ContinuousClock.Instant) async -> Bool {
        await inbound.stop()
        return await sender.stop(deadline: deadline)
    }
}

func buildRealtimeTransport(system: IMActorSystem, identity: GatewayRealtimeIdentity,
                           address: String, port: Int, signer: ActorSigningIdentity,
                           trust: ActorTrustStore, ingress: any RealtimeIngress,
                           serviceOwnerAccess: [ActorServiceID: Set<String>],
                           limits: RealtimeTransportLimits) throws -> RealtimeTransportHandle {
    guard identity.serviceID == signer.serviceID.rawValue, !serviceOwnerAccess.isEmpty else { throw ActorAuthenticationError.invalidConfiguration }
    try trust.validateRealtimeReceiver(identity)
    let inbound = GatewayRealtimeInbound(identity: identity, signer: signer, trust: trust, ingress: ingress,
                                           serviceOwnerAccess: serviceOwnerAccess, limits: limits)
    let endpoint = GatewayRealtimeEndpoint(actorSystem: system, service: inbound)
    let descriptor = GatewayRealtimeDescriptor(identity: identity, endpointReference: try ActorProtobuf.encode(endpoint.id), address: address, port: port)
    try descriptor.validate()
    inbound.bindEndpointReference(descriptor.endpointReference)
    return RealtimeTransportHandle(system: system, descriptor: descriptor,
                                    sender: RealtimeClusterSender(system: system, signer: signer, trust: trust, limits: limits,
                                        local: (descriptor, inbound)),
                                    endpoint: endpoint, inbound: inbound)
}

func validateRoomSubscriptionDelivery(_ delivery: RoomSubscriptionDelivery, sourceShardID: String,
                                      limits: RealtimeTransportLimits) throws {
    guard !sourceShardID.isEmpty, sourceShardID.utf8.count <= 128,
          sourceShardID == delivery.fence.activation.owner.shardID else { throw ActorAuthenticationError.invalidRequest }
    do { try delivery.validate(maximumPayloadBytes: limits.maximumPacketBytes) }
    catch { throw ActorAuthenticationError.invalidRequest }
}

func validateRoomSubscriptionReceipt(_ result: RoomSubscriptionDeliveryResult,
                                     delivery: RoomSubscriptionDelivery) throws {
    if case .appliedThrough(let sequence) = result, sequence != delivery.deliverySequence {
        throw ActorAuthenticationError.wrongRecipient
    }
}

@discardableResult
func validateRoomSubscriptionBatch(_ batch: RoomSubscriptionDeliveryBatch, sourceShardID: String,
                                   limits: RealtimeTransportLimits) throws -> ValidatedRoomSubscriptionBatch {
    guard !sourceShardID.isEmpty, sourceShardID.utf8.count <= 128 else { throw ActorAuthenticationError.invalidRequest }
    let validated: ValidatedRoomSubscriptionBatch
    do { validated = try batch.validated(maximumItems: limits.maximumBatchItems, maximumBytes: limits.maximumPacketBytes) }
    catch { throw ActorAuthenticationError.invalidRequest }
    guard validated.rooms.allSatisfy({ $0.fence.activation.owner.shardID == sourceShardID }) else {
        throw ActorAuthenticationError.invalidRequest
    }
    return validated
}

func validateRoomSubscriptionBatchReceipt(_ result: RoomSubscriptionBatchResult,
                                          batch: RoomSubscriptionDeliveryBatch) throws {
    try validateRoomSubscriptionBatchReceipt(result, validated: batch.validated())
}

private func validateRoomSubscriptionBatchReceipt(_ result: RoomSubscriptionBatchResult,
                                                 validated: ValidatedRoomSubscriptionBatch) throws {
    guard validated.accepts(result) else { throw ActorAuthenticationError.wrongRecipient }
}
