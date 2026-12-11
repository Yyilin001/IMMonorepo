import IMActorSystem
import Foundation
import IMActorContracts
import IMActorRuntime
import NIOSSL

extension IMActorSystemSettings {
    /// Both endpoints use the advertised per-connection call window. The
    /// transport reserves one eighth for dependencies and delivery RPCs.
    mutating func configureRoomRPC(threadPoolSize: Int, limits: ActorAuthenticationLimits) {
        self.threadPoolSize = threadPoolSize
        maximumCallsPerConnection = 512
        maximumInboundFrameBytes = max(limits.maximumRequestBytes, limits.maximumReplyBytes) + 65_536
        errorTypes = [ActorAuthenticationError.self]
    }
}

/// 只由拥有此精确入站 Actor 和物理端点的节点创建。
/// 接待组件匹配或共享 IMActorSystem 都不构成权限。
struct RoomLocalPort: Sendable {
    let identity: ActorHostIdentity
    let endpointID: IMActorSystem.ActorID
    let generation: UUID
    let inbound: RoomClusterInboundService

    fileprivate init(identity: ActorHostIdentity, endpointID: IMActorSystem.ActorID,
                     generation: UUID, inbound: RoomClusterInboundService) {
        self.identity = identity
        self.endpointID = endpointID
        self.generation = generation
        self.inbound = inbound
    }
}

public struct RoomClusterNodeConfiguration: Sendable {
    public let name: String
    public let host: String
    public let port: Int
    public let tls: TLSConfiguration
    public let maximumSendWindowRequests: Int?, maximumSendWindowBytes: Int?
    public let threadPoolSize: Int
    public let allowedShards: Set<String>
    public let serviceShardAccess: [ActorServiceID: Set<String>]

    /// 即使本地调用方在自己的 IMActorSystem 中解析端点，
    /// 仍须提供 TLS 材料和私有信任根。
    public init(name: String, host: String, port: Int, tls: TLSConfiguration,
                threadPoolSize: Int, allowedShards: Set<String>,
                serviceShardAccess: [ActorServiceID: Set<String>],
                maximumSendWindowRequests: Int? = nil, maximumSendWindowBytes: Int? = nil) throws {
        guard !name.isEmpty, !host.isEmpty, (1...65_535).contains(port),
              (1...64).contains(threadPoolSize), !allowedShards.isEmpty,
              !serviceShardAccess.isEmpty,
              tls.minimumTLSVersion == .tlsv13,
              tls.maximumTLSVersion == .tlsv13,
              tls.certificateVerification == .fullVerification,
              tls.trustRoots != nil,
              !tls.certificateChain.isEmpty, tls.privateKey != nil,
              serviceShardAccess.values.allSatisfy({ !$0.isEmpty && $0.isSubset(of: allowedShards) })
        else { throw ActorAuthenticationError.invalidConfiguration }
        self.name = name
        self.host = host
        self.port = port
        self.tls = tls
        self.maximumSendWindowRequests = maximumSendWindowRequests
        self.maximumSendWindowBytes = maximumSendWindowBytes
        self.threadPoolSize = threadPoolSize
        self.allowedShards = allowedShards
        self.serviceShardAccess = serviceShardAccess
    }
}

