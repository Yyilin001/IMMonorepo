import IMServerContracts
import Crypto
import Foundation
import IMActorCluster
import IMActorContracts
import IMServer
import IMServerInfrastructure
import NIOSSL

public enum RoomActorApplicationConfigurationError: Error, Equatable, Sendable {
    case missingConfiguration
    case invalidConfiguration
}

/// 进程本地身份和明确的部署信任映射。
/// 发现结果不得扩展已配置的服务、Host 或数据库分片集合。
public struct RoomActorApplicationConfiguration: Sendable {
    private var configurationPath: String?
    public var isSingleCoreIngress: Bool { hostIdentity == nil }

    public var fixedRealtimeOwnerNodeID: String? {
        guard discovery.peers.count == 1, let core = discovery.peers.first else { return nil }
        return realtimePeers.first {
            $0.serviceID == core.serviceID.rawValue && $0.address == core.address && $0.port == core.port
        }?.nodeID
    }
    public let allowedRealtimeOwnerNodeIDs: Set<String>
    public let peerHostByShardID: [String: ActorHostID]
    public let name: String
    public let address: String
    public let port: Int
    public let maximumSendWindowRequests: Int?
    public let maximumSendWindowBytes: Int?
    public let threadPoolSize: Int
    public let hostIdentity: ActorHostIdentity?
    public let signer: ActorSigningIdentity
    public let trust: ActorTrustStore
    public let tls: TLSConfiguration
    public let discovery: RoomDiscoveryConfiguration
    public let allowedShards: Set<String>
    public let serviceShardAccess: [ActorServiceID: Set<String>]
    public let realtimePeers: [RealtimeShardDiscoveryPeer]
    public let realtimeServiceOwnerAccess: [ActorServiceID: Set<String>]
    public let runtime: RoomRuntimeConfiguration
    public let authentication: ActorAuthenticationLimits
    public let policyPlacement: PolicyOwnerPlacementConfiguration?

