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
    private struct InboundCatalog: Sendable {
        var accepting = true
        var sessions: [UUID: Session] = [:]
        var roomSubscriptionHandler: (any RoomSubscriptionHandler)?
        var projectionHandler: (any RealtimeJournalProjectionHandler)?
    }
    private nonisolated let catalog = Mutex(InboundCatalog())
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
    // Per-session replay lock lets concurrent RPCs verify HMAC and decode PB across cores.
    private final class Session: Sendable {
        let service: ActorServiceID
        let incarnation: UUID
        let handshake: UUID
        let helloDigest: Data
        let expires: ContinuousClock.Instant
        let mac: ActorSessionMAC?
        let agreementKey: Data?
        private struct ReplayWindow: Sendable {
            var highest: UInt64 = 0
            var slots: [(sequence: UInt64, attemptID: UUID)?] = Array(repeating: nil, count: 1_024)
            var attempts: [UUID: UInt64] = [:]
        }
        private let replay = Mutex(ReplayWindow())

        init(service: ActorServiceID, incarnation: UUID, handshake: UUID, helloDigest: Data, mac: ActorSessionMAC?, agreementKey: Data?, expires: ContinuousClock.Instant) {
            self.service = service; self.incarnation = incarnation; self.handshake = handshake; self.helloDigest = helloDigest; self.mac = mac; self.agreementKey = agreementKey; self.expires = expires
        }
        func accept(sequence: UInt64, attemptID: UUID) throws {
            try replay.withLock { state in
                let window = UInt64(state.slots.count)
                let lower = state.highest >= window ? state.highest - window + 1 : 1
                guard sequence > 0, sequence >= lower else { throw ActorAuthenticationError.replay }
                if let old = state.attempts[attemptID], old >= lower { throw ActorAuthenticationError.replay }
                let index = Int(sequence % window)
                guard state.slots[index]?.sequence != sequence else { throw ActorAuthenticationError.replay }
                if let old = state.slots[index], state.attempts[old.attemptID] == old.sequence { state.attempts.removeValue(forKey: old.attemptID) }
                state.highest = max(state.highest, sequence)
                state.slots[index] = (sequence, attemptID)
                state.attempts[attemptID] = sequence
            }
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
        guard lifecycleWorker == nil, catalog.withLock({ $0.accepting }) else { return }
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
        let handler = catalog.withLock { $0.roomSubscriptionHandler }
        for peer in failed {
            deliveryPeers.removeValue(forKey: peer.session.host)
            _ = await handler?.applyDeliverySession(.init(session: peer.session, kind: .retire, sequence: 2),
                authenticatedServiceID: peer.serviceID)
        }
    }
    func stop() async {
        let handler = catalog.withLock { state -> (any RoomSubscriptionHandler)? in
            state.accepting = false
            state.sessions.removeAll()
            return state.roomSubscriptionHandler
        }
        lifecycleWorker?.cancel()
        for peer in deliveryPeers.values {
            _ = await handler?.applyDeliverySession(.init(session: peer.session, kind: .retire, sequence: 2),
                authenticatedServiceID: peer.serviceID)
        }
        deliveryPeers.removeAll(); deliveryPeerJoinRetryAt.removeAll()
        await lifecycleWorker?.value; lifecycleWorker = nil
    }
    @concurrent nonisolated func openSession(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard catalog.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let (hello, peer) = try trust.verify(packet, as: RealtimeHello.self, maximumBytes: 16_384)
        guard hello.serviceID == peer.serviceID else { throw ActorAuthenticationError.forbidden }
        guard hello.version == 1, hello.recipient == identity,
              endpointDigest.withLock({ $0 == hello.endpointDigest }) else { throw ActorAuthenticationError.wrongRecipient }
        guard peer.permissions.contains(.realtimePublish), !trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).isEmpty else {
            throw ActorAuthenticationError.forbidden
        }
        let now = ContinuousClock.now
        let transcript = try ActorProtobuf.encode(hello)
        let helloDigest = Data(SHA256.hash(data: transcript))
        if let existing = try catalog.withLock({ state -> (UUID, ContinuousClock.Instant, Data?)? in
            guard state.accepting else { throw ActorAuthenticationError.overloaded }
            state.sessions = state.sessions.filter { $0.value.expires > now }
            if let found = state.sessions.first(where: {
                $0.value.service == peer.serviceID && $0.value.incarnation == hello.callerIncarnation && $0.value.handshake == hello.handshakeID
            }) {
                guard found.value.helloDigest == helloDigest else { throw ActorAuthenticationError.invalidRequest }
                return (found.key, found.value.expires, found.value.agreementKey)
            }
            guard state.sessions.count < 256, state.sessions.values.filter({ $0.service == peer.serviceID }).count < 8 else {
                throw ActorAuthenticationError.overloaded
            }
            return nil
        }) {
            let duration = now.duration(to: existing.1).components
            let remaining = duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000
            return try signer.sign(RealtimeGrant(hello: hello, sessionID: existing.0, remainingMilliseconds: remaining, agreementKey: existing.2), maximumBytes: 16_384)
        }
        let candidateID = UUID()
        let agreement = hello.agreementKey.map { _ in Curve25519.KeyAgreement.PrivateKey() }
        let mac = try agreement.map { try ActorSessionMAC(privateKey: $0, peerKey: hello.agreementKey!,
            transcript: transcript, sessionID: candidateID, client: peer.serviceID, server: signer.serviceID) }
        let candidate = Session(service: peer.serviceID, incarnation: hello.callerIncarnation, handshake: hello.handshakeID,
            helloDigest: helloDigest, mac: mac, agreementKey: agreement?.publicKey.rawRepresentation, expires: now + .seconds(300))
        let installed = try catalog.withLock { state -> (UUID, ContinuousClock.Instant, Data?) in
            guard state.accepting else { throw ActorAuthenticationError.overloaded }
            state.sessions = state.sessions.filter { $0.value.expires > now }
            if let found = state.sessions.first(where: {
                $0.value.service == peer.serviceID && $0.value.incarnation == hello.callerIncarnation && $0.value.handshake == hello.handshakeID
            }) {
                guard found.value.helloDigest == helloDigest else { throw ActorAuthenticationError.invalidRequest }
                return (found.key, found.value.expires, found.value.agreementKey)
            }
            guard state.sessions.count < 256, state.sessions.values.filter({ $0.service == peer.serviceID }).count < 8 else {
                throw ActorAuthenticationError.overloaded
            }
            state.sessions[candidateID] = candidate
            return (candidateID, candidate.expires, candidate.agreementKey)
        }
        let duration = now.duration(to: installed.1).components
        let remaining = duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000
        return try signer.sign(RealtimeGrant(hello: hello, sessionID: installed.0, remainingMilliseconds: remaining, agreementKey: installed.2), maximumBytes: 16_384)
    }
    private nonisolated func verifySessionPacket<Body: Decodable & ActorSessionBoundCall & ActorMACBody>(_ packet: ActorSignedPacket,
        as type: Body.Type) throws -> (Body, ActorTrustedService) {
        if packet.signature.count == 32 {
            let id = try ActorSessionMAC.packetSessionID(packet)
            let session = catalog.withLock { $0.sessions[id] }
            guard let session, session.expires > .now, let mac = session.mac else {
                throw ActorAuthenticationError.sessionExpired
            }
            let body = try mac.open(packet, as: type, reply: false, maximumBytes: limits.maximumPacketBytes)
            guard body.sessionID == id else { throw ActorAuthenticationError.wrongRecipient }
            return (body, try trust.configuredService(packet.signerID))
        }
        let (body, peer) = try trust.verify(packet, as: type, maximumBytes: limits.maximumPacketBytes)
        let session = catalog.withLock { $0.sessions[body.sessionID] }
        guard session?.mac == nil else { throw ActorAuthenticationError.invalidSignature }
        return (body, peer)
    }
    private nonisolated func sessionReply<Body: Encodable & ActorMACBody>(_ body: Body, session: Session, maximumBytes: Int) throws -> ActorSignedPacket {
        if let mac = session.mac { return try mac.seal(body, reply: true, maximumBytes: maximumBytes) }
        return try signer.sign(body, maximumBytes: maximumBytes)
    }
    private nonisolated func activeSession(id: UUID, service: ActorServiceID, incarnation: UUID) throws -> Session {
        try catalog.withLock { state in
            guard state.accepting else { throw ActorAuthenticationError.overloaded }
            guard let session = state.sessions[id], session.expires > .now,
                  session.service == service, session.incarnation == incarnation else {
                throw ActorAuthenticationError.sessionExpired
            }
            return session
        }
    }
    func configureJournalProjection(_ handler: any RealtimeJournalProjectionHandler) throws {
        try catalog.withLock { state in
            guard state.accepting, state.projectionHandler == nil else { throw ActorAuthenticationError.invalidConfiguration }
            state.projectionHandler = handler
        }
    }
    func configureRoomSubscription(_ handler: any RoomSubscriptionHandler) throws {
        try catalog.withLock { state in
            guard state.accepting, state.roomSubscriptionHandler == nil else { throw ActorAuthenticationError.invalidConfiguration }
            state.roomSubscriptionHandler = handler
        }
    }
    @concurrent nonisolated func deliverRoomSubscriptionBatch(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard catalog.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: RoomSubscriptionBatchCall.self)
        guard call.serviceID == peer.serviceID, peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).contains(call.sourceShardID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        guard call.version == 1, call.recipient == identity else { throw ActorAuthenticationError.wrongRecipient }
        let session = try activeSession(id: call.sessionID, service: peer.serviceID, incarnation: call.callerIncarnation)
        let validated = try validateRoomSubscriptionBatch(call.batch, sourceShardID: call.sourceShardID, limits: limits)
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        let result = try await applyRoomSubscriptionBatch(validated, serviceID: peer.serviceID, sourceShardID: call.sourceShardID)
        return try sessionReply(RoomSubscriptionBatchReply(recipient: identity, sessionID: call.sessionID,
            sequence: call.sequence, attemptID: call.attemptID, results: try validated.orderedResults(result)), session: session, maximumBytes: limits.maximumPacketBytes)
    }
    // Only the native composition's exact local descriptor can reach these
    // typed boundaries. Network callers still use authenticated session packets.
    @concurrent nonisolated func deliverLocalRoomSubscriptionBatch(_ validated: ValidatedRoomSubscriptionBatch,
                                                                   serviceID: ActorServiceID, sourceShardID: String) async throws -> RoomSubscriptionBatchResult {
        try Task.checkCancellation()
        guard catalog.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let peer = try trust.configuredService(serviceID)
        guard peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: serviceID, configured: serviceOwnerAccess[serviceID]).contains(sourceShardID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        return try await applyRoomSubscriptionBatch(validated, serviceID: serviceID, sourceShardID: sourceShardID)
    }
    @concurrent nonisolated func deliverLocalRoomSubscription(_ delivery: RoomSubscriptionDelivery,
                                                              serviceID: ActorServiceID, sourceShardID: String) async throws -> RoomSubscriptionDeliveryResult {
        try Task.checkCancellation()
        let handler = try catalog.withLock { state -> (any RoomSubscriptionHandler)? in
            guard state.accepting else { throw ActorAuthenticationError.overloaded }
            return state.roomSubscriptionHandler
        }
        let peer = try trust.configuredService(serviceID)
        guard peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: serviceID, configured: serviceOwnerAccess[serviceID]).contains(sourceShardID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        try validateRoomSubscriptionDelivery(delivery, sourceShardID: sourceShardID, limits: limits)
        let result = await handler?.applyRoomSubscription(delivery,
            authenticatedServiceID: serviceID.rawValue, sourceShardID: sourceShardID) ?? .stale
        try validateRoomSubscriptionReceipt(result, delivery: delivery)
        return result
    }
    @concurrent nonisolated func deliverLocalJournalProjection(_ batch: RealtimeJournalProjectionBatch,
                                                               serviceID: ActorServiceID) async throws -> RealtimeJournalProjectionResult {
        try Task.checkCancellation()
        let handler = try catalog.withLock { state -> (any RealtimeJournalProjectionHandler)? in
            guard state.accepting else { throw ActorAuthenticationError.overloaded }
            return state.projectionHandler
        }
        let peer = try trust.configuredService(serviceID)
        guard peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: serviceID, configured: serviceOwnerAccess[serviceID]).contains(batch.source.sourceID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        guard batch.fence.gatewayIncarnationID == identity.incarnationID else { throw ActorAuthenticationError.wrongRecipient }
        try validateJournalProjectionBatch(batch, limits: limits)
        return handler?.applyJournalProjection(batch, authenticatedServiceID: serviceID.rawValue) ?? .stale
    }
    @concurrent nonisolated func deliverLocalBatch(_ batch: RealtimeBatch,
                                                   serviceID: ActorServiceID) async throws -> RealtimeAcceptance {
        try Task.checkCancellation()
        guard catalog.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let peer = try trust.configuredService(serviceID)
        guard batch.recipient == identity else { throw ActorAuthenticationError.wrongRecipient }
        let owners = trust.authorizedSources(for: serviceID, configured: serviceOwnerAccess[serviceID])
        guard peer.permissions.contains(.realtimePublish), !owners.isEmpty,
              batch.deliveries.allSatisfy({ owners.contains($0.topic.owner.shardID) }) else { throw ActorAuthenticationError.forbidden }
        do { try batch.validate(limits: limits) }
        catch { throw ActorAuthenticationError.invalidRequest }
        return ingress.offer(batch)
    }
    @concurrent nonisolated func deliverLocalDeliverySession(_ pulse: RoomDeliverySessionPulse, sourceNode: IMNode,
                                                             serviceID: ActorServiceID, sourceShardID: String) async throws -> RoomDeliverySessionResult {
        try Task.checkCancellation()
        guard catalog.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let peer = try trust.configuredService(serviceID)
        guard peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: serviceID, configured: serviceOwnerAccess[serviceID]).contains(sourceShardID) == true,
              pulse.session.gateway == identity else { throw ActorAuthenticationError.forbidden }
        try pulse.session.validate()
        guard pulse.sequence > 0 else { throw ActorAuthenticationError.invalidConfiguration }
        return try await applyAuthenticatedDeliverySession(pulse, sourceNode: sourceNode, serviceID: serviceID)
    }
    private nonisolated func applyRoomSubscriptionBatch(_ validated: ValidatedRoomSubscriptionBatch,
                                                        serviceID: ActorServiceID, sourceShardID: String) async throws -> RoomSubscriptionBatchResult {
        let handler = catalog.withLock { $0.roomSubscriptionHandler }
        let result = await handler?.applyRoomSubscriptionBatch(validated,
            authenticatedServiceID: serviceID.rawValue, sourceShardID: sourceShardID)
            ?? RoomSubscriptionBatchResult(receipts: validated.rooms.map(\.fence).map { .init(fence: $0, result: .stale) })
        try validateRoomSubscriptionBatchReceipt(result, validated: validated)
        return result
    }
    @concurrent nonisolated func deliverySession(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard catalog.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: RoomDeliverySessionCall.self)
        guard call.serviceID == peer.serviceID, peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).contains(call.sourceShardID) == true,
              call.pulse.session.gateway == identity else { throw ActorAuthenticationError.forbidden }
        guard call.version == 1, call.recipient == identity else { throw ActorAuthenticationError.wrongRecipient }
        let session = try activeSession(id: call.sessionID, service: peer.serviceID, incarnation: call.callerIncarnation)
        try call.pulse.session.validate()
        guard call.pulse.sequence > 0 else { throw ActorAuthenticationError.invalidConfiguration }
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        let result = try await applyAuthenticatedDeliverySession(call.pulse, sourceNode: call.sourceNode, serviceID: peer.serviceID)
        return try deliverySessionReply(result, call: call, session: session)
    }

    private func applyAuthenticatedDeliverySession(_ pulse: RoomDeliverySessionPulse, sourceNode: IMNode,
                                                   serviceID: ActorServiceID) async throws -> RoomDeliverySessionResult {
        let handler = try catalog.withLock { state -> (any RoomSubscriptionHandler)? in
            guard state.accepting else { throw ActorAuthenticationError.overloaded }
            return state.roomSubscriptionHandler
        }
        guard let system = clusterSystem, let handler else {
            throw ActorAuthenticationError.invalidConfiguration
        }
        let revision = lifecycleRevision
        if pulse.kind == .open {
            if let old = deliveryPeers[pulse.session.host],
               old.node != sourceNode { throw ActorAuthenticationError.wrongRecipient }
            guard deliveryPeers[pulse.session.host] != nil || deliveryPeers.count < 128 else {
                throw ActorAuthenticationError.overloaded
            }
            // Native events establish exact-incarnation liveness. An unknown
            // peer must not occupy the entire remote-call budget waiting for
            // gossip; reject this open without installing any authorization.
            guard peerAvailability[sourceNode] == true,
                  peerAvailability[system.node] != false else {
                if peerAvailability[sourceNode] == nil,
                   peerAvailability[system.node] != false {
                    requestDeliveryPeerJoin(sourceNode, system: system)
                }
                return .resetRequired
            }
            deliveryPeerJoinRetryAt.removeValue(forKey: sourceNode)
        }
        var result = await handler.applyDeliverySession(pulse, authenticatedServiceID: serviceID.rawValue)
        if pulse.kind == .open, revision != lifecycleRevision || !catalog.withLock({ $0.accepting }) {
            _ = await handler.applyDeliverySession(.init(session: pulse.session, kind: .retire, sequence: 2),
                authenticatedServiceID: serviceID.rawValue)
            result = .resetRequired
        }
        if pulse.kind == .open, result == .accepted {
            deliveryPeers[pulse.session.host] = .init(session: pulse.session,
                serviceID: serviceID.rawValue, node: sourceNode)
        }
        if pulse.kind == .retire, deliveryPeers[pulse.session.host]?.session == pulse.session {
            deliveryPeers.removeValue(forKey: pulse.session.host)
        }
        return result
    }

    private nonisolated func deliverySessionReply(_ result: RoomDeliverySessionResult, call: RoomDeliverySessionCall,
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
    @concurrent nonisolated func deliverRoomSubscription(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard catalog.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: RoomSubscriptionCall.self)
        guard call.serviceID == peer.serviceID, peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).contains(call.sourceShardID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        guard call.version == 1, call.recipient == identity else { throw ActorAuthenticationError.wrongRecipient }
        let session = try activeSession(id: call.sessionID, service: peer.serviceID, incarnation: call.callerIncarnation)
        try validateRoomSubscriptionDelivery(call.delivery, sourceShardID: call.sourceShardID, limits: limits)
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        // Session authentication grants a transport call only. Exact room fence,
        // member authority and trusted lease deadlines belong to this handler.
        let handler = catalog.withLock { $0.roomSubscriptionHandler }
        let result = await handler?.applyRoomSubscription(call.delivery,
            authenticatedServiceID: peer.serviceID.rawValue, sourceShardID: call.sourceShardID) ?? .stale
        try validateRoomSubscriptionReceipt(result, delivery: call.delivery)
        return try sessionReply(RoomSubscriptionReply(recipient: identity, sessionID: call.sessionID,
            sequence: call.sequence, attemptID: call.attemptID, result: result), session: session, maximumBytes: 16_384)
    }
    @concurrent nonisolated func projectJournal(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard catalog.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: JournalProjectionCall.self)
        guard call.serviceID == peer.serviceID, peer.permissions.contains(.realtimePublish),
              trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID]).contains(call.batch.source.sourceID) == true else {
            throw ActorAuthenticationError.forbidden
        }
        guard call.version == 1, call.recipient == identity,
              call.batch.fence.gatewayIncarnationID == identity.incarnationID else { throw ActorAuthenticationError.wrongRecipient }
        let session = try activeSession(id: call.sessionID, service: peer.serviceID, incarnation: call.callerIncarnation)
        try validateJournalProjectionBatch(call.batch, limits: limits)
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        // The trusted handler owns exact-token/cold-cut authorization and commits
        // synchronously. No publisher grant or queue acceptance creates authority.
        let handler = catalog.withLock { $0.projectionHandler }
        let result = handler?.applyJournalProjection(call.batch, authenticatedServiceID: peer.serviceID.rawValue) ?? .stale
        return try sessionReply(JournalProjectionReply(recipient: identity, sessionID: call.sessionID,
            sequence: call.sequence, attemptID: call.attemptID, result: result), session: session, maximumBytes: 16_384)
    }
    @concurrent nonisolated func exchange(_ packet: ActorSignedPacket) async throws -> ActorSignedPacket {
        guard catalog.withLock({ $0.accepting }) else { throw ActorAuthenticationError.overloaded }
        let (call, peer) = try verifySessionPacket(packet, as: RealtimeCall.self)
        guard call.serviceID == peer.serviceID else { throw ActorAuthenticationError.forbidden }
        guard call.version == 1, call.recipient == identity, call.batch.recipient == identity else { throw ActorAuthenticationError.wrongRecipient }
        let owners = trust.authorizedSources(for: peer.serviceID, configured: serviceOwnerAccess[peer.serviceID])
        guard peer.permissions.contains(.realtimePublish), !owners.isEmpty,
              call.batch.deliveries.allSatisfy({ owners.contains($0.topic.owner.shardID) }) else { throw ActorAuthenticationError.forbidden }
        let session = try activeSession(id: call.sessionID, service: peer.serviceID, incarnation: call.callerIncarnation)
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
        if let local, target == local.descriptor {
            let serviceID = signer.serviceID
            return try await IMRemoteCall.with(timeout: limits.callTimeout) {
                try await local.inbound.deliverLocalBatch(batch, serviceID: serviceID)
            }
        }
        let session = try await nextSession(for: target)
        let call = RealtimeCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation, recipient: target.identity,
                                sessionID: session.id, sequence: session.sequence, attemptID: UUID(), batch: batch)
        do {
            return try await performExchange(call, session: session, target: target)
        } catch {
            evictSessionIfRejected(error, target: target, sessionID: session.id)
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
        if let local, target == local.descriptor {
            let serviceID = signer.serviceID
            let result = try await IMRemoteCall.with(timeout: limits.callTimeout) {
                try await local.inbound.deliverLocalJournalProjection(batch, serviceID: serviceID)
            }
            try validateJournalProjectionReceipt(result, batch: batch)
            return result
        }
        let session = try await nextSession(for: target)
        let call = JournalProjectionCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation,
            recipient: target.identity, sessionID: session.id, sequence: session.sequence, attemptID: UUID(), batch: batch)
        let result: RealtimeJournalProjectionResult
        do {
            result = try await performJournalProjection(call, session: session, target: target)
        } catch {
            evictSessionIfRejected(error, target: target, sessionID: session.id)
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
        if let local, target == local.descriptor {
            let serviceID = signer.serviceID
            return try await IMRemoteCall.with(timeout: limits.callTimeout) {
                try await local.inbound.deliverLocalRoomSubscription(delivery,
                    serviceID: serviceID, sourceShardID: sourceShardID)
            }
        }
        let session = try await nextSession(for: target)
        let call = RoomSubscriptionCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation,
            recipient: target.identity, sessionID: session.id, sequence: session.sequence, attemptID: UUID(),
            sourceShardID: sourceShardID, delivery: delivery)
        do {
            return try await performRoomSubscription(call, delivery: delivery, session: session, target: target)
        } catch {
            evictSessionIfRejected(error, target: target, sessionID: session.id)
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
        let session = try await nextSession(for: target)
        let call = RoomSubscriptionBatchCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation,
            recipient: target.identity, sessionID: session.id, sequence: session.sequence, attemptID: UUID(),
            sourceShardID: sourceShardID, batch: batch)
        do {
            return try await performRoomSubscriptionBatch(call, validated: validated, session: session, target: target)
        } catch {
            evictSessionIfRejected(error, target: target, sessionID: session.id)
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
        if let local, target == local.descriptor {
            let serviceID = signer.serviceID
            let sourceNode = system.node
            let result = try await IMRemoteCall.with(timeout: .seconds(2)) {
                try await local.inbound.deliverLocalDeliverySession(pulse, sourceNode: sourceNode,
                    serviceID: serviceID, sourceShardID: sourceShardID)
            }
            try recordDeliverySessionResult(result, pulse: pulse, targetNode: sourceNode)
            return result
        }
        let session = try await nextSession(for: target)
        let call = RoomDeliverySessionCall(serviceID: signer.serviceID, version: 1, callerIncarnation: incarnation,
            recipient: target.identity, sessionID: session.id, sequence: session.sequence, attemptID: UUID(),
            sourceNode: system.node, sourceShardID: sourceShardID, pulse: pulse)
        do {
            let result = try await performDeliverySession(call, session: session, target: target)
            try recordDeliverySessionResult(result, pulse: pulse, targetNode: session.endpoint.id.node)
            return result
        } catch {
            evictSessionIfRejected(error, target: target, sessionID: session.id)
            throw error
        }
    }
    private func nextSession(for target: GatewayRealtimeDescriptor) async throws -> Session {
        var session = try await session(for: target)
        try Task.checkCancellation()
        guard !stopped, session.expires > .now else { throw ActorAuthenticationError.sessionExpired }
        // Obtain the current counter after the handshake suspension; concurrent sends must not reuse it.
        session = sessions[target] ?? session
        guard session.sequence < UInt64.max else { throw ActorAuthenticationError.sessionExpired }
        session.sequence += 1; sessions[target] = session
        return session
    }
    private func evictSessionIfRejected(_ error: any Error, target: GatewayRealtimeDescriptor, sessionID: UUID) {
        if let auth = error as? ActorAuthenticationError,
           auth == .sessionExpired || auth == .wrongRecipient, sessions[target]?.id == sessionID {
            sessions.removeValue(forKey: target)
        }
    }
    private func recordDeliverySessionResult(_ result: RoomDeliverySessionResult, pulse: RoomDeliverySessionPulse,
                                             targetNode: IMNode) throws {
        if result == .accepted, pulse.kind == .open {
            guard !stopped, peerAvailability[targetNode] != false,
                  peerAvailability[system.node] != false else {
                throw ActorAuthenticationError.overloaded
            }
            roomDeliveryPeers = roomDeliveryPeers.filter { $0.key.host != pulse.session.host || $0.key.gateway != pulse.session.gateway }
            guard roomDeliveryPeers.count < 128 else { throw ActorAuthenticationError.overloaded }
            roomDeliveryPeers[pulse.session] = targetNode
        } else if pulse.kind == .retire {
            roomDeliveryPeers.removeValue(forKey: pulse.session)
        }
    }
    @concurrent private nonisolated func performExchange(_ call: RealtimeCall, session: Session,
                                                         target: GatewayRealtimeDescriptor) async throws -> RealtimeAcceptance {
        let packet = try session.mac.seal(call, reply: false, maximumBytes: limits.maximumPacketBytes)
        let endpoint = session.endpoint
        let response = try await IMRemoteCall.with(timeout: limits.callTimeout) { try await endpoint.exchange(packet) }
        let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
        let reply = try session.mac.open(response, as: RealtimeReply.self, reply: true, maximumBytes: 16_384)
        try validatePeer(peer, target: target)
        guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
              reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
        return reply.acceptance
    }
    @concurrent private nonisolated func performJournalProjection(_ call: JournalProjectionCall, session: Session,
                                                                  target: GatewayRealtimeDescriptor) async throws -> RealtimeJournalProjectionResult {
        let packet = try session.mac.seal(call, reply: false, maximumBytes: limits.maximumPacketBytes)
        let endpoint = session.endpoint
        let response = try await IMRemoteCall.with(timeout: limits.callTimeout) { try await endpoint.projectJournal(packet) }
        let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
        let reply = try session.mac.open(response, as: JournalProjectionReply.self, reply: true, maximumBytes: 16_384)
        try validatePeer(peer, target: target)
        guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
              reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
        return reply.result
    }
    @concurrent private nonisolated func performRoomSubscription(_ call: RoomSubscriptionCall,
                                                                 delivery: RoomSubscriptionDelivery, session: Session,
                                                                 target: GatewayRealtimeDescriptor) async throws -> RoomSubscriptionDeliveryResult {
        let packet = try session.mac.seal(call, reply: false, maximumBytes: limits.maximumPacketBytes)
        let endpoint = session.endpoint
        let response = try await IMRemoteCall.with(timeout: limits.callTimeout) { try await endpoint.deliverRoomSubscription(packet) }
        let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
        let reply = try session.mac.open(response, as: RoomSubscriptionReply.self, reply: true, maximumBytes: 16_384)
        try validatePeer(peer, target: target)
        guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
              reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
        try validateRoomSubscriptionReceipt(reply.result, delivery: delivery)
        return reply.result
    }
    @concurrent private nonisolated func performRoomSubscriptionBatch(_ call: RoomSubscriptionBatchCall,
                                                                      validated: ValidatedRoomSubscriptionBatch, session: Session,
                                                                      target: GatewayRealtimeDescriptor) async throws -> RoomSubscriptionBatchResult {
        let packet = try session.mac.seal(call, reply: false, maximumBytes: limits.maximumPacketBytes)
        let endpoint = session.endpoint
        let response = try await IMRemoteCall.with(timeout: limits.callTimeout) { try await endpoint.deliverRoomSubscriptionBatch(packet) }
        let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
        let reply = try session.mac.open(response, as: RoomSubscriptionBatchReply.self, reply: true, maximumBytes: limits.maximumPacketBytes)
        try validatePeer(peer, target: target)
        guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
              reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
        return try reply.result(for: validated)
    }
    @concurrent private nonisolated func performDeliverySession(_ call: RoomDeliverySessionCall, session: Session,
                                                                target: GatewayRealtimeDescriptor) async throws -> RoomDeliverySessionResult {
        let packet = try session.mac.seal(call, reply: false, maximumBytes: 16_384)
        let endpoint = session.endpoint
        let response = try await IMRemoteCall.with(timeout: .seconds(2)) { try await endpoint.deliverySession(packet) }
        let peer = try trust.configuredService(try ActorServiceID(target.identity.serviceID))
        try validatePeer(peer, target: target)
        let reply = try session.mac.open(response, as: RoomDeliverySessionReply.self, reply: true, maximumBytes: 16_384)
        guard reply.recipient == target.identity, reply.sessionID == call.sessionID,
              reply.sequence == call.sequence, reply.attemptID == call.attemptID else { throw ActorAuthenticationError.wrongRecipient }
        return reply.result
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
        let started = ContinuousClock.now
        let task = launchSessionOpen(for: target, started: started)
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
    private nonisolated func launchSessionOpen(for target: GatewayRealtimeDescriptor,
                                               started: ContinuousClock.Instant) -> Task<Session, Error> {
        Task<Session, Error> { [self] in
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
    }
    private nonisolated func validatePeer(_ peer: ActorTrustedService, target: GatewayRealtimeDescriptor) throws {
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