/// 持有 IMActorSystem 及其单独分配的传输线程。
/// 绝不借用应用的 EventLoopGroup；关闭时先等待房间排空。
public actor RoomClusterNode {
    private let configuration: RoomClusterNodeConfiguration
    private let identity: ActorHostIdentity
    private let host: RoomActivationHost<RoomRequest, RoomResponse>
    private let signer: ActorSigningIdentity
    private let trust: ActorTrustStore
    private let authenticationLimits: ActorAuthenticationLimits
    private let runtimeConfiguration: RoomRuntimeConfiguration
    private var starting = false
    private var realtime: RealtimeTransportHandle?
    private var realtimeShards: RealtimeShardTransportHandle?
    private var system: IMActorSystem?
    public var transportMetrics: IMTransportMetrics? { system?.transportMetrics }
    private var inbound: RoomClusterInboundService?
    private var endpoint: RoomHostEndpoint?
    private var discoveryBeacon: RoomDiscoveryBeacon?
    private var discoveryPublisherState: RoomDiscoveryPublisherState?
    private var acceptingDiscoveries = true
    private var clients: [RoomClusterClient] = []
    private var localGeneration: UUID?
    private let policyMutations: (any PolicyMutationServing)?
    private let policyOwnership: (any PolicyOwnershipServing)?
    private let addressing: RoomCoreAddressing
    private let forwardPairs: (any RoomForwardPairServing)?

    public init(configuration: RoomClusterNodeConfiguration, identity: ActorHostIdentity,
                host: RoomActivationHost<RoomRequest, RoomResponse>,
                addressing: RoomCoreAddressing, signer: ActorSigningIdentity, trust: ActorTrustStore,
                authenticationLimits: ActorAuthenticationLimits,
                runtimeConfiguration: RoomRuntimeConfiguration,
                policyOwnership: (any PolicyOwnershipServing)? = nil,
                policyMutations: (any PolicyMutationServing)? = nil,
                forwardPairs: (any RoomForwardPairServing)? = nil) {
        self.addressing = addressing
        self.configuration = configuration
        self.identity = identity
        self.host = host
        self.signer = signer
        self.trust = trust
        self.authenticationLimits = authenticationLimits
        self.runtimeConfiguration = runtimeConfiguration
        self.policyOwnership = policyOwnership
        self.policyMutations = policyMutations
        self.forwardPairs = forwardPairs
    }

    /// 在受信任的隔离 VPC 内网中，可通过 `IM_CLUSTER_TRANSPORT_SECURITY=plaintext_trusted_vpc`
    /// 关闭集群节点间的二次 BoringSSL mTLS 加密，保留会话握手身份认证，消除跨节点双倍 TLS CPU 开销。
    private static let plaintextTrustedVPCEnabled: Bool = {
        ProcessInfo.processInfo.environment["IM_CLUSTER_TRANSPORT_SECURITY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "plaintext_trusted_vpc"
    }()

    public func start() async throws -> RoomClusterHostDescriptor {
        guard system == nil, !starting, acceptingDiscoveries else { throw ActorAuthenticationError.invalidConfiguration }
        starting = true
        defer { starting = false }
        var settings = IMActorSystemSettings(name: configuration.name, host: configuration.host,
                                             port: configuration.port,
                                             tls: Self.plaintextTrustedVPCEnabled ? nil : configuration.tls)
        settings.configureRoomRPC(threadPoolSize: configuration.threadPoolSize, limits: authenticationLimits)

        settings.methods = try await ActorRPCManifest.methods()
        let system = try await IMActorSystem(configuration.name, settings: settings)
        self.system = system
        guard acceptingDiscoveries else {
            try await system.shutdown()
            self.system = nil
            throw ActorAuthenticationError.invalidConfiguration
        }
        let auth = ActorSessionAuthenticator(host: identity, trust: trust,
                                                limits: authenticationLimits)
        let generation = UUID()
        let inbound = try RoomClusterInboundService(
            identity: identity, host: host, addressing: addressing, authenticator: auth, signer: signer,
            limits: authenticationLimits, allowedShards: configuration.allowedShards,
            serviceShardAccess: configuration.serviceShardAccess,
            maximumInboundRequests: runtimeConfiguration.maximumActivationWaitersPerHost,
            maximumSendWindowRequests: configuration.maximumSendWindowRequests, maximumSendWindowBytes: configuration.maximumSendWindowBytes,
            localGeneration: generation,
            policyOwnership: policyOwnership, policyMutations: policyMutations,
            forwardPairs: forwardPairs
        )
        self.inbound = inbound
        self.localGeneration = generation
        let endpoint = RoomHostEndpoint(actorSystem: system, service: inbound)
        self.endpoint = endpoint
        await host.start()
        let descriptor = try RoomClusterHostDescriptor(
            identity: identity, endpointID: endpoint.id,
            address: configuration.host, port: configuration.port,
            accessibleShardIDs: configuration.allowedShards,
            availableRooms: runtimeConfiguration.maximumActiveRooms, isHealthy: true
        )
        let publisherState = RoomDiscoveryPublisherState()
        discoveryPublisherState = publisherState
        let beacon = RoomDiscoveryBeacon(actorSystem: system, descriptor: descriptor,
                                            signer: signer, state: publisherState)
        discoveryBeacon = beacon
        try system.publish(beacon, as: RoomDiscoveryBeacon.key(for: identity.hostID))
        return descriptor
    }

    public func makeClient(signer: ActorSigningIdentity,
                           trust: ActorTrustStore,
                           limits: ActorAuthenticationLimits) throws -> RoomClusterClient {
        guard let system, let inbound, let endpoint, let generation = localGeneration,
              acceptingDiscoveries else {
            throw RoomCallFailure.notAccepted(.notReady)
        }
        guard clients.count < 64 else { throw RoomCallFailure.notAccepted(.overloaded) }
        let client = RoomClusterClient(system: system, signer: signer, trust: trust,
                                         limits: limits, configuration: runtimeConfiguration,
                                         localPort: .init(identity: identity, endpointID: endpoint.id,
                                                          generation: generation, inbound: inbound))
        clients.append(client)
        return client
    }

    /// Owns one callback endpoint on the existing mTLS cluster, including caller-only nodes.
    public func makeRealtimeShardTransport(identity: GatewayRealtimeIdentity,
        serving: any RealtimeShardServing,
        serviceOwnerAccess: [ActorServiceID: Set<String>],
        discoveryPeers: [RealtimeShardDiscoveryPeer],
        limits: RealtimeTransportLimits = .init(),
        serviceQualification: ActorServiceQualification,
        fixedOwnerNodeID: String) async throws -> RealtimeShardTransportHandle {
        guard let system, realtimeShards == nil, acceptingDiscoveries else { throw ActorAuthenticationError.invalidConfiguration }
        let handle = try buildRealtimeShardTransport(system: system, identity: identity,
            address: configuration.host, port: configuration.port, signer: signer, trust: trust,
            serving: serving, serviceOwnerAccess: serviceOwnerAccess, discoveryPeers: discoveryPeers, limits: limits, serviceQualification: serviceQualification, fixedOwnerNodeID: fixedOwnerNodeID)
        realtimeShards = handle
        try await handle.start()
        if !acceptingDiscoveries { _ = await handle.stop(deadline: .now + .seconds(2)); throw ActorAuthenticationError.overloaded }
        return handle
    }

    public func makeRealtimeTransport(identity: GatewayRealtimeIdentity,
                                      ingress: any RealtimeIngress,
                                      serviceOwnerAccess: [ActorServiceID: Set<String>],
                                      limits: RealtimeTransportLimits = .init()) throws -> RealtimeTransportHandle {
        guard let system, realtime == nil, acceptingDiscoveries else { throw ActorAuthenticationError.invalidConfiguration }
        let handle = try buildRealtimeTransport(system: system, identity: identity,
            address: configuration.host, port: configuration.port, signer: signer, trust: trust,
            ingress: ingress, serviceOwnerAccess: serviceOwnerAccess, limits: limits)
        realtime = handle
        return handle
    }

    public func roomAuthorityInvalidations() -> AsyncStream<Void> { host.authorityInvalidations }

    public func readiness() async -> Bool {
        guard system != nil, inbound != nil, endpoint != nil, discoveryBeacon != nil else { return false }
        return await host.isAcceptingRequests
    }

    public func drain(deadline: ContinuousClock.Instant) async -> RoomActivationDrainResult {
        acceptingDiscoveries = false
        await discoveryPublisherState?.beginDrain()
        await host.beginDrain()
        for client in clients { await client.stop() }
        return await host.drain(deadline: deadline)
    }

    /// 排空未完成时保留 Cluster 和数据库访问。
    /// 正在执行的 SQL 或恢复操作实际结束后，调用方可重试停止。
    public func stop(deadline: ContinuousClock.Instant) async throws -> RoomActivationDrainResult {
        acceptingDiscoveries = false
        while starting && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { break }
        }
        guard !starting else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        guard await realtimeShards?.stop(deadline: deadline) ?? true else {
            throw ActorAuthenticationError.overloaded
        }
        guard await realtime?.stop(deadline: deadline) ?? true else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        let result = await drain(deadline: deadline)
        guard result.completed else { return result }
        guard await inbound?.quiesce(deadline: deadline) ?? true else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        for client in clients {
            guard await client.quiesce(deadline: deadline) else {
                throw RoomCallFailure.notAccepted(.deadlineExceeded)
            }
        }
        realtime = nil
        realtimeShards = nil
        clients.removeAll()
        await inbound?.stop()
        inbound = nil
        localGeneration = nil
        endpoint = nil
        discoveryBeacon = nil
        discoveryPublisherState = nil
        if let system { try await system.shutdown() }
        system = nil
        return result
    }
}
