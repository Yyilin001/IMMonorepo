import Foundation

/// Exact local capacity rejection before a shard publication is dispatched.
/// Authentication, shutdown and unknown remote outcomes never use this error.
public enum RealtimeLocalAdmissionBackpressure: Error, Equatable, Sendable {
    case globalRPCs, peerRPCs
}

public struct RealtimeTopicKey: Hashable, Codable, Sendable {
    public let kind: RealtimeTopicKind
    public let id: String
    public init(kind: RealtimeTopicKind, id: String) {
        self.kind = kind
        // PostgreSQL UUID::text is the persistent topic/partition spelling.
        // Opaque identifiers retain their original case and identity.
        self.id = UUID(uuidString: id)?.uuidString.lowercased() ?? id
    }
    private enum CodingKeys: String, CodingKey { case kind, id }
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(kind: try container.decode(RealtimeTopicKind.self, forKey: .kind),
            id: try container.decode(String.self, forKey: .id))
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind); try container.encode(id, forKey: .id)
    }
    public init(_ topic: RealtimeTopic) { self.init(kind: topic.kind, id: topic.id) }
    public func partitionID(partitionCount: Int = 256) -> Int {
        precondition(partitionCount > 0 && partitionCount <= 256)
        var bytes: [UInt8] = [1]
        for value in [kind.rawValue, id] {
            let encoded = Array(value.utf8)
            let length = UInt32(encoded.count)
            bytes += [UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16),
                      UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)]
            bytes += encoded
        }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in bytes { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return Int(hash % UInt64(partitionCount))
    }
}
public struct RealtimeShardToken: Hashable, Codable, Sendable {
    public let partitionID: Int
    public let host: GatewayRealtimeIdentity
    public let epoch: Int64
    public let leaseToken: UUID
    public init(partitionID: Int, host: GatewayRealtimeIdentity, epoch: Int64, leaseToken: UUID) {
        self.partitionID = partitionID; self.host = host; self.epoch = epoch; self.leaseToken = leaseToken
    }
}
public struct RealtimeShardLeaseAdvertisement: Codable, Sendable {
    public let token: RealtimeShardToken
    public let remainingLeaseMilliseconds: Int64
    public init(token: RealtimeShardToken, remainingLeaseMilliseconds: Int64) {
        self.token = token; self.remainingLeaseMilliseconds = remainingLeaseMilliseconds
    }
}
public struct RealtimeShardDescriptor: Hashable, Codable, Sendable {
    public let token: RealtimeShardToken
    public let endpointReference: Data
    public let address: String
    public let port: Int
    public let remainingLeaseMilliseconds: Int64
    public init(token: RealtimeShardToken, endpointReference: Data, address: String, port: Int,
                remainingLeaseMilliseconds: Int64) {
        self.token = token; self.endpointReference = endpointReference; self.address = address; self.port = port
        self.remainingLeaseMilliseconds = remainingLeaseMilliseconds
    }
    public var endpoint: GatewayRealtimeDescriptor {
        .init(identity: token.host, endpointReference: endpointReference, address: address, port: port)
    }
    public func validate() throws {
        try endpoint.validate()
        guard (0..<256).contains(token.partitionID), token.epoch > 0,
              (1...300_000).contains(remainingLeaseMilliseconds) else {
            throw ActorContractError.invalidConfiguration("realtime shard descriptor")
        }
    }
}
public struct RealtimeShardSession: Hashable, Codable, Sendable {
    public let gateway: GatewayRealtimeDescriptor
    public let sessionID: UUID
    public let sessionGeneration: Int64
    public init(gateway: GatewayRealtimeDescriptor, sessionID: UUID, sessionGeneration: Int64) {
        self.gateway = gateway; self.sessionID = sessionID; self.sessionGeneration = sessionGeneration
    }
}
public struct RealtimeShardInterest: Hashable, Codable, Sendable {
    public let key: RealtimeTopicKey
    public let interestGeneration: Int64
    public init(key: RealtimeTopicKey, interestGeneration: Int64) { self.key = key; self.interestGeneration = interestGeneration }
}
public enum RealtimeShardInterestChange: Equatable, Codable, Sendable {
    case upsert(RealtimeShardInterest)
    case remove(key: RealtimeTopicKey, generation: Int64)
}
public enum RealtimeShardMutation: Equatable, Codable, Sendable {
    case delta([RealtimeShardInterestChange])
    case snapshotChunk(snapshotID: UUID, index: Int, total: Int, digest: Data, interests: [RealtimeShardInterest])
    /// Heartbeat uses baseRevision=nextRevision=0 and never mutates subscription revision.
    case renew
    case close
}
public struct RealtimeShardControlRequest: Equatable, Codable, Sendable {
    public let token: RealtimeShardToken
    public let session: RealtimeShardSession
    public let baseRevision: Int64
    public let nextRevision: Int64
    public let mutation: RealtimeShardMutation
    public let payloadFingerprint: Data
    public init(token: RealtimeShardToken, session: RealtimeShardSession, baseRevision: Int64,
                nextRevision: Int64, mutation: RealtimeShardMutation, payloadFingerprint: Data) {
        self.token = token; self.session = session; self.baseRevision = baseRevision; self.nextRevision = nextRevision
        self.mutation = mutation; self.payloadFingerprint = payloadFingerprint
    }
}
public struct RealtimeShardControlReply: Equatable, Codable, Sendable {
    public enum Status: String, Codable, Sendable { case applied, requiresSnapshot, notInstalled, retiredEpoch, retiredIncarnation, overloaded }
    public let appliedRevision: Int64
    public let remainingSessionMilliseconds: Int64
    public let status: Status
    public init(appliedRevision: Int64, remainingSessionMilliseconds: Int64, status: Status) {
        self.appliedRevision = appliedRevision; self.remainingSessionMilliseconds = remainingSessionMilliseconds; self.status = status
    }
}
public struct RealtimeShardPublishRequest: Equatable, Codable, Sendable {
    public let token: RealtimeShardToken
    public let topic: RealtimeTopic
    public let payload: RealtimePayload
    public init(token: RealtimeShardToken, topic: RealtimeTopic, payload: RealtimePayload) {
        self.token = token; self.topic = topic; self.payload = payload
    }
}
public enum RealtimeShardPublishReply: String, Codable, Equatable, Sendable {
    case noSubscribers, accepted, acceptedAsWatermark, notInstalled, retiredEpoch, retiredIncarnation, overloaded
}

