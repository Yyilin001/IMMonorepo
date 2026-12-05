import Crypto
import Foundation
import IMActorContracts
import Synchronization

public struct ActorAuthenticationLimits: Sendable {
    public let maximumRequestBytes: Int
    public let maximumReplyBytes: Int
    public let maximumSessions: Int
    public let maximumSessionsPerService: Int
    public let replayWindow: Int
    public let sessionLifetime: ActorMilliseconds

    public init(maximumRequestBytes: Int = 1_048_576, maximumReplyBytes: Int = 8_388_608,
                maximumSessions: Int = 256, maximumSessionsPerService: Int = 8,
                replayWindow: Int = 1_024, sessionLifetimeMilliseconds: Int64 = 300_000) throws {
        guard (1...16_777_216).contains(maximumRequestBytes),
              (1...16_777_216).contains(maximumReplyBytes),
              (1...4_096).contains(maximumSessions),
              (1...maximumSessions).contains(maximumSessionsPerService),
              (1...8_192).contains(replayWindow)
        else { throw ActorAuthenticationError.invalidConfiguration }
        self.maximumRequestBytes = maximumRequestBytes
        self.maximumReplyBytes = maximumReplyBytes
        self.maximumSessions = maximumSessions
        self.maximumSessionsPerService = maximumSessionsPerService
        self.replayWindow = replayWindow
        self.sessionLifetime = try .init(sessionLifetimeMilliseconds)
    }
}

/// 仅在报文认证、身份、角色与重放检查后创建的非 Codable 证明。
/// 原生与远程适配器都必须经过此边界。
public struct ActorVerifiedCall: Sendable {
    public let call: ActorAuthenticatedCall
    public let deadline: ContinuousClock.Instant
    // Diagnostic monotonic boundaries only; never used to grant authority.
    var sendAccount: CoreSendAccount? = nil
    var sessionMAC: ActorSessionMAC? = nil
    var authenticationEnteredAt: ContinuousClock.Instant? = nil
    var authenticationReturnedAt: ContinuousClock.Instant? = nil
}

/// 宿主签发的进程内证明，对应远程会话使用的同一已签名握手消息。
/// 调用方不能序列化或构造它。
final class ActorLocalCapability: Sendable {
    let issuer: UUID
    let generation: UUID
    let sessionID: UUID
    let serviceID: ActorServiceID
    let callerIncarnation: UUID
    let host: ActorHostIdentity
    let peer: ActorTrustedService

    fileprivate init(issuer: UUID, generation: UUID, sessionID: UUID,
                     serviceID: ActorServiceID, callerIncarnation: UUID,
                     host: ActorHostIdentity, peer: ActorTrustedService) {
        self.issuer = issuer
        self.generation = generation
        self.sessionID = sessionID
        self.serviceID = serviceID
        self.callerIncarnation = callerIncarnation
        self.host = host
        self.peer = peer
    }
}

/// 宿主签发的会话随机数提供重放保护，无须信任远程墙上时钟，
/// 也无须保留每次历史尝试。随机数过期后即失效，
/// 即使其重放窗口已从内存移除也不会重新有效。
public final class ActorSessionAuthenticator: Sendable {
    private let host: ActorHostIdentity
    private let trust: ActorTrustStore
    private let limits: ActorAuthenticationLimits
    private let now: @Sendable () -> ContinuousClock.Instant
    private let localIssuer = UUID()
    private struct Catalog: Sendable {
        var sessions: [UUID: Session] = [:]
        var helloSessions: [HelloKey: UUID] = [:]
        var serviceCounts: [ActorServiceID: Int] = [:]
        var nextExpiry: ContinuousClock.Instant?

        mutating func prune(at instant: ContinuousClock.Instant) {
            guard let nextExpiry, nextExpiry <= instant else { return }
            for (id, session) in sessions where session.expires <= instant {
                session.sendAccount?.retire()
                sessions.removeValue(forKey: id)
                helloSessions.removeValue(forKey: session.key)
                let remaining = serviceCounts[session.key.serviceID, default: 1] - 1
                if remaining == 0 { serviceCounts.removeValue(forKey: session.key.serviceID) }
                else { serviceCounts[session.key.serviceID] = remaining }
            }
            self.nextExpiry = sessions.values.map(\.expires).min()
        }
    }
    private let catalog = Mutex(Catalog())

    public init(host: ActorHostIdentity, trust: ActorTrustStore,
                limits: ActorAuthenticationLimits,
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.host = host
        self.trust = trust
        self.limits = limits
        self.now = now
    }

