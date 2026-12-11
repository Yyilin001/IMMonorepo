import Distributed
import IMActorSystem
import Foundation
import IMActorContracts

/// 经授权的部署条目。接待员只提供候选 ActorID，
/// 不能授予宿主身份、服务角色、分片访问权或容量。
public struct RoomDiscoveryPeer: Codable, Equatable, Sendable {
    public let hostID: ActorHostID
    public let serviceID: ActorServiceID
    public let address: String
    public let port: Int
    public let accessibleShardIDs: Set<String>
    public let maximumRooms: Int

    public init(hostID: ActorHostID, serviceID: ActorServiceID,
                address: String, port: Int, accessibleShardIDs: Set<String>,
                maximumRooms: Int) throws {
        guard !address.isEmpty, address.utf8.count <= 253, address != "0.0.0.0", address != "::",
              (1...65_535).contains(port), !accessibleShardIDs.isEmpty, accessibleShardIDs.count <= 256,
              accessibleShardIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }),
              (1...65_536).contains(maximumRooms)
        else { throw ActorAuthenticationError.invalidConfiguration }
        self.hostID = hostID
        self.serviceID = serviceID
        self.address = address
        self.port = port
        self.accessibleShardIDs = accessibleShardIDs
        self.maximumRooms = maximumRooms
    }
    private enum CodingKeys: CodingKey { case hostID, serviceID, address, port, accessibleShardIDs, maximumRooms }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let shards = try values.decode([String].self, forKey: .accessibleShardIDs)
        guard Set(shards).count == shards.count else { throw ActorAuthenticationError.invalidConfiguration }
        try self.init(hostID: values.decode(ActorHostID.self, forKey: .hostID),
            serviceID: values.decode(ActorServiceID.self, forKey: .serviceID),
            address: values.decode(String.self, forKey: .address), port: values.decode(Int.self, forKey: .port),
            accessibleShardIDs: Set(shards), maximumRooms: values.decode(Int.self, forKey: .maximumRooms))
    }
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(hostID, forKey: .hostID); try values.encode(serviceID, forKey: .serviceID)
        try values.encode(address, forKey: .address); try values.encode(port, forKey: .port)
        try values.encode(accessibleShardIDs.sorted(), forKey: .accessibleShardIDs)
        try values.encode(maximumRooms, forKey: .maximumRooms)
    }
}

public struct RoomDiscoveryConfiguration: Sendable {
    public typealias PeerProvider = @Sendable () async throws -> [RoomDiscoveryPeer]

    public let peers: [RoomDiscoveryPeer]
    public let pollInterval: Duration
    public let probeTimeout: Duration
    public let failedHostGrace: Duration
    public let maximumCandidatesPerHost: Int
    public let maximumConcurrentProbes: Int
    /// 可选的动态节点发现提供方（例如基于热重载配置文件或 HTTP 服务发现接口），
    /// 每次轮询时自动增量接入新节点并平滑摘除已下线节点，无需重启进程。
    public let peerProvider: PeerProvider?

    public init(peers: [RoomDiscoveryPeer], pollInterval: Duration = .seconds(1),
                probeTimeout: Duration = .seconds(2), failedHostGrace: Duration = .seconds(5),
                maximumCandidatesPerHost: Int = 4,
                maximumConcurrentProbes: Int = 8,
                peerProvider: PeerProvider? = nil) throws {
        guard (1...64).contains(peers.count),
              Set(peers.map(\.hostID)).count == peers.count,
              pollInterval >= .milliseconds(100), pollInterval <= .seconds(60),
              probeTimeout >= .milliseconds(50), probeTimeout <= .seconds(10),
              failedHostGrace >= .seconds(2), failedHostGrace <= .seconds(60),
              (1...8).contains(maximumCandidatesPerHost),
              (1...64).contains(maximumConcurrentProbes)
        else { throw ActorAuthenticationError.invalidConfiguration }
        self.peers = peers
        self.pollInterval = pollInterval
        self.probeTimeout = probeTimeout
        self.failedHostGrace = failedHostGrace
        self.maximumCandidatesPerHost = maximumCandidatesPerHost
        self.maximumConcurrentProbes = maximumConcurrentProbes
        self.peerProvider = peerProvider ?? Self.makeEnvironmentPeerProvider()
    }

