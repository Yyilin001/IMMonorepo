import Foundation
import Synchronization
import IMActorContracts

/// Published values have no mutable session or RPC lifecycle state.
package struct RoomClusterRoutingSnapshot: Sendable {
    let accepting: Bool
    let descriptors: [ActorHostID: RoomClusterHostDescriptor]
    let suspended: Set<ActorHostIdentity>

    package func healthyHostIDs() -> Set<ActorHostID> {
        guard accepting else { return [] }
        return Set(descriptors.values.filter { $0.isHealthy && !suspended.contains($0.identity) }
            .map { $0.identity.hostID })
    }

    package func resolvePolicyHost(hostID: ActorHostID, endpoint: String) throws -> ActorHostIdentity {
        guard accepting else { throw RoomCallFailure.notAccepted(.retired) }
        guard let descriptor = descriptors[hostID], descriptor.isHealthy,
              descriptor.accessibleShardIDs.contains(endpoint), !suspended.contains(descriptor.identity) else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        return descriptor.identity
    }

    package func resolveCoreHost(hostID: ActorHostID, shardID: String) throws -> ActorHostIdentity {
        guard accepting else { throw RoomCallFailure.notAccepted(.retired) }
        guard let descriptor = descriptors[hostID], descriptor.isHealthy,
              descriptor.accessibleShardIDs.contains(shardID), !suspended.contains(descriptor.identity) else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        return descriptor.identity
    }

}

/// Lock scopes only capture/publish values; never run callbacks or suspend.
final class RoomClusterDirectory: Sendable {
    private struct State: Sendable {
        var accepting = true
        var descriptors: [ActorHostID: RoomClusterHostDescriptor] = [:]
        var suspended: Set<ActorHostIdentity> = []
        var peers: [ActorHostID: RoomClusterPeer] = [:]
    }
    private let state = Mutex(State())
    func routingSnapshot() -> RoomClusterRoutingSnapshot {
        state.withLock { .init(accepting: $0.accepting, descriptors: $0.descriptors, suspended: $0.suspended) }
    }
    func peer(for host: ActorHostIdentity) throws -> RoomClusterPeer {
        try state.withLock {
            guard $0.accepting else { throw RoomCallFailure.notAccepted(.retired) }
            guard let peer = $0.peers[host.hostID] else { throw RoomCallFailure.notAccepted(.unavailable) }
            // Exact old identities are checked by the Peer, including pinned cleanup.
            return peer
        }
    }
    func inspectionPeer(for id: ActorHostID) -> RoomClusterPeer? { state.withLock { $0.peers[id] } }
    func allPeers() -> [RoomClusterPeer] { state.withLock { Array($0.peers.values) } }
    func publish(_ descriptor: RoomClusterHostDescriptor, peer: RoomClusterPeer, suspended: Bool) {
        state.withLock {
            guard $0.accepting else { return }
            $0.descriptors[descriptor.identity.hostID] = descriptor
            $0.peers[descriptor.identity.hostID] = peer
            $0.suspended = $0.suspended.filter { $0.hostID != descriptor.identity.hostID }
            if suspended { $0.suspended.insert(descriptor.identity) }
        }
    }
    func suspend(_ host: ActorHostIdentity) {
        state.withLock { if $0.descriptors[host.hostID]?.identity == host { $0.suspended.insert(host) } }
    }
    func close() { state.withLock { $0.accepting = false } }
}

/// Discovery updates are rare; serialize replacements per stable host while other hosts progress.
actor RoomClusterDirectoryControl {
    private let directory: RoomClusterDirectory
    private let maximumPeers: Int
    private let join: @Sendable (RoomClusterHostDescriptor) -> Void
    private let factory: @Sendable (ActorHostID) -> RoomClusterPeer
    private var accepting = true
    private var peers: [ActorHostID: RoomClusterPeer] = [:]
    private var updates: [ActorHostID: (UUID, Task<Void, any Error>)] = [:]
    init(directory: RoomClusterDirectory, maximumPeers: Int,
        join: @escaping @Sendable (RoomClusterHostDescriptor) -> Void,
        factory: @escaping @Sendable (ActorHostID) -> RoomClusterPeer) {
        self.directory = directory; self.maximumPeers = maximumPeers
        self.join = join; self.factory = factory
    }
    func install(_ descriptor: RoomClusterHostDescriptor, join shouldJoin: Bool) async throws {
        guard accepting else { throw RoomCallFailure.notAccepted(.retired) }
        let id = descriptor.identity.hostID
        let peer: RoomClusterPeer
        if let existing = peers[id] { peer = existing }
        else {
            guard peers.count < maximumPeers else { throw RoomCallFailure.notAccepted(.overloaded) }
            peer = factory(id); peers[id] = peer
        }
        let previous = updates[id]?.1, ticket = UUID()
        let task = Task {
            _ = await previous?.result
            try await peer.installPublished(descriptor, directory: directory)
        }
        updates[id] = (ticket, task)
        do { try await task.value }
        catch {
            if updates[id]?.0 == ticket { updates[id] = nil }
            throw error
        }
        guard accepting else { throw RoomCallFailure.notAccepted(.retired) }
        if updates[id]?.0 == ticket {
            updates[id] = nil
        }
        if shouldJoin { join(descriptor) }
    }
    func suspend(_ host: ActorHostIdentity) async -> Bool {
        directory.suspend(host)
        guard let peer = peers[host.hostID] else { return false }
        return await peer.suspendPublished(host, directory: directory)
    }
    func stop() async {
        accepting = false
        directory.close()
        let pending = updates.values.map { $0.1 }
        for task in pending { _ = await task.result }
        for peer in peers.values { await peer.stop() }
    }
}