    /// 必需的 JSON 文件引用 PEM 文件及包含 32 字节原始数据的签名密钥文件。
    /// 密钥材料和部署文档均不得写入日志。
    /// Host 的收集窗口覆盖配置的发送和回执延迟；
    /// 各批处理器仍使用自身较短或自适应的延迟。
    /// 角色为 nil 时，Gateway 根据已验证的部署文档选择 Host 或调用方模式；
    /// 仅作为调用方的应用传入 false。
    public init(environment: any RuntimeEnvironment, hostsRooms: Bool?,
                configuredShardIDs: Set<String>, batchWaitMilliseconds: Int64 = 2) throws {
        guard let path = environment.value(for: "IM_ROOM_ACTOR_CONFIGURATION_FILE"),
              !path.isEmpty else { throw RoomActorApplicationConfigurationError.missingConfiguration }
        let idleTimeoutMilliseconds: Int64
        if let raw = environment.value(for: "IM_ROOM_IDLE_TIMEOUT_MS")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            guard let parsed = Int64(raw), (1_000...3_600_000).contains(parsed) else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            idleTimeoutMilliseconds = parsed
        } else {
            idleTimeoutMilliseconds = 300_000
        }
        let idleEvictSubscribedAfterMilliseconds: Int64?
        if let raw = environment.value(for: "IM_ROOM_IDLE_EVICT_SUBSCRIBED_AFTER_MS")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            guard let parsed = Int64(raw), parsed == 0 || (1_000...86_400_000).contains(parsed) else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            idleEvictSubscribedAfterMilliseconds = parsed > 0 ? parsed : nil
        } else {
            idleEvictSubscribedAfterMilliseconds = nil
        }
        let bytes = try Self.readFile(path, maximumBytes: 1_048_576)
        try self.init(document: ServerJSON.decode(Document.self, from: bytes),
                      hostsRooms: hostsRooms, configuredShardIDs: configuredShardIDs,
                      batchWaitMilliseconds: batchWaitMilliseconds,
                      idleTimeoutMilliseconds: idleTimeoutMilliseconds,
                      idleEvictSubscribedAfterMilliseconds: idleEvictSubscribedAfterMilliseconds,
                      discoveryPeersPath: environment.value(for: "IM_CLUSTER_DISCOVERY_PEERS_FILE"))
        configurationPath = path
    }

    /// Only the explicitly provisioned ingress roster is reloadable. Room authority,
    /// signing identity, partition ownership and storage stay bound to startup.
    package func reloadGatewayRoster(on transport: RealtimeShardTransportHandle,
                                     previous: Data?) async throws -> Data? {
        guard let path = configurationPath, !discovery.peers.isEmpty,
              !allowedRealtimeOwnerNodeIDs.isEmpty else { return previous }
        let bytes = try Self.readFile(path, maximumBytes: 1_048_576)
        guard bytes != previous else { return previous }
        let doc = try ServerJSON.decode(Document.self, from: bytes)
        guard doc.singleCore == true, doc.serviceID == signer.serviceID.rawValue,
              doc.peers.count == discovery.peers.count,
              doc.realtimePeers.count <= 64, doc.services.count <= 256,
              Set(doc.services.map(\.id)).count == doc.services.count else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        let expectedPeers = Dictionary(uniqueKeysWithValues: discovery.peers.map { ($0.hostID.uuidValue, $0) })
        var scope = Set<String>()
        for docPeer in doc.peers {
            guard let existing = expectedPeers[docPeer.hostID],
                  docPeer.serviceID == existing.serviceID.rawValue,
                  docPeer.address == existing.address,
                  docPeer.port == existing.port,
                  Set(docPeer.shardIDs) == existing.accessibleShardIDs,
                  let peerScope = realtimeServiceOwnerAccess[existing.serviceID] else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            scope.formUnion(peerScope)
        }
        let services = Dictionary(uniqueKeysWithValues: doc.services.map { ($0.id, $0) })
        var peers: [RealtimeShardDiscoveryPeer] = []
        var gateways: [ActorTrustedService] = []
        for peer in doc.realtimePeers {
            guard Self.isDNSName(peer.address), (1...65535).contains(peer.port),
                  peer.nodeID == peer.serviceID, let service = services[peer.serviceID] else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            peers.append(.init(nodeID: peer.nodeID, serviceID: peer.serviceID, address: peer.address, port: peer.port))
            if allowedRealtimeOwnerNodeIDs.contains(peer.nodeID) { continue }
            guard service.hostIDs.isEmpty, service.gatewayNodeIDs == [peer.nodeID],
                  let key = Data(base64Encoded: service.publicKeyBase64) else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            let buckets = service.userBucketIDs ?? []
            var sources = Set(service.shardIDs).union(buckets.map { "user:" + $0 })
            if !buckets.isEmpty { sources.insert("control") }
            guard sources.isSubset(of: scope) else { throw RoomActorApplicationConfigurationError.invalidConfiguration }
            gateways.append(try .init(serviceID: ActorServiceID(peer.serviceID), publicKey: key,
                permissions: Set(service.permissions), gatewayNodeIDs: [peer.nodeID], sourceIDs: sources))
        }
        guard allowedRealtimeOwnerNodeIDs.isSubset(of: Set(peers.map(\.nodeID))) else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        try await transport.extendFixedGateways(peers: peers, gateways: gateways)
        return bytes
    }

    init(document: Document, hostsRooms: Bool?, configuredShardIDs: Set<String>,
         batchWaitMilliseconds: Int64 = 2,
         idleTimeoutMilliseconds: Int64 = 300_000,
         idleEvictSubscribedAfterMilliseconds: Int64? = nil,
         discoveryPeersPath: String? = nil) throws {
        let cpu = max(1, GatewayRuntimeConfiguration.effectiveCPUCount)
        let rpcThreads = document.threadPoolSize ?? min(8, (cpu + 1) / 2)
        guard !document.name.isEmpty, document.name.utf8.count <= 128,
              Self.isDNSName(document.address),
              (1...65_535).contains(document.port), (1...64).contains(rpcThreads),
              document.singleCore == true, document.placementControl == nil,
              (1...64).contains(configuredShardIDs.count),
              configuredShardIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }),
              (1...256).contains(document.services.count),
              (1...64).contains(document.peers.count),
              (hostsRooms == nil || hostsRooms == (document.hostID != nil)), (1...25).contains(batchWaitMilliseconds) else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        let signingID = try ActorServiceID(document.serviceID)
        let key = try Self.readFile(document.signingKeyPath, maximumBytes: 32)
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: key)
        var trusted: [ActorTrustedService] = []
        var access: [ActorServiceID: Set<String>] = [:]
        var keys: [ActorServiceID: Data] = [:]
        var pinnedHosts: [ActorHostID: ActorServiceID] = [:]
        for service in document.services {
            let id = try ActorServiceID(service.id)
            guard keys[id] == nil, let publicKey = Data(base64Encoded: service.publicKeyBase64),
                  publicKey.count == 32, service.hostIDs.count <= 256,
                  service.shardIDs.count <= 256, (service.gatewayNodeIDs ?? []).count <= 64,
                  (service.gatewayNodeIDs ?? []).allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }),
                  Set(service.gatewayNodeIDs ?? []).count == (service.gatewayNodeIDs ?? []).count else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            let shards = Set(service.shardIDs)
            let isAdmissionAuthority = service.id == document.trustAdmissionAuthorityServiceID
            guard (!shards.isEmpty || isAdmissionAuthority), shards.count == service.shardIDs.count,
                  shards.isSubset(of: configuredShardIDs) else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            let hosts = Set(service.hostIDs.map { ActorHostID(uuid: $0) })
            guard hosts.count == service.hostIDs.count else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            for host in hosts {
                guard pinnedHosts.updateValue(id, forKey: host) == nil else {
                    throw RoomActorApplicationConfigurationError.invalidConfiguration
                }
            }
            let buckets = service.userBucketIDs ?? []
            guard buckets.count <= 256, Set(buckets).count == buckets.count,
                  buckets.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 && !$0.contains(":") }) else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            var realtimeSources = shards.union(buckets.map { "user:" + $0 })
            // Gateway publishers also consume the configured authentication
            // control database. Its logical alias is fixed and bound locally
            // to a persistent DB identity, never to a publisher-supplied URL.
            if !buckets.isEmpty, !(service.gatewayNodeIDs ?? []).isEmpty,
               service.permissions.contains(.realtimePublish) { realtimeSources.insert("control") }
            trusted.append(try .init(serviceID: id, publicKey: publicKey,
                permissions: Set(service.permissions), hostedIDs: hosts,
                gatewayNodeIDs: Set(service.gatewayNodeIDs ?? []), sourceIDs: realtimeSources))
            access[id] = realtimeSources
            keys[id] = publicKey
        }
        guard keys[signingID] == privateKey.publicKey.rawRepresentation else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        let processIncarnation = UUID()
        let identity = document.hostID.map { ActorHostIdentity(hostID: .init(uuid: $0), incarnationID: processIncarnation) }
        if let identity, pinnedHosts[identity.hostID] != signingID {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        var peers: [RoomDiscoveryPeer] = []
        var seenHosts = Set<ActorHostID>()
        var seenPeerEndpoints = Set<String>()
        var peerHostByShard: [String: ActorHostID] = [:]
        for peer in document.peers {
            let host = ActorHostID(uuid: peer.hostID)
            let service = try ActorServiceID(peer.serviceID)
            let shards = Set(peer.shardIDs)
            let endpointKey = "\(peer.address.lowercased()):\(peer.port)"
            guard Self.isDNSName(peer.address),
                  seenHosts.insert(host).inserted,
                  seenPeerEndpoints.insert(endpointKey).inserted,
                  pinnedHosts[host] == service,
                  !shards.isEmpty, shards.count == peer.shardIDs.count,
                  shards.isSubset(of: configuredShardIDs) else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            for shard in shards {
                guard peerHostByShard.updateValue(host, forKey: shard) == nil else {
                    throw RoomActorApplicationConfigurationError.invalidConfiguration
                }
            }
            peers.append(try .init(hostID: host, serviceID: service, address: peer.address,
                port: peer.port, accessibleShardIDs: shards, maximumRooms: peer.maximumRooms))
        }
        guard Set(peerHostByShard.keys) == configuredShardIDs else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        self.peerHostByShardID = peerHostByShard

        let allowed: Set<String>
        let roomCapacity: Int
        if let identity {
            guard let own = document.peers.first(where: { $0.hostID == identity.hostID.uuidValue }),
                  own.address == document.address, own.port == document.port else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            allowed = Set(own.shardIDs)
            roomCapacity = own.maximumRooms
        } else {
            allowed = []
            roomCapacity = 10_000 // Callers do not instantiate a room Host.
        }
        // Cold work is bounded independently of network sessions. Preserve the
        // measured upper bounds on larger machines, and reduce pressure under a CPU quota.
        let coldCPU = min(8, cpu)
        let runtime = try RoomRuntimeConfiguration(maximumActiveRooms: roomCapacity,
            maximumConcurrentRestores: min(roomCapacity, 4 * coldCPU),
            maximumConcurrentResolutions: 16 * coldCPU, batchWaitMilliseconds: batchWaitMilliseconds,
            idleTimeoutMilliseconds: idleTimeoutMilliseconds,
            idleEvictSubscribedAfterMilliseconds: idleEvictSubscribedAfterMilliseconds)

        guard let placement = document.policyPlacement else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        let endpoints = Set(placement.owners.map(\.endpoint))
        guard let caller = document.services.first(where: { $0.id == document.serviceID }),
              caller.permissions.contains(.policyMutation), endpoints.isSubset(of: Set(caller.shardIDs)) else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        if identity != nil, !caller.permissions.contains(.policyRegistration) {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        let validPeerHostUUIDs = Set(peers.compactMap { $0.hostID.uuidValue })
        for owner in placement.owners {
            guard validPeerHostUUIDs.contains(owner.hostID),
                  let peer = document.peers.first(where: { $0.hostID == owner.hostID }),
                  peer.shardIDs.contains(owner.endpoint),
                  let service = document.services.first(where: { $0.id == peer.serviceID }),
                  Set([ActorServicePermission.policyMutation, .policyRegistration]).isSubset(of: Set(service.permissions)),
                  Set(peer.shardIDs).isSubset(of: Set(service.shardIDs)),
                  endpoints.isSubset(of: Set(service.shardIDs)) else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
        }
        _ = try PolicyOwnerPlacement(placement)
        self.policyPlacement = placement

        let chain = try NIOSSLCertificate.fromPEMFile(document.certificatePath)
        guard !chain.isEmpty else { throw RoomActorApplicationConfigurationError.invalidConfiguration }
        var tls = TLSConfiguration.makeServerConfiguration(certificateChain: chain.map { .certificate($0) },
            privateKey: .privateKey(try NIOSSLPrivateKey(file: document.privateKeyPath, format: .pem)))
        tls.minimumTLSVersion = .tlsv13
        tls.maximumTLSVersion = .tlsv13
        tls.certificateVerification = .fullVerification
        tls.trustRoots = .certificates(try NIOSSLCertificate.fromPEMFile(document.trustRootPath))
        self.name = document.name; self.address = document.address; self.port = document.port
        guard document.maximumSendWindowRequests.map({ (1...1_000_000).contains($0) }) ?? true,
              document.maximumSendWindowBytes.map({ $0 > 0 && $0 <= 1 << 40 }) ?? true else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        self.maximumSendWindowRequests = document.maximumSendWindowRequests
        self.maximumSendWindowBytes = document.maximumSendWindowBytes
        self.threadPoolSize = rpcThreads; self.hostIdentity = identity
        self.signer = try .init(serviceID: signingID, privateKey: key)
        guard document.serviceMembershipShard == nil, document.trustAdmissionDirectory == nil,
              document.trustAdmissionAuthorityServiceID == nil else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        self.trust = try .init(services: trusted)
        self.tls = tls
        self.discovery = try .init(peers: peers,
            peerProvider: Self.discoveryPeerProvider(path: discoveryPeersPath, excluding: identity?.hostID))
        self.allowedShards = allowed
        guard !document.realtimePeers.isEmpty, document.realtimePeers.count <= 64,
              Set(document.realtimePeers.map(\.nodeID)).count == document.realtimePeers.count,
              Set(document.realtimePeers.map { "\($0.address):\($0.port)" }).count == document.realtimePeers.count else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        var realtimePeers: [RealtimeShardDiscoveryPeer] = []
        for peer in document.realtimePeers {
            guard Self.isDNSName(peer.address), (1...65_535).contains(peer.port),
                  let service = document.services.first(where: { $0.id == peer.serviceID }),
                  (service.gatewayNodeIDs ?? []).contains(peer.nodeID),
                  service.permissions.contains(.realtimeReceive), service.permissions.contains(.realtimePublish) else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            realtimePeers.append(.init(nodeID: peer.nodeID, serviceID: peer.serviceID, address: peer.address, port: peer.port))
        }
        // Admin can call policy without opening a realtime endpoint.
        let callerPermissions = try self.trust.configuredService(signingID).permissions
        let policyCallerOnly = identity == nil && callerPermissions == Set([.policyMutation])
        guard policyCallerOnly || realtimePeers.contains(where: { $0.serviceID == document.serviceID && $0.address == document.address && $0.port == document.port }) else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        let sortedRealtimePeers = realtimePeers.sorted { $0.nodeID < $1.nodeID }
        self.realtimePeers = sortedRealtimePeers
        var ownerNodeIDs = Set<String>()
        for core in peers {
            if let match = sortedRealtimePeers.first(where: {
                $0.serviceID == core.serviceID.rawValue && $0.address == core.address && $0.port == core.port
            }) {
                ownerNodeIDs.insert(match.nodeID)
            } else {
                ownerNodeIDs.insert(core.serviceID.rawValue)
            }
        }
        self.allowedRealtimeOwnerNodeIDs = ownerNodeIDs
        self.realtimeServiceOwnerAccess = access
        self.serviceShardAccess = identity != nil ? access.compactMapValues {
            let shared = $0.intersection(allowed)
            return shared.isEmpty ? nil : shared
        } : [:]
        self.runtime = runtime
        if let bytes = maximumSendWindowBytes, bytes < runtime.maximumRequestBytes { throw RoomActorApplicationConfigurationError.invalidConfiguration }
        self.authentication = try .init(maximumRequestBytes: runtime.maximumRequestBytes)
    }

    /// IMActorSystem 将对端地址作为 SNI 发送。NIOSSL 不接受该字段中的
    /// IP 字面量，因此在创建活动传输前予以拒绝。
    private static func isDNSName(_ address: String) -> Bool {
        guard (1...253).contains(address.utf8.count),
              address.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 45 || $0 == 46 }) else { return false }
        let labels = address.split(separator: ".", omittingEmptySubsequences: false)
        return !labels.allSatisfy { Int($0) != nil } && labels.allSatisfy {
            (1...63).contains($0.utf8.count) && $0.first != "-" && $0.last != "-"
        }
    }

    /// File formats and environment settings belong to application assembly.
    /// Discovery only receives validated peers and never decodes RPC as JSON.
    static func discoveryPeerProvider(path: String?, excluding local: ActorHostID?) -> RoomDiscoveryConfiguration.PeerProvider? {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        return {
            let bytes = try readFile(path, maximumBytes: 1_048_576)
            let peers = try ServerJSON.decode([RoomDiscoveryPeer].self, from: bytes)
            guard (1...64).contains(peers.count), Set(peers.map(\.hostID)).count == peers.count else {
                throw RoomActorApplicationConfigurationError.invalidConfiguration
            }
            return peers.filter { $0.hostID != local }
        }
    }

    private static func readFile(_ path: String, maximumBytes: Int) throws -> Data {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard let size = attributes[.size] as? NSNumber, size.intValue > 0,
              size.intValue <= maximumBytes else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        guard !bytes.isEmpty, bytes.count <= maximumBytes else {
            throw RoomActorApplicationConfigurationError.invalidConfiguration
        }
        return bytes
    }

    struct Document: Decodable, Sendable {
        struct RetiredPlacementControl: Decodable, Sendable {}
        let placementControl: RetiredPlacementControl?
        let name: String
        let address: String
        let port: Int
        var maximumSendWindowRequests: Int? = nil
        var maximumSendWindowBytes: Int? = nil
        let threadPoolSize: Int?
        let serviceID: String
        let hostID: UUID?
        let signingKeyPath: String
        let certificatePath: String
        let privateKeyPath: String
        let trustRootPath: String
        let trustAdmissionAuthorityServiceID: String?
        var trustAdmissionDirectory: String? = nil
        var serviceMembershipShard: String? = nil
        let services: [Service]
        let peers: [Peer]
        let realtimePeers: [RealtimePeer]
        var policyPlacement: PolicyOwnerPlacementConfiguration? = nil
        var singleCore: Bool? = nil
        struct RealtimePeer: Decodable, Sendable {
            let nodeID: String
            let serviceID: String
            let address: String
            let port: Int
        }
        struct Service: Decodable, Sendable {
            let id: String
            let publicKeyBase64: String
            let permissions: [ActorServicePermission]
            let hostIDs: [UUID]
            let gatewayNodeIDs: [String]?
            let userBucketIDs: [String]?
            let shardIDs: [String]
        }
        struct Peer: Decodable, Sendable {
            let hostID: UUID
            let serviceID: String
            let address: String
            let port: Int
            let shardIDs: [String]
            let maximumRooms: Int
        }
    }
}