    /// 当环境变量配置了 `IM_CLUSTER_DISCOVERY_PEERS_FILE`（支持 Kubernetes ConfigMap / 本地文件热更新）
    /// 时，自动按文件修改时间热重载最新 `[RoomDiscoveryPeer]` 拓扑。
    private static func makeEnvironmentPeerProvider(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> PeerProvider? {
        guard let rawPath = environment["IM_CLUSTER_DISCOVERY_PEERS_FILE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else { return nil }
        return {
            let data = try Data(contentsOf: URL(fileURLWithPath: rawPath))
            return try JSONDecoder().decode([RoomDiscoveryPeer].self, from: data)
        }
    }
}

/// 新的挑战值可防止进程重启后重放旧的宿主通告。
/// 已签名的端点和信标必须属于同一节点。
public struct RoomDiscoveryAdvertisement: Codable, Sendable {
    public static let version = 1
    public let version: Int
    public let challenge: UUID
    public let identity: ActorHostIdentity
    public let beaconID: IMActorSystem.ActorID
    public let endpointID: IMActorSystem.ActorID
    public let availableRooms: Int
    public let isHealthy: Bool

    public init(challenge: UUID, identity: ActorHostIdentity,
                beaconID: IMActorSystem.ActorID, endpointID: IMActorSystem.ActorID,
                availableRooms: Int, isHealthy: Bool) {
        self.version = Self.version
        self.challenge = challenge
        self.identity = identity
        self.beaconID = beaconID
        self.endpointID = endpointID
        self.availableRooms = availableRooms
        self.isHealthy = isHealthy
    }
}

/// 每个 IMActorSystem 只有一个本地发布者，使用由配置的稳定宿主 ID
/// 推导出的键登记，绝非每次房间激活都登记一次。
public actor RoomDiscoveryPublisherState {
    private var accepting = true

    public init() {}
    public func beginDrain() { accepting = false }
    public func isAccepting() -> Bool { accepting }
}

public distributed actor RoomDiscoveryBeacon {
    public typealias ActorSystem = IMActorSystem
    private let descriptor: RoomClusterHostDescriptor
    private let signer: ActorSigningIdentity
    private let state: RoomDiscoveryPublisherState

    public static func key(for hostID: ActorHostID) -> IMServiceKey<RoomDiscoveryBeacon> {
        .init(RoomDiscoveryBeacon.self, id: "im/room-host/v1/\(hostID.rawValue)")
    }

    public init(actorSystem: IMActorSystem, descriptor: RoomClusterHostDescriptor,
                signer: ActorSigningIdentity, state: RoomDiscoveryPublisherState) {
        self.actorSystem = actorSystem
        self.descriptor = descriptor
        self.signer = signer
        self.state = state
    }

    public distributed func advertise(_ challenge: UUID) async throws -> ActorSignedPacket {
        try signer.sign(RoomDiscoveryAdvertisement(
            challenge: challenge, identity: descriptor.identity,
            beaconID: id, endpointID: descriptor.endpointID,
            availableRooms: descriptor.availableRooms,
            isHealthy: await state.isAccepting() && descriptor.isHealthy
        ), maximumBytes: 16_384)
    }
}

public struct RoomDiscoverySnapshot: Sendable {
    public let activeHosts: Int
    public let pendingRetiredNodes: Int
    public let oversizedLookups: UInt64
    public let completedPolls: UInt64
    public let inFlightProbes: Int
    public let isPolling: Bool
    public let isStopped: Bool
}

/// 使用一个轮询任务和数量有界、可追踪的探测。
/// 供应商的 GuestListing 使用无界 AsyncStream，因此这里有意不采用。
public actor RoomClusterDiscovery {
    private let system: IMActorSystem
    private let client: RoomClusterClient
    private let trust: ActorTrustStore
    private let configuration: RoomDiscoveryConfiguration
    private var peers: [RoomDiscoveryPeer]
    private var active: [ActorHostID: RoomClusterHostDescriptor] = [:]
    private var activeBeaconIDs: [ActorHostID: IMActorSystem.ActorID] = [:]
    private var lastVerifiedAt: [ActorHostID: ContinuousClock.Instant] = [:]
    private var failedNodesSuspended: [ActorHostID: IMNode] = [:]
    private var pendingDown: [RetiredNode] = []
    private var nextJoinAllowed: [ActorHostID: ContinuousClock.Instant] = [:]
    private var polling = false
    private var accepting = true
    private var worker: Task<Void, Never>?
    private var oversizedLookups: UInt64 = 0
    private var completedPolls: UInt64 = 0
    private var probes: [UUID: ProbeCall] = [:]

    public init(system: IMActorSystem, client: RoomClusterClient,
                trust: ActorTrustStore, configuration: RoomDiscoveryConfiguration) {
        self.system = system
        self.client = client
        self.trust = trust
        self.configuration = configuration
        self.peers = configuration.peers
    }

    public func start() {
        guard accepting, worker == nil else { return }
        for peer in peers {
            system.connect(host: peer.address, port: peer.port)
            nextJoinAllowed[peer.hostID] = .now + .seconds(5)
        }
        worker = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.pollOnce()
                do { try await Task.sleep(for: self.configuration.pollInterval) }
                catch { break }
            }
            await self.workerFinished()
        }
    }