    package func authorizedSources(for serviceID: ActorServiceID, configured: Set<String>?) -> Set<String> {
        trust.authorizedSources(for: serviceID, configured: configured)
    }

    public func openSession(_ packet: ActorSignedPacket) throws -> ActorSessionGrant {
        try openSession(packet, sendCapacity: nil)
    }

    func openSession(_ packet: ActorSignedPacket, sendCapacity: CoreSendCapacity?) throws -> ActorSessionGrant {
        let (hello, peer) = try trust.verify(packet, as: ActorSessionHello.self,
                                            maximumBytes: min(16_384, limits.maximumRequestBytes))
        return try openVerifiedSession(hello, peer: peer, sendCapacity: sendCapacity)
    }

    func openLocalSession(_ packet: ActorSignedPacket, generation: UUID, sendCapacity: CoreSendCapacity? = nil) throws
        -> (ActorSessionGrant, ActorLocalCapability) {
        let (hello, peer) = try trust.verify(packet, as: ActorSessionHello.self,
                                            maximumBytes: min(16_384, limits.maximumRequestBytes))
        let grant = try openVerifiedSession(hello, peer: peer, sendCapacity: sendCapacity)
        return (grant, ActorLocalCapability(issuer: localIssuer, generation: generation,
            sessionID: grant.sessionID, serviceID: peer.serviceID,
            callerIncarnation: hello.callerIncarnation, host: host, peer: peer))
    }

    private func openVerifiedSession(_ hello: ActorSessionHello,
                                     peer: ActorTrustedService, sendCapacity: CoreSendCapacity?) throws -> ActorSessionGrant {
        guard hello.version == ActorSessionHello.protocolVersion else { throw ActorAuthenticationError.unsupportedVersion }
        guard hello.serviceID == peer.serviceID else { throw ActorAuthenticationError.forbidden }
        guard hello.recipient == host else { throw ActorAuthenticationError.wrongRecipient }
        guard !peer.permissions.isEmpty else { throw ActorAuthenticationError.forbidden }
        let instant = now()
        let key = HelloKey(serviceID: peer.serviceID, incarnation: hello.callerIncarnation, handshake: hello.handshakeID)
        let transcript = try ActorProtobuf.encode(hello)
        let helloDigest = Data(SHA256.hash(data: transcript))
        if let existing = try catalog.withLock({ value -> ActorSessionGrant? in
            value.prune(at: instant)
            if let id = value.helloSessions[key], let session = value.sessions[id] {
                guard session.helloDigest == helloDigest else { throw ActorAuthenticationError.invalidRequest }
                return try grant(session, id: id, at: instant)
            }
            guard value.sessions.count < limits.maximumSessions,
                  value.serviceCounts[peer.serviceID, default: 0] < limits.maximumSessionsPerService else {
                throw ActorAuthenticationError.overloaded
            }
            return nil
        }) { return existing }
        // Cryptography never holds the catalog or replay lock. A concurrent
        // hello may win; recheck its exact transcript and both quotas below.
        let id = UUID()
        let agreement = hello.agreementKey.map { _ in Curve25519.KeyAgreement.PrivateKey() }
        let mac = try agreement.map { try ActorSessionMAC(privateKey: $0, peerKey: hello.agreementKey!,
            transcript: transcript, sessionID: id, client: peer.serviceID,
            server: trust.configuredHostServiceID(for: host.hostID)) }
        return try catalog.withLock { value in
            value.prune(at: instant)
            if let existingID = value.helloSessions[key], let existing = value.sessions[existingID] {
                guard existing.helloDigest == helloDigest else { throw ActorAuthenticationError.invalidRequest }
                return try grant(existing, id: existingID, at: instant)
            }
            guard value.sessions.count < limits.maximumSessions,
                  value.serviceCounts[peer.serviceID, default: 0] < limits.maximumSessionsPerService else {
                throw ActorAuthenticationError.overloaded
            }
            let account = peer.permissions.contains(.userRoomCalls) ? sendCapacity?.open(peer.serviceID, session: id, maximumGap: limits.replayWindow) : nil
            let session = Session(key: key, helloDigest: helloDigest, agreementKey: agreement?.publicKey.rawRepresentation, mac: mac, expires: instant + limits.sessionLifetime.duration, window: limits.replayWindow, sendAccount: account)
            value.sessions[id] = session
            value.helloSessions[key] = id
            value.serviceCounts[peer.serviceID, default: 0] += 1
            value.nextExpiry = min(value.nextExpiry ?? session.expires, session.expires)
            return try grant(session, id: id, at: instant)
        }
    }

