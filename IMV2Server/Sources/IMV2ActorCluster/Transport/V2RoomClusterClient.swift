import Distributed
import IMActorSystem
import Foundation
import IMV2ActorContracts
import IMV2ActorRuntime
import IMV2Core

public struct V2RoomClusterHostDescriptor: Sendable {
    public let identity: V2ActorHostIdentity
    public let endpointID: IMActorSystem.ActorID
    public let address: String
    public let port: Int
    public let accessibleShardIDs: Set<String>
    public let availableRooms: Int
    public let isHealthy: Bool

    public init(identity: V2ActorHostIdentity, endpointID: IMActorSystem.ActorID,
                address: String, port: Int, accessibleShardIDs: Set<String>,
                availableRooms: Int, isHealthy: Bool) throws {
        guard !address.isEmpty, (1...65_535).contains(port), !accessibleShardIDs.isEmpty,
              availableRooms >= 0 else { throw V2ActorAuthenticationError.invalidConfiguration }
        self.identity = identity
        self.endpointID = endpointID
        self.address = address
        self.port = port
        self.accessibleShardIDs = accessibleShardIDs
        self.availableRooms = availableRooms
        self.isHealthy = isHealthy
    }
}

/// Immutable directory reads and synchronous Peer selection never enter a global RPC Actor.
public final class V2RoomClusterClient: Sendable {
    private let system: IMActorSystem
    private let localInbound: V2RoomClusterInboundService?
    private let directory: V2RoomClusterDirectory
    private let control: V2RoomClusterDirectoryControl
    public let callerIncarnation: UUID

    public convenience init(system: IMActorSystem, signer: V2ActorSigningIdentity,
        trust: V2ActorTrustStore, limits: V2ActorAuthenticationLimits,
        configuration: V2RoomRuntimeConfiguration, callerIncarnation: UUID = UUID()) {
        self.init(system: system, signer: signer, trust: trust, limits: limits,
            configuration: configuration, callerIncarnation: callerIncarnation, localPort: nil)
    }
    init(system: IMActorSystem, signer: V2ActorSigningIdentity,
        trust: V2ActorTrustStore, limits: V2ActorAuthenticationLimits,
        configuration: V2RoomRuntimeConfiguration, callerIncarnation: UUID = UUID(),
        localPort: V2RoomLocalPort?) {
        self.system = system
        self.localInbound = localPort?.inbound
        self.callerIncarnation = callerIncarnation
        let directory = V2RoomClusterDirectory()
        self.directory = directory
        let budget = V2RoomClusterBudget(configuration: configuration, maximumSessions: limits.maximumSessions)
        self.control = V2RoomClusterDirectoryControl(directory: directory, maximumPeers: limits.maximumSessions,
            join: { system.connect(host: $0.address, port: $0.port) }, factory: { hostID in
                V2RoomClusterPeer(system: system, signer: signer, trust: trust, limits: limits,
                    configuration: configuration, callerIncarnation: callerIncarnation,
                    localPort: localPort, stableHostID: hostID, budget: budget)
            })
    }
    public func register(_ descriptor: V2RoomClusterHostDescriptor) async throws {
        try await control.install(descriptor, join: true)
    }
    public func installDiscovered(_ descriptor: V2RoomClusterHostDescriptor) async throws {
        try await control.install(descriptor, join: false)
    }
    package func routingSnapshot() -> V2RoomClusterRoutingSnapshot { directory.routingSnapshot() }
    package func resolvePolicyHost(hostID: V2ActorHostID, endpoint: String) throws -> V2ActorHostIdentity {
        try routingSnapshot().resolvePolicyHost(hostID: hostID, endpoint: endpoint)
    }
    public func stop() async { await control.stop() }
    public func quiesce(deadline: ContinuousClock.Instant) async -> Bool {
        await stop()
        return await withTaskGroup(of: Bool.self) { group in
            for peer in directory.allPeers() { group.addTask { await peer.quiesce(deadline: deadline) } }
            var settled = true
            for await result in group { settled = result && settled }
            return settled
        }
    }
    public func retiredIdentityIsDrained(_ host: V2ActorHostIdentity) async -> Bool {
        guard let peer = directory.inspectionPeer(for: host.hostID) else { return true }
        return await peer.retiredIdentityIsDrained(host)
    }
    public func suspendUnreachableHost(_ host: V2ActorHostIdentity) async -> Bool {
        await control.suspend(host)
    }
    package func fixedCore(_ id: V2ActorHostID) throws -> V2ActorHostIdentity {
        let snapshot = directory.routingSnapshot()
        guard snapshot.accepting, let descriptor = snapshot.descriptors[id], descriptor.isHealthy,
              !snapshot.suspended.contains(descriptor.identity) else { throw V2RoomCallFailure.notAccepted(.unavailable) }
        return descriptor.identity
    }

    package func commands(core id: V2ActorHostID) -> V2RoomCoreCommands {
        .init(call: { [self] request, principal, deadline in
            let host = try fixedCore(id)
            return try await directory.peer(for: host).call(request, on: host, principal: principal, deadline: deadline)
        }, read: { [self] queries, deadline in
            let host = try fixedCore(id)
            return try await directory.peer(for: host).recover(queries, on: host, deadline: deadline)
        })
    }

    package func forwardPair(_ pair: V2ActorForwardPairWire, core id: V2ActorHostID,
                             deadline: ContinuousClock.Instant) async throws -> V2ActorForwardMessageResultWire {
        let host = try fixedCore(id)
        return try await directory.peer(for: host).forwardPair(pair, on: host, deadline: deadline)
    }