    /// 动态热更新集群节点拓扑：自动连接新增/地址变更节点，并平滑摘除已移出列表的节点。
    public func updatePeers(_ nextPeers: [RoomDiscoveryPeer]) async throws {
        guard (1...64).contains(nextPeers.count),
              Set(nextPeers.map(\.hostID)).count == nextPeers.count
        else { throw ActorAuthenticationError.invalidConfiguration }
        let previousByID = Dictionary(uniqueKeysWithValues: peers.map { ($0.hostID, $0) })
        let nextByID = Dictionary(uniqueKeysWithValues: nextPeers.map { ($0.hostID, $0) })
        peers = nextPeers
        for (hostID, removed) in previousByID where nextByID[hostID] == nil {
            await markUnhealthy(removed)
            nextJoinAllowed.removeValue(forKey: hostID)
        }
        for peer in nextPeers {
            if let old = previousByID[peer.hostID], old.address == peer.address, old.port == peer.port {
                continue
            }
            system.connect(host: peer.address, port: peer.port)
            nextJoinAllowed[peer.hostID] = .now + .seconds(5)
        }
    }

    public func pollOnce() async {
        guard accepting, !polling else { return }
        polling = true
        defer {
            polling = false
            completedPolls &+= 1
        }
        if let provider = configuration.peerProvider {
            do {
                let refreshed = try await provider()
                if refreshed != peers {
                    try await updatePeers(refreshed)
                }
            } catch {
                system.log.warning("Dynamic cluster peer refresh failed; keeping current topology",
                                   metadata: ["reason": .string(String(describing: error))])
            }
        }
        await reapRetiredNodes()
        for peer in peers {
            guard accepting, !Task.isCancelled else { return }
            let found: [RoomDiscoveryBeacon]
            do {
                found = try await system.lookup(RoomDiscoveryBeacon.key(for: peer.hostID), at: .init(host: peer.address, port: peer.port))
            } catch {
                system.log.debug("Actor directory lookup failed", metadata: ["peer": .string(peer.hostID.rawValue), "reason": .string(String(describing: error))])
                found = []
            }
            // 在排序、探测或创建子任务前先检查数量上限。
            guard found.count <= configuration.maximumCandidatesPerHost else {
                oversizedLookups &+= 1
                await markUnhealthy(peer)
                continue
            }
            let previousBeaconID = activeBeaconIDs[peer.hostID]
            let candidates = found.sorted {
                if $0.id == previousBeaconID { return true }
                if $1.id == previousBeaconID { return false }
                return $0.id < $1.id
            }
            var accepted: RoomClusterHostDescriptor?
            var acceptedBeaconID: IMActorSystem.ActorID?
            for beacon in candidates {
                guard accepting, !Task.isCancelled else { return }
                do {
                    accepted = try await probe(beacon, peer: peer)
                    acceptedBeaconID = beacon.id
                    break
                } catch {
                    system.log.debug("Actor advertisement rejected", metadata: ["peer": .string(peer.hostID.rawValue), "reason": .string(String(describing: error))])
                    continue
                }
            }
            if let accepted {
                guard accepting else { return }
                do {
                    let replaced: RetiredNode?
                    if let previous = active[peer.hostID],
                       previous.identity != accepted.identity,
                       let oldBeacon = activeBeaconIDs[peer.hostID] {
                        replaced = .init(identity: previous.identity, node: oldBeacon.node)
                    } else {
                        replaced = nil
                    }
                    guard pendingDown.count < 512 || replaced == nil else {
                        await markUnhealthy(peer)
                        continue
                    }
                    try await client.installDiscovered(accepted)
                    active[peer.hostID] = accepted
                    activeBeaconIDs[peer.hostID] = acceptedBeaconID
                    lastVerifiedAt[peer.hostID] = .now
                    failedNodesSuspended.removeValue(forKey: peer.hostID)
                    if let replaced { pendingDown.append(replaced) }
                } catch {
                    await markUnhealthy(peer)
                }
            } else {
                await markUnhealthy(peer)
                await suspendFailedNodeIfSafe(peer)
                // IMNode 包含进程实例标识。旧进程消失后，
                // 重新加入配置的端点。
                if ContinuousClock.now >= nextJoinAllowed[peer.hostID, default: .now] {
                    system.connect(host: peer.address, port: peer.port)
                    nextJoinAllowed[peer.hostID] = .now + .seconds(5)
                }
            }
        }
        await reapRetiredNodes()
    }