public protocol RealtimeShardTransport: Sendable {
    func resolve(partitionID: Int) async throws -> RealtimeShardDescriptor
    func control(_ descriptor: RealtimeShardDescriptor, request: RealtimeShardControlRequest) async throws -> RealtimeShardControlReply
    func publish(_ descriptor: RealtimeShardDescriptor, request: RealtimeShardPublishRequest) async throws -> RealtimeShardPublishReply
    func invalidate(_ descriptor: RealtimeShardDescriptor) async
}
public protocol RealtimeShardServing: Sendable {
    func control(_ request: RealtimeShardControlRequest) async throws -> RealtimeShardControlReply
    func publish(_ request: RealtimeShardPublishRequest) async throws -> RealtimeShardPublishReply
}
public struct RealtimeShardDiscoveryPeer: Codable, Hashable, Sendable {
    public let nodeID: String
    public let serviceID: String
    public let address: String
    public let port: Int
    public init(nodeID: String, serviceID: String, address: String, port: Int) {
        self.nodeID = nodeID; self.serviceID = serviceID; self.address = address; self.port = port
    }
}

/// Fixed counters only: no node, topic, token or SQL labels. Control waits in
/// one bounded sender queue; active calls include their shared handshake wait.
public enum RealtimeRPCAdmissionLane: String, CaseIterable, Sendable { case control, publish }
public enum RealtimeRPCAdmissionRejection: String, CaseIterable, Sendable { case stopped, global, peer, queueFull, queueTimeout }

public struct RealtimeShardTransportMetricsSnapshot: Sendable {
    public let cacheHits: UInt64
    public let cacheMisses: UInt64
    public let cacheInvalidations: UInt64
    /// Actual Directory invocations, classified by the shared pass creator.
    public let backgroundDirectoryLookups: UInt64
    public let foregroundDirectoryLookups: UInt64
    public let discoveryPasses: UInt64
    public let discoveryActive: Int
    public let cachedPartitions: Int
    public let reachableNodes: Int
    public let controlStarted: UInt64
    public let controlSettled: UInt64
    public let controlActive: Int
    public let controlQueued: Int
    public let controlQueueSeconds: Double
    public let controlQueueSettled: UInt64
    public let publishStarted: UInt64
    public let publishSettled: UInt64
    public let publishActive: Int
    public let capacityRejections: [RealtimeRPCAdmissionLane: [RealtimeRPCAdmissionRejection: UInt64]]
    public let rpcRejected: UInt64
    public let pendingHandshakes: Int
    public init(cacheHits: UInt64, cacheMisses: UInt64, cacheInvalidations: UInt64,
                discoveryPasses: UInt64, discoveryActive: Int, cachedPartitions: Int, reachableNodes: Int,
                controlStarted: UInt64, controlSettled: UInt64, controlActive: Int,
                publishStarted: UInt64, publishSettled: UInt64, publishActive: Int,
                rpcRejected: UInt64, pendingHandshakes: Int,
                capacityRejections: [RealtimeRPCAdmissionLane: [RealtimeRPCAdmissionRejection: UInt64]] = [:],
                backgroundDirectoryLookups: UInt64 = 0, foregroundDirectoryLookups: UInt64 = 0,
                controlQueued: Int = 0, controlQueueSeconds: Double = 0, controlQueueSettled: UInt64 = 0) {
        self.cacheHits = cacheHits; self.cacheMisses = cacheMisses; self.cacheInvalidations = cacheInvalidations
        self.backgroundDirectoryLookups = backgroundDirectoryLookups; self.foregroundDirectoryLookups = foregroundDirectoryLookups
        self.discoveryPasses = discoveryPasses; self.discoveryActive = discoveryActive
        self.cachedPartitions = cachedPartitions; self.reachableNodes = reachableNodes
        self.controlStarted = controlStarted; self.controlSettled = controlSettled; self.controlActive = controlActive
        self.controlQueued = controlQueued; self.controlQueueSeconds = controlQueueSeconds; self.controlQueueSettled = controlQueueSettled
        self.publishStarted = publishStarted; self.publishSettled = publishSettled; self.publishActive = publishActive
        self.capacityRejections = capacityRejections
        self.rpcRejected = rpcRejected; self.pendingHandshakes = pendingHandshakes
    }
}