    /// A caller signs its exact issued grant to retire that session. Closing
    /// an old session is idempotent and cannot revoke a newer incarnation.
    public func closeSession(_ packet: ActorSignedPacket) throws {
        let (grant, peer) = try trust.verify(packet, as: ActorSessionGrant.self, maximumBytes: 16_384)
        guard grant.version == ActorSessionHello.protocolVersion, grant.host == host,
              grant.serviceID == peer.serviceID else { throw ActorAuthenticationError.forbidden }
        try catalog.withLock { value in
            guard let session = value.sessions[grant.sessionID] else { return }
            guard session.key.serviceID == peer.serviceID,
                  session.key.incarnation == grant.callerIncarnation,
                  session.key.handshake == grant.handshakeID else { throw ActorAuthenticationError.forbidden }
            session.sendAccount?.retire()
            value.sessions.removeValue(forKey: grant.sessionID)
            value.helloSessions.removeValue(forKey: session.key)
            let remaining = value.serviceCounts[peer.serviceID, default: 1] - 1
            if remaining == 0 { value.serviceCounts.removeValue(forKey: peer.serviceID) }
            else { value.serviceCounts[peer.serviceID] = remaining }
            value.nextExpiry = value.sessions.values.map(\.expires).min()
        }
    }

    public func accept(_ packet: ActorSignedPacket) throws -> ActorVerifiedCall {
        let enteredAt = ContinuousClock.now
        let receivedAt = now()
        let call: ActorAuthenticatedCall
        let peer: ActorTrustedService
        let session: Session?
        if packet.signature.count == 32 {
            let id = try ActorSessionMAC.packetSessionID(packet)
            session = catalog.withLock { $0.sessions[id] }
            guard let session, session.expires > receivedAt, let mac = session.mac else {
                throw ActorAuthenticationError.sessionExpired
            }
            call = try mac.open(packet, as: ActorAuthenticatedCall.self, reply: false, maximumBytes: limits.maximumRequestBytes)
            guard call.sessionID == id else { throw ActorAuthenticationError.wrongRecipient }
            peer = try trust.configuredService(packet.signerID)
        } else {
            (call, peer) = try trust.verify(packet, as: ActorAuthenticatedCall.self, maximumBytes: limits.maximumRequestBytes)
            session = catalog.withLock { $0.sessions[call.sessionID] }
            guard session?.mac == nil else { throw ActorAuthenticationError.invalidSignature }
        }
        var verified = try acceptVerified(call, peer: peer, session: session, receivedAt: receivedAt)
        verified.authenticationEnteredAt = enteredAt
        verified.authenticationReturnedAt = .now
        return verified
    }

    func acceptLocal(_ payload: ActorLocalPayload<ActorAuthenticatedCall>,
                     capability: ActorLocalCapability, generation: UUID) throws -> ActorVerifiedCall {
        let enteredAt = ContinuousClock.now
        let receivedAt = now()
        let call = payload.body
        guard capability.issuer == localIssuer, capability.generation == generation,
              capability.host == host, capability.sessionID == call.sessionID,
              capability.serviceID == call.serviceID,
              capability.callerIncarnation == call.callerIncarnation else {
            throw ActorAuthenticationError.wrongRecipient
        }
        guard payload.byteCount > 0, payload.byteCount <= limits.maximumRequestBytes else {
            throw ActorAuthenticationError.oversized
        }
        let session = catalog.withLock { $0.sessions[call.sessionID] }
        var verified = try acceptVerified(call, peer: capability.peer, session: session, receivedAt: receivedAt)
        verified.authenticationEnteredAt = enteredAt
        verified.authenticationReturnedAt = .now
        return verified
    }

    private func acceptVerified(_ call: ActorAuthenticatedCall, peer: ActorTrustedService, session: Session?,
                                receivedAt: ContinuousClock.Instant) throws -> ActorVerifiedCall {
        guard call.version == ActorSessionHello.protocolVersion else { throw ActorAuthenticationError.unsupportedVersion }
        guard call.serviceID == peer.serviceID else { throw ActorAuthenticationError.forbidden }
        guard call.recipient == host else { throw ActorAuthenticationError.wrongRecipient }
        guard let session, session.expires > receivedAt,
              session.key.serviceID == peer.serviceID,
              session.key.incarnation == call.callerIncarnation
        else { throw ActorAuthenticationError.sessionExpired }
        try authorize(call, peer: peer)
        try session.accept(sequence: call.sequence, attemptID: call.attemptID)
        return ActorVerifiedCall(call: call, deadline: receivedAt + call.remainingBudget.duration, sendAccount: session.sendAccount, sessionMAC: session.mac)
    }