    private func probe(_ beacon: RoomDiscoveryBeacon,
                       peer: RoomDiscoveryPeer) async throws -> RoomClusterHostDescriptor {
        let node = beacon.id.node.endpoint
        guard node.host == peer.address, node.port == peer.port else {
            throw ActorAuthenticationError.wrongRecipient
        }
        let challenge = UUID()
        let packet = try await boundedAdvertisement(beacon, challenge: challenge)
        let (body, signer) = try trust.verify(packet,
            as: RoomDiscoveryAdvertisement.self, maximumBytes: 16_384)
        guard body.version == RoomDiscoveryAdvertisement.version,
              body.challenge == challenge, body.beaconID == beacon.id,
              body.endpointID.node == beacon.id.node,
              body.identity.hostID == peer.hostID,
              packet.signerID == peer.serviceID,
              signer.hostedIDs.contains(peer.hostID),
              body.availableRooms >= 0
        else { throw ActorAuthenticationError.wrongRecipient }
        return try RoomClusterHostDescriptor(
            identity: body.identity, endpointID: body.endpointID,
            address: peer.address, port: peer.port,
            accessibleShardIDs: peer.accessibleShardIDs,
            availableRooms: min(body.availableRooms, peer.maximumRooms),
            isHealthy: body.isHealthy
        )
    }

    /// 调用方超时后，真实的远程调用任务仍留在此有界注册表中，直至实际退出。
    /// 新的轮询不能通过无限创建替代任务掩盖卡住的调用。
    private func boundedAdvertisement(_ beacon: RoomDiscoveryBeacon,
                                      challenge: UUID) async throws -> ActorSignedPacket {
        guard probes.count < configuration.maximumConcurrentProbes else {
            throw ActorAuthenticationError.overloaded
        }
        let callID = UUID()
        let transportTimeout = configuration.probeTimeout + .seconds(1)
        return try await withCheckedThrowingContinuation { continuation in
            let operation = Task { [weak self] in
                let result: Result<ActorSignedPacket, any Error>
                do {
                    // 传输自身的截止时间略晚于等待中的调用方，
                    // 避免超时让仍在运行的 RPC 从注册表中消失。
                    result = .success(try await IMRemoteCall.with(
                        timeout: transportTimeout) {
                        try await beacon.advertise(challenge)
                    })
                }
                catch { result = .failure(error) }
                await self?.completeProbe(callID, result: result)
            }
            let timer = Task { [weak self, timeout = configuration.probeTimeout] in
                do { try await Task.sleep(for: timeout) }
                catch { return }
                await self?.expireProbe(callID)
            }
            probes[callID] = .init(operation: operation, timer: timer,
                                   continuation: continuation)
        }
    }

