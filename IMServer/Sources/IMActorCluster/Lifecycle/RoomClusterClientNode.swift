import IMActorSystem
import Foundation
import IMActorContracts
import NIOSSL

/// 调用方进程持有自己的 Cluster 传输。
/// 绝不构造虚假的房间宿主、租约存储或激活执行器。
public struct RoomClusterClientNodeConfiguration: Sendable {
    public let name: String
    public let host: String
    public let port: Int
    public let tls: TLSConfiguration
    public let threadPoolSize: Int

    public init(name: String, host: String, port: Int, tls: TLSConfiguration,
                threadPoolSize: Int) throws {
        guard !name.isEmpty, !host.isEmpty, (1...65_535).contains(port),
              (1...64).contains(threadPoolSize),
              tls.minimumTLSVersion == .tlsv13,
              tls.maximumTLSVersion == .tlsv13,
              tls.certificateVerification == .fullVerification,
              tls.trustRoots != nil,
              !tls.certificateChain.isEmpty, tls.privateKey != nil
        else { throw ActorAuthenticationError.invalidConfiguration }
        self.name = name
        self.host = host
        self.port = port
        self.tls = tls
        self.threadPoolSize = threadPoolSize
    }
}

public actor RoomClusterClientNode {
    private let configuration: RoomClusterClientNodeConfiguration
    private let signer: ActorSigningIdentity
    private let trust: ActorTrustStore
    private let authenticationLimits: ActorAuthenticationLimits
    private let runtimeConfiguration: RoomRuntimeConfiguration
    private var acceptingRealtime = true
    private var starting = false
    private var realtime: RealtimeTransportHandle?
    private var realtimeShards: RealtimeShardTransportHandle?
    private var system: IMActorSystem?
    public var transportMetrics: IMTransportMetrics? { system?.transportMetrics }
    private var client: RoomClusterClient?
    private var discovery: RoomClusterDiscovery?

    private let callerIncarnation: UUID

    public init(configuration: RoomClusterClientNodeConfiguration,
                signer: ActorSigningIdentity, trust: ActorTrustStore,
                authenticationLimits: ActorAuthenticationLimits,
                runtimeConfiguration: RoomRuntimeConfiguration, callerIncarnation: UUID = UUID()) {
        self.callerIncarnation = callerIncarnation
        self.configuration = configuration
        self.signer = signer
        self.trust = trust
        self.authenticationLimits = authenticationLimits
        self.runtimeConfiguration = runtimeConfiguration
    }

    private static let plaintextTrustedVPCEnabled: Bool = {
        ProcessInfo.processInfo.environment["IM_CLUSTER_TRANSPORT_SECURITY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "plaintext_trusted_vpc"
    }()

    public func start(discovery discoveryConfiguration: RoomDiscoveryConfiguration? = nil) async throws -> RoomClusterClient {
        guard system == nil, !starting, acceptingRealtime else { throw ActorAuthenticationError.invalidConfiguration }
        starting = true
        defer { starting = false }
        var settings = IMActorSystemSettings(name: configuration.name,
                                             host: configuration.host, port: configuration.port,
                                             tls: Self.plaintextTrustedVPCEnabled ? nil : configuration.tls)
        settings.configureRoomRPC(threadPoolSize: configuration.threadPoolSize, limits: authenticationLimits)
        settings.methods = try await ActorRPCManifest.methods()
        let system = try await IMActorSystem(configuration.name, settings: settings)
        self.system = system
        guard acceptingRealtime else {
            try await system.shutdown()
            self.system = nil
            throw ActorAuthenticationError.invalidConfiguration
        }
        let client = RoomClusterClient(system: system, signer: signer, trust: trust,
                                         limits: authenticationLimits,
                                         configuration: runtimeConfiguration, callerIncarnation: callerIncarnation)
        self.client = client
        if let discoveryConfiguration {
            let discovery = RoomClusterDiscovery(system: system, client: client,
                                                    trust: trust, configuration: discoveryConfiguration)
            self.discovery = discovery
            await discovery.start()
        }
        return client
    }

    /// 传输就绪与当前宿主数量是两个不同状态。
    /// 缺失的宿主继续不可用，不会因此获得写入权限。
    /// Owns one callback endpoint on the existing mTLS cluster, including caller-only nodes.
    public func makeRealtimeShardTransport(identity: GatewayRealtimeIdentity,
        serving: any RealtimeShardServing,
        serviceOwnerAccess: [ActorServiceID: Set<String>],
        discoveryPeers: [RealtimeShardDiscoveryPeer],
        limits: RealtimeTransportLimits = .init(),
        serviceQualification: ActorServiceQualification,
        fixedOwnerNodeID: String) async throws -> RealtimeShardTransportHandle {
        guard let system, realtimeShards == nil, acceptingRealtime else { throw ActorAuthenticationError.invalidConfiguration }
        let handle = try buildRealtimeShardTransport(system: system, identity: identity,
            address: configuration.host, port: configuration.port, signer: signer, trust: trust,
            serving: serving, serviceOwnerAccess: serviceOwnerAccess, discoveryPeers: discoveryPeers, limits: limits, serviceQualification: serviceQualification, fixedOwnerNodeID: fixedOwnerNodeID)
        realtimeShards = handle
        try await handle.start()
        if !acceptingRealtime { _ = await handle.stop(deadline: .now + .seconds(2)); throw ActorAuthenticationError.overloaded }
        return handle
    }

    public func makeRealtimeTransport(identity: GatewayRealtimeIdentity,
                                      ingress: any RealtimeIngress,
                                      serviceOwnerAccess: [ActorServiceID: Set<String>],
                                      limits: RealtimeTransportLimits = .init()) throws -> RealtimeTransportHandle {
        guard let system, realtime == nil, acceptingRealtime else { throw ActorAuthenticationError.invalidConfiguration }
        let handle = try buildRealtimeTransport(system: system, identity: identity,
            address: configuration.host, port: configuration.port, signer: signer, trust: trust,
            ingress: ingress, serviceOwnerAccess: serviceOwnerAccess, limits: limits)
        realtime = handle
        return handle
    }

    public func readiness() async -> Bool {
        guard system != nil else { return false }
        guard let discovery else { return true }
        return await discovery.snapshot().completedPolls > 0
    }


    /// 不配合取消的原生或远程 RPC 仍在运行时返回 false。
    /// 此节点继续持有 IMActorSystem，供之后重试停止操作。
    public func stop(deadline: ContinuousClock.Instant) async throws -> Bool {
        acceptingRealtime = false
        while starting && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { break }
        }
        guard !starting else { return false }
        guard let system else { return true }
        guard await realtimeShards?.stop(deadline: deadline) ?? true else {
            throw ActorAuthenticationError.overloaded
        }
        guard await realtime?.stop(deadline: deadline) ?? true else { return false }
        await discovery?.stop()
        await client?.stop()
        guard await discovery?.quiesce(deadline: deadline) ?? true,
              await client?.quiesce(deadline: deadline) ?? true else { return false }
        realtime = nil
        realtimeShards = nil
        discovery = nil
        client = nil
        try await system.shutdown()
        self.system = nil
        return true
    }
}
