import Distributed
import IMActorSystem
import Foundation
import IMActorContracts
import IMActorRuntime
import IMCore
import Synchronization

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
    private let trust: ActorTrustStore
    private let localInbound: RoomClusterInboundService?
    private let directory: RoomClusterDirectory
    private let control: RoomClusterDirectoryControl
    private let peerDiscovery = Mutex<RoomClusterDiscovery?>(nil)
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
        self.trust = trust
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

    /// Starts authenticated discovery for remote Core peers (used by a Core host in a multi-Core cluster).
    package func startPeerDiscovery(_ configuration: RoomDiscoveryConfiguration) async {
        let discovery = RoomClusterDiscovery(
            system: system,
            client: self,
            trust: trust,
            configuration: configuration
        )
        let installed = peerDiscovery.withLock { slot -> Bool in
            guard slot == nil else { return false }
            slot = discovery
            return true
        }
        if installed {
            await discovery.start()
        }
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
    package func resolveCoreHost(hostID: ActorHostID, shardID: String) throws -> ActorHostIdentity {
        try routingSnapshot().resolveCoreHost(hostID: hostID, shardID: shardID)
    }
    public func stop() async {
        let discovery = peerDiscovery.withLock { $0 }
        await discovery?.stop()
        await control.stop()
    }
    public func quiesce(deadline: ContinuousClock.Instant) async -> Bool {
        await stop()
        let discovery = peerDiscovery.withLock { slot -> RoomClusterDiscovery? in
            let current = slot
            slot = nil
            return current
        }
        let discoverySettled = await discovery?.quiesce(deadline: deadline) ?? true
        let peersSettled = await withTaskGroup(of: Bool.self) { group in
            for peer in directory.allPeers() { group.addTask { await peer.quiesce(deadline: deadline) } }
            var settled = true
            for await result in group { settled = result && settled }
            return settled
        }
        return discoverySettled && peersSettled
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

    package func commands(
        peerHostByShardID: [String: ActorHostID],
        resolveShardID: @escaping @Sendable (RoomID) async throws -> String
    ) -> RoomCoreCommands {
        @Sendable func resolveTarget(for roomID: RoomID, deadline: ContinuousClock.Instant) async throws -> (hostID: ActorHostID, shardID: String) {
            guard !Task.isCancelled else { throw RoomCallFailure.notAccepted(.cancelled) }
            guard ContinuousClock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            let shardID: String
            do {
                shardID = try await resolveShardID(roomID)
            } catch let failure as RoomCallFailure {
                throw failure
            } catch is CancellationError {
                throw RoomCallFailure.notAccepted(.cancelled)
            } catch {
                if Task.isCancelled { throw RoomCallFailure.notAccepted(.cancelled) }
                if ContinuousClock.now >= deadline { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
                throw RoomCallFailure.notAccepted(.unavailable)
            }
            guard let hostID = peerHostByShardID[shardID] else {
                throw RoomCallFailure.notAccepted(.unavailable)
            }
            return (hostID, shardID)
        }

        return .init(call: { [self] request, principal, deadline in
            let target = try await resolveTarget(for: request.roomID, deadline: deadline)
            let host = try resolveCoreHost(hostID: target.hostID, shardID: target.shardID)
            return try await directory.peer(for: host).call(request, on: host, principal: principal, deadline: deadline)
        }, read: { [self] queries, deadline in
            guard !queries.isEmpty else { return [] }
            guard queries.count <= 100 else {
                throw RoomCallFailure.notAccepted(.invalidRequest)
            }
            let uniqueRoomIDs = Array(Set(queries.map(\.roomID)))
            let resolvedRooms = await withTaskGroup(of: (RoomID, Result<(hostID: ActorHostID, shardID: String), RoomCallFailure>).self) { group in
                for roomID in uniqueRoomIDs {
                    group.addTask {
                        do {
                            return (roomID, .success(try await resolveTarget(for: roomID, deadline: deadline)))
                        } catch let failure as RoomCallFailure {
                            return (roomID, .failure(failure))
                        } catch {
                            return (roomID, .failure(.notAccepted(.unavailable)))
                        }
                    }
                }
                var map: [RoomID: Result<(hostID: ActorHostID, shardID: String), RoomCallFailure>] = [:]
                map.reserveCapacity(uniqueRoomIDs.count)
                for await (roomID, result) in group {
                    map[roomID] = result
                }
                return map
            }

            var outcomes = Array<RoomRecoveryQueryOutcome?>(repeating: nil, count: queries.count)
            var itemsByHost: [ActorHostID: [(index: Int, query: ActorRoomRecoveryItemQuery, shardID: String)]] = [:]
            for (index, query) in queries.enumerated() {
                switch resolvedRooms[query.roomID] {
                case .success(let target):
                    itemsByHost[target.hostID, default: []].append((index: index, query: query, shardID: target.shardID))
                case .failure(let failure):
                    outcomes[index] = .init(query: query, result: .failure(failure))
                case .none:
                    outcomes[index] = .init(query: query, result: .failure(.notAccepted(.unavailable)))
                }
            }

            if !itemsByHost.isEmpty {
                await withTaskGroup(of: [(Int, RoomRecoveryQueryOutcome)].self) { group in
                    for (hostID, hostItems) in itemsByHost {
                        group.addTask { [self] in
                            do {
                                let snapshot = directory.routingSnapshot()
                                guard snapshot.accepting else {
                                    throw RoomCallFailure.notAccepted(.retired)
                                }
                                guard let descriptor = snapshot.descriptors[hostID],
                                      descriptor.isHealthy,
                                      !snapshot.suspended.contains(descriptor.identity),
                                      hostItems.allSatisfy({ descriptor.accessibleShardIDs.contains($0.shardID) })
                                else {
                                    throw RoomCallFailure.notAccepted(.unavailable)
                                }
                                let host = descriptor.identity
                                let peer = try directory.peer(for: host)
                                let subQueries = hostItems.map(\.query)
                                let subResults = try await peer.recover(subQueries, on: host, deadline: deadline)
                                guard subResults.count == hostItems.count else {
                                    throw RoomCallFailure.outcomeUnknown
                                }
                                return zip(hostItems, subResults).map { item, sub in
                                    guard sub.query == item.query else {
                                        return (item.index, RoomRecoveryQueryOutcome(query: item.query, result: .failure(.outcomeUnknown)))
                                    }
                                    return (item.index, sub)
                                }
                            } catch {
                                let failure = error as? RoomCallFailure ?? .outcomeUnknown
                                return hostItems.map { ($0.index, RoomRecoveryQueryOutcome(query: $0.query, result: .failure(failure))) }
                            }
                        }
                    }
                    for await hostResults in group {
                        for (index, outcome) in hostResults {
                            outcomes[index] = outcome
                        }
                    }
                }
            }

            return outcomes.enumerated().map { index, outcome in
                outcome ?? .init(query: queries[index], result: .failure(.outcomeUnknown))
            }
        })
    }

    package func forwardPair(_ pair: ActorForwardPairWire, core id: ActorHostID,
                             deadline: ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire {
        let host = try fixedCore(id)
        return try await directory.peer(for: host).forwardPair(pair, on: host, deadline: deadline)
    }

    package func forwardPair(_ pair: ActorForwardPairWire, core id: ActorHostID, shardID: String,
                             deadline: ContinuousClock.Instant) async throws -> ActorForwardMessageResultWire {
        let host = try resolveCoreHost(hostID: id, shardID: shardID)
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