    package func policyPressure(endpoint: String, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> V2PolicyDirectoryPressure {
        try await directory.peer(for: host).policyPressure(endpoint: endpoint, on: host, deadline: deadline)
    }

    package func mutatePolicy(_ mutation: V2PolicyMutationWire, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> V2PolicyMutationReceiptWire {
        let peer = try directory.peer(for: host)
        return try await peer.mutatePolicy(mutation, on: host, deadline: deadline)
    }

    package func policySnapshots(_ request: V2PolicySnapshotRequestWire, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> V2PolicySnapshotBatchWire {
        let peer = try directory.peer(for: host)
        return try await peer.policySnapshots(request, on: host, deadline: deadline)
    }

    package func releasePolicyInterests(_ request: V2PolicyInterestReleaseWire, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws {
        let peer = try directory.peer(for: host)
        try await peer.releasePolicyInterests(request, on: host, deadline: deadline)
    }
    package func updatePolicySnapshot(_ request: V2PolicySnapshotUpdateWire, on host: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws {
        let peer = try directory.peer(for: host)
        return try await peer.updatePolicySnapshot(request, on: host, deadline: deadline)
    }

    public func sessionCount() async -> Int {
        var count = 0
        for peer in directory.allPeers() { count += await peer.sessionCount() }
        return count
    }
    public func handshakeWaiterSnapshot() async -> Int {
        var count = 0
        for peer in directory.allPeers() { count += await peer.handshakeWaiterSnapshot() }
        return count
    }
    public func retiredDescriptorCount() async -> Int {
        var count = 0
        for peer in directory.allPeers() { count += await peer.retiredDescriptorCount() }
        return count
    }
    public func dispatchedCallCount() async -> Int {
        var count = 0
        for peer in directory.allPeers() { count += await peer.dispatchedCallCount() }
        return count
    }

    public func callMetricsSnapshot() async -> V2RoomTransportCallMetricsSnapshot {
        var snapshots: [V2RoomTransportCallMetricsSnapshot] = []
        for peer in directory.allPeers() { snapshots.append(await peer.callMetricsSnapshot()) }
        var stages: [V2RoomTransportRecoveryStage: V2RoomTransportRecoveryStageSnapshot] = [:]
        for stage in V2RoomTransportRecoveryStage.allCases {
            let parts = snapshots.compactMap { $0.recoveryStages[stage] }
            let active: Int = parts.reduce(0) { $0 + $1.active }
            let started: UInt64 = parts.reduce(0) { $0 &+ $1.started }
            let completed: UInt64 = parts.reduce(0) { $0 &+ $1.completed }
            let total: Double = parts.reduce(0) { $0 + $1.totalMilliseconds }
            let maximum: Double = parts.map(\.maxMilliseconds).max() ?? 0
            let oldest: Double = parts.map(\.oldestMilliseconds).max() ?? 0
            let items: UInt64 = parts.reduce(0) { $0 &+ $1.itemsStarted }
            stages[stage] = .init(active: active, started: started, completed: completed,
                totalMilliseconds: total, maxMilliseconds: maximum, oldestMilliseconds: oldest, itemsStarted: items)
        }

        let roomInvocations: UInt64 = snapshots.reduce(UInt64(0)) { $0 &+ $1.roomInvocations }
        let batchCallerTimeouts: UInt64 = snapshots.reduce(UInt64(0)) { $0 &+ $1.batchCallerTimeouts }
        let batchCallerCancellations: UInt64 = snapshots.reduce(UInt64(0)) { $0 &+ $1.batchCallerCancellations }
        let batchRejectedGlobal: UInt64 = snapshots.reduce(UInt64(0)) { $0 &+ $1.batchRejectedGlobal }
        let batchRejectedPeer: UInt64 = snapshots.reduce(UInt64(0)) { $0 &+ $1.batchRejectedPeer }
        var result = V2RoomTransportCallMetricsSnapshot(
            roomInvocations: roomInvocations,
            recoveryStages: stages,
            batchCallerTimeouts: batchCallerTimeouts,
            batchCallerCancellations: batchCallerCancellations,
            batchRejectedGlobal: batchRejectedGlobal,
            batchRejectedPeer: batchRejectedPeer)
        result.localSendDispatches = snapshots.reduce(0) { $0 &+ $1.localSendDispatches }
        result.remoteSendDispatches = snapshots.reduce(0) { $0 &+ $1.remoteSendDispatches }
        result.remoteMessageBatches = snapshots.reduce(0) { $0 &+ $1.remoteMessageBatches }
        result.remoteBatchedMessages = snapshots.reduce(0) { $0 &+ $1.remoteBatchedMessages }
        result.unsentMessageSubmits = snapshots.reduce(0) { $0 &+ $1.unsentMessageSubmits }
        result.unsentMessageRecoveries = snapshots.reduce(0) { $0 &+ $1.unsentMessageRecoveries }
        if let metrics = system.transportMetrics {
            result.messageCreditWaits = Dictionary(uniqueKeysWithValues: metrics.messageCreditWaits.map { ($0.key.rawValue, $0.value) })
            result.rpcAdmissionRejections = Dictionary(uniqueKeysWithValues: metrics.rpcRejections.map { ($0.key.rawValue, $0.value) })
        }
        for snapshot in snapshots {
            result.messageCreditWaits.merge(snapshot.messageCreditWaits) { $0 &+ $1 }
            result.rpcAdmissionRejections.merge(snapshot.rpcAdmissionRejections) { $0 &+ $1 }
        }
        if let localInbound {
            result.sendWindowOccupancy = localInbound.sendWindowOccupancy
            result.rpcAdmissionRejections["core_send_window_claim"] = localInbound.sendWindowClaimRejections
        }
        return result
    }
}