    public func sessionCount() -> Int {
        let instant = now()
        return catalog.withLock { value in value.prune(at: instant); return value.sessions.count }
    }

    private func authorize(_ call: ActorAuthenticatedCall, peer: ActorTrustedService) throws {
        switch call.request {
        case .forwardPair(let pair):
            guard call.principal == .service, peer.permissions.contains(.roomCoordination) else {
                throw ActorAuthenticationError.forbidden
            }
            guard pair.actorUserID.uuidValue != nil, pair.operationID.uuidValue != nil,
                  pair.source.roomID.uuidValue != nil, pair.source.messageID.uuidValue != nil,
                  pair.targetRoomID.uuidValue != nil else { throw ActorAuthenticationError.invalidRequest }
        case .mutatePolicy, .policyPressure:
            guard call.principal == .service, peer.permissions.contains(.policyMutation) else {
                throw ActorAuthenticationError.forbidden
            }
        case .updatePolicySnapshot(let request):
            guard call.principal == .service, peer.permissions.contains(.policyMutation),
                  peer.hostedIDs.contains(request.session.source.hostID),
                  request.session.recipient == call.recipient else { throw ActorAuthenticationError.forbidden }
        case .releasePolicyInterests(let request):
            guard call.principal == .service, peer.permissions.contains(.policyRegistration),
                  peer.hostedIDs.contains(request.subscriber.hostID), request.source == call.recipient else {
                throw ActorAuthenticationError.forbidden
            }
        case .policySnapshots(let request):
            guard call.principal == .service, peer.permissions.contains(.policyRegistration),
                  peer.hostedIDs.contains(request.subscriber.hostID) else { throw ActorAuthenticationError.forbidden }
        case .sendWindow:
            guard call.principal == .service, peer.permissions.contains(.userRoomCalls),
                  call.sendClaim == nil else { throw ActorAuthenticationError.forbidden }
        case .messageBatch(let items):
            guard call.principal == .service, peer.permissions.contains(.userRoomCalls) else {
                throw ActorAuthenticationError.forbidden
            }
            guard (1...RoomMessageBatchItem.maximumCount).contains(items.count),
                  Set(items.compactMap { $0.operation.command.roomID.uuidValue }).count == items.count,
                  items.allSatisfy({ item in
                      let command = item.operation.command
                      return command.roomID.uuidValue != nil && (try? item.operation.identity.accountID) == command.senderUserID
                          && command.senderUserID.uuidValue != nil && command.clientMessageID.uuidValue != nil
                          && RoomMessageBatchItem.allows(item.operation)
                  }) else { throw ActorAuthenticationError.invalidRequest }
        case .recoveryBatch(let items):
            guard call.principal == .service, peer.permissions.contains(.userRoomCalls),
                  peer.permissions.contains(.roomCoordination) else { throw ActorAuthenticationError.forbidden }
            guard !items.isEmpty, items.count <= 100 else { throw ActorAuthenticationError.invalidRequest }
            guard Set(items.map { [$0.roomID.rawValue, $0.actorUserID.rawValue] }).count == items.count,
                  items.allSatisfy({ $0.kind == .state && $0.roomID.uuidValue != nil && $0.actorUserID.uuidValue != nil }) else {
                throw ActorAuthenticationError.invalidRequest
            }
        case .roomCommand(let request):
            guard request.roomID.uuidValue != nil else { throw ActorAuthenticationError.invalidRequest }
            switch request {
            case .mediaAuthorization(.profileVisibilityCohort(let cohort)):
                guard call.principal == .service, peer.permissions.contains(.userRoomCalls),
                      peer.permissions.contains(.roomCoordination) else { throw ActorAuthenticationError.forbidden }
                guard cohort.validatedTargetCount != nil else { throw ActorAuthenticationError.invalidRequest }
            case .roomSubscription(let command):
                guard call.principal == .user(command.actorUserID),
                      peer.permissions.contains(.userRoomCalls), peer.permissions.contains(.realtimeReceive),
                      command.gatewayDescriptor.identity.serviceID == peer.serviceID.rawValue,
                      command.gatewayDescriptor.identity.incarnationID == call.callerIncarnation,
                      peer.gatewayNodeIDs.contains(command.gatewayDescriptor.identity.nodeID)
                        || peer.serviceID.rawValue == command.gatewayDescriptor.identity.nodeID else {
                    throw ActorAuthenticationError.forbidden
                }
                let fence: RoomSubscriptionFence?
                switch command {
                case .subscribe: fence = nil
                case .activate(let value): fence = value.fence
                case .reset(let value): fence = value.expectedFence
                case .unsubscribe(let value): fence = value.expectedFence
                }
                if let fence, fence.activation.host != host || fence.roomID != command.roomID {
                    throw ActorAuthenticationError.wrongRecipient
                }
                do { try command.validate() }
                catch { throw ActorAuthenticationError.invalidRequest }
            case .administration(.trustedSafety):
                guard call.principal == .service, peer.permissions.contains(.trustedSafety) else { throw ActorAuthenticationError.forbidden }
            case .forward(.sameOwnerPair):
                throw ActorAuthenticationError.forbidden
            case .forward:
                guard call.principal == .service, peer.permissions.contains(.roomCoordination) else { throw ActorAuthenticationError.forbidden }
            case .maintenance:
                guard call.principal == .service, peer.permissions.contains(.roomMaintenance) else { throw ActorAuthenticationError.forbidden }
            case .specialAccountAudit:
                guard call.principal == .service, peer.permissions.contains(.specialAccountAudit) else { throw ActorAuthenticationError.forbidden }
            case .invitationQuery(.preflightCreation), .invitationQuery(.reservedObservation), .invitationQuery(.reservedSubmissionResponse):
                guard call.principal == .service, peer.permissions.contains(.roomCoordination) else { throw ActorAuthenticationError.forbidden }
            default:
                guard let user = request.actorUserID, call.principal == .user(user),
                      peer.permissions.contains(.userRoomCalls) else { throw ActorAuthenticationError.forbidden }
            }

        }
    }

