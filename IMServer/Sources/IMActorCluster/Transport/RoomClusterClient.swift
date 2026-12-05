import Distributed
import IMActorSystem
import Foundation
import IMActorContracts
import IMActorRuntime
import IMCore

public struct RoomClusterHostDescriptor: Sendable {
    public let identity: ActorHostIdentity
    public let endpointID: IMActorSystem.ActorID
    public let address: String
    public let port: Int
    public let accessibleShardIDs: Set<String>
    public let availableRooms: Int
    public let isHealthy: Bool

    public init(identity: ActorHostIdentity, endpointID: IMActorSystem.ActorID,
                address: String, port: Int, accessibleShardIDs: Set<String>,
                availableRooms: Int, isHealthy: Bool) throws {
        guard !address.isEmpty, (1...65_535).contains(port), !accessibleShardIDs.isEmpty,
              availableRooms >= 0 else { throw ActorAuthenticationError.invalidConfiguration }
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
public final class RoomClusterClient: Sendable {
    private let system: IMActorSystem
    private let localInbound: RoomClusterInboundService?
    private let directory: RoomClusterDirectory
    private let control: RoomClusterDirectoryControl
    public let callerIncarnation: UUID

    public convenience init(system: IMActorSystem, signer: ActorSigningIdentity,
        trust: ActorTrustStore, limits: ActorAuthenticationLimits,
        configuration: RoomRuntimeConfiguration, callerIncarnation: UUID = UUID()) {
        self.init(system: system, signer: signer, trust: trust, limits: limits,
            configuration: configuration, callerIncarnation: callerIncarnation, localPort: nil)
    }
    init(system: IMActorSystem, signer: ActorSigningIdentity,
        trust: ActorTrustStore, limits: ActorAuthenticationLimits,
        configuration: RoomRuntimeConfiguration, callerIncarnation: UUID = UUID(),
        localPort: RoomLocalPort?) {
        self.system = system
        self.localInbound = localPort?.inbound
        self.callerIncarnation = callerIncarnation
        let directory = RoomClusterDirectory()
        self.directory = directory
        let budget = RoomClusterBudget(configuration: configuration, maximumSessions: limits.maximumSessions)
        self.control = RoomClusterDirectoryControl(directory: directory, maximumPeers: limits.maximumSessions,
            join: { system.connect(host: $0.address, port: $0.port) }, factory: { hostID in
                RoomClusterPeer(system: system, signer: signer, trust: trust, limits: limits,
                    configuration: configuration, callerIncarnation: callerIncarnation,
                    localPort: localPort, stableHostID: hostID, budget: budget)
            })
    }
    public func register(_ descriptor: RoomClusterHostDescriptor) async throws {
        try await control.install(descriptor, join: true)
    }
    public func installDiscovered(_ descriptor: RoomClusterHostDescriptor) async throws {
        try await control.install(descriptor, join: false)
    }
    package func routingSnapshot() -> RoomClusterRoutingSnapshot { directory.routingSnapshot() }
    package func resolvePolicyHost(hostID: ActorHostID, endpoint: String) throws -> ActorHostIdentity {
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
    public func retiredIdentityIsDrained(_ host: ActorHostIdentity) async -> Bool {
        guard let peer = directory.inspectionPeer(for: host.hostID) else { return true }
        return await peer.retiredIdentityIsDrained(host)
    }
    public func suspendUnreachableHost(_ host: ActorHostIdentity) async -> Bool {
        await control.suspend(host)
    }
    package func fixedCore(_ id: ActorHostID) throws -> ActorHostIdentity {
        let snapshot = directory.routingSnapshot()
        guard snapshot.accepting, let descriptor = snapshot.descriptors[id], descriptor.isHealthy,
              !snapshot.suspended.contains(descriptor.identity) else { throw RoomCallFailure.notAccepted(.unavailable) }
        return descriptor.identity
    }

    package func commands(core id: ActorHostID) -> RoomCoreCommands {
        .init(call: { [self] request, principal, deadline in
            let host = try fixedCore(id)
            return try await directory.peer(for: host).call(request, on: host, principal: principal, deadline: deadline)
        }, read: { [self] queries, deadline in
            let host = try fixedCore(id)
            return try await directory.peer(for: host).recover(queries, on: host, deadline: deadline)
        })
    }

    package func forwardPair(_ pair: ActorForwardPairWire, core id: ActorHostID,
                             deadline: ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire {
        let host = try fixedCore(id)
        return try await directory.peer(for: host).forwardPair(pair, on: host, deadline: deadline)
    }

    package func policyPressure(endpoint: String, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> PolicyDirectoryPressure {
        try await directory.peer(for: host).policyPressure(endpoint: endpoint, on: host, deadline: deadline)
    }

    package func mutatePolicy(_ mutation: PolicyMutationWire, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> PolicyMutationReceiptWire {
        let peer = try directory.peer(for: host)
        return try await peer.mutatePolicy(mutation, on: host, deadline: deadline)
    }

    package func policySnapshots(_ request: PolicySnapshotRequestWire, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws -> PolicySnapshotBatchWire {
        let peer = try directory.peer(for: host)
        return try await peer.policySnapshots(request, on: host, deadline: deadline)
    }

    package func releasePolicyInterests(_ request: PolicyInterestReleaseWire, on host: ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws {
        let peer = try directory.peer(for: host)
        try await peer.releasePolicyInterests(request, on: host, deadline: deadline)
    }
    package func updatePolicySnapshot(_ request: PolicySnapshotUpdateWire, on host: ActorHostIdentity,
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

    public func callMetricsSnapshot() async -> RoomTransportCallMetricsSnapshot {
        var snapshots: [RoomTransportCallMetricsSnapshot] = []
        for peer in directory.allPeers() { snapshots.append(await peer.callMetricsSnapshot()) }
        var stages: [RoomTransportRecoveryStage: RoomTransportRecoveryStageSnapshot] = [:]
        for stage in RoomTransportRecoveryStage.allCases {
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
        var result = RoomTransportCallMetricsSnapshot(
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