    private func expireProbe(_ callID: UUID) {
        guard var probe = probes[callID], let continuation = probe.continuation else { return }
        probe.continuation = nil
        probes[callID] = probe
        continuation.resume(throwing: ActorAuthenticationError.overloaded)
    }

    private func completeProbe(_ callID: UUID,
                               result: Result<ActorSignedPacket, any Error>) {
        guard let probe = probes.removeValue(forKey: callID) else { return }
        probe.timer.cancel()
        probe.continuation?.resume(with: result)
    }

    private func markUnhealthy(_ peer: RoomDiscoveryPeer) async {
        guard let previous = active[peer.hostID], previous.isHealthy else { return }
        guard let unhealthy = try? RoomClusterHostDescriptor(
            identity: previous.identity, endpointID: previous.endpointID,
            address: peer.address, port: peer.port,
            accessibleShardIDs: peer.accessibleShardIDs,
            availableRooms: 0, isHealthy: false
        ) else { return }
        try? await client.installDiscovered(unhealthy)
        active[peer.hostID] = unhealthy
    }

    private func suspendFailedNodeIfSafe(_ peer: RoomDiscoveryPeer) async {
        guard let descriptor = active[peer.hostID],
              let oldNode = activeBeaconIDs[peer.hostID]?.node,
              failedNodesSuspended[peer.hostID] != oldNode,
              let verifiedAt = lastVerifiedAt[peer.hostID],
              verifiedAt.duration(to: .now) >= configuration.failedHostGrace,
              await client.suspendUnreachableHost(descriptor.identity) else { return }
        // Missing health is reversible, not evidence that this live process
        // died. Close local admission and discard sessions only after actual
        // work settles; authenticated discovery may resume this exact UID.
        failedNodesSuspended[peer.hostID] = oldNode

    }

    private func reapRetiredNodes() async {
        guard !pendingDown.isEmpty else { return }
        var stillPending: [RetiredNode] = []
        for retired in pendingDown {
            if await client.retiredIdentityIsDrained(retired.identity) {
                // 构造旧 Node 的精确标识。仅凭端点的重载方法
                // 可能意外地把新实例标记为下线。
                system.retire(node: retired.node)
            } else {
                stillPending.append(retired)
            }
        }
        pendingDown = stillPending
    }

    public func stop() {
        accepting = false
        worker?.cancel()
        for callID in probes.keys {
            expireProbe(callID)
            probes[callID]?.operation.cancel()
        }
    }

    public func quiesce(deadline: ContinuousClock.Instant) async -> Bool {
        stop()
        while (worker != nil || polling || !probes.isEmpty) && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { break }
        }
        return worker == nil && !polling && probes.isEmpty
    }

    private func workerFinished() { worker = nil }

    public func snapshot() -> RoomDiscoverySnapshot {
        .init(activeHosts: active.values.filter(\.isHealthy).count,
              pendingRetiredNodes: pendingDown.count,
              oversizedLookups: oversizedLookups, completedPolls: completedPolls,
              inFlightProbes: probes.count,
              isPolling: polling, isStopped: !accepting)
    }

    private struct RetiredNode: Sendable {
        let identity: ActorHostIdentity
        let node: IMNode
    }

    private struct ProbeCall {
        let operation: Task<Void, Never>
        let timer: Task<Void, Never>
        var continuation: CheckedContinuation<ActorSignedPacket, any Error>?
    }
}