    private func grant(_ session: Session, id: UUID, at instant: ContinuousClock.Instant) throws -> ActorSessionGrant {
        let components = instant.duration(to: session.expires).components
        let milliseconds = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        guard milliseconds > 0 else { throw ActorAuthenticationError.sessionExpired }
        return .init(version: ActorSessionHello.protocolVersion, host: host,
                     serviceID: session.key.serviceID, callerIncarnation: session.key.incarnation,
                     handshakeID: session.key.handshake, sessionID: id,
                     remainingLifetime: try .init(milliseconds), agreementKey: session.agreementKey)
    }

    private struct HelloKey: Hashable, Sendable {
        let serviceID: ActorServiceID
        let incarnation: UUID
        let handshake: UUID
    }

    private final class Session: Sendable {
        let sendAccount: CoreSendAccount?
        let key: HelloKey
        let helloDigest: Data
        let expires: ContinuousClock.Instant
        let agreementKey: Data?
        let mac: ActorSessionMAC?
        private struct Replay: Sendable {
            var highest: UInt64 = 0
            var slots: [(sequence: UInt64, attemptID: UUID)?]
            var attempts: [UUID: UInt64] = [:]
        }
        private let replay: Mutex<Replay>

        init(key: HelloKey, helloDigest: Data, agreementKey: Data?, mac: ActorSessionMAC?, expires: ContinuousClock.Instant, window: Int, sendAccount: CoreSendAccount?) {
            self.sendAccount = sendAccount
            self.key = key
            self.helloDigest = helloDigest
            self.agreementKey = agreementKey; self.mac = mac
            self.expires = expires
            replay = Mutex(Replay(slots: Array(repeating: nil, count: window)))
        }

        func accept(sequence: UInt64, attemptID: UUID) throws {
            try replay.withLock { value in
                let window = UInt64(value.slots.count)
                let lowerBound = value.highest >= window ? value.highest - window + 1 : 1
                guard sequence > 0, sequence >= lowerBound else { throw ActorAuthenticationError.replay }
                if let previous = value.attempts[attemptID], previous >= lowerBound { throw ActorAuthenticationError.replay }
                let index = Int(sequence % window)
                if value.slots[index]?.sequence == sequence { throw ActorAuthenticationError.replay }
                if let old = value.slots[index], value.attempts[old.attemptID] == old.sequence {
                    value.attempts.removeValue(forKey: old.attemptID)
                }
                value.highest = max(value.highest, sequence)
                value.slots[index] = (sequence, attemptID)
                value.attempts[attemptID] = sequence
            }
        }
    }
}
