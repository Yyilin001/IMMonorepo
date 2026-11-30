import IMV2RoomPlacementTestSupport
import Foundation
import IMV2ActorCluster
import IMV2ActorContracts
import IMV2ActorRuntime
@testable import IMV2ServerInfrastructure

/// In-process placement for business tests that simulate multiple room owners.
final class V2NativePlacementTestControl: Sendable {
    private let shardID: String
    private let log: TestPlacementLog

    private init(shardID: String, log: TestPlacementLog) {
        self.shardID = shardID
        self.log = log
    }

    static func open(host: V2ActorHostIdentity, shardID: String) async throws -> V2NativePlacementTestControl {
        try await open(hosts: [host], initialHost: host, shardID: shardID)
    }

    static func open(hosts: [V2ActorHostIdentity], initialHost: V2ActorHostIdentity,
                     shardID: String, partitionOwners: [V2ActorHostIdentity]? = nil) async throws -> V2NativePlacementTestControl {
        let owners = partitionOwners ?? [initialHost]
        guard !hosts.isEmpty, hosts.count <= 64, hosts.contains(initialHost),
              Set(hosts.map(\.hostID)).count == hosts.count,
              !owners.isEmpty, owners.count <= 4096, owners.allSatisfy({ hosts.contains($0) }) else {
            throw V2ActorPlacementError.invalidConfiguration
        }
        let retired = UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))
        let initial = try V2ActorPlacementSnapshot(clusterID: UUID(), revision: 1, slots: owners.map { owner in
            .init(owner: .init(host: .init(hostID: owner.hostID, incarnationID: retired), epoch: 1),
                  transfer: nil, retired: true)
        }, hosts: hosts.map { .init(host: .init(hostID: $0.hostID, incarnationID: retired), retired: true) })
        return .init(shardID: shardID, log: TestPlacementLog(initial))
    }

    func register(_ identity: V2ActorHostIdentity, shard: String) async throws -> V2RoomActorPlacementRuntime {
        guard shard == shardID else { throw V2ActorPlacementError.invalidConfiguration }
        let runtime = try V2RoomActorPlacementRuntime(logs: [shard: log], snapshots: [shard: await log.load()])
        try await runtime.register(identity, shards: [shard])
        return runtime
    }

    func snapshot() async throws -> V2ActorPlacementSnapshot {
        await log.load()
    }

    /// Only the network boundary is direct in business integration fixtures.
    /// Both processes share this durable quorum and the production coordinator
    /// must wait for the old physical Host before publishing the successor.
    func transfer<Request: Sendable, Response: Sendable>(from host: V2RoomActivationHost<Request, Response>,
        placement: V2RoomActorPlacementRuntime, to successor: V2ActorHostIdentity,
        deadline: ContinuousClock.Instant) async throws {
        let current = await log.load()
        let coordinator = V2ActorPlacementCoordinator(log: log, directory: .init(snapshot: current),
            authorizeSuccessor: { [log] identity in
                guard .now < deadline,
                      await log.load().registration(for: identity.hostID) == .init(host: identity, retired: false) else {
                    throw V2ActorPlacementError.staleOwner
                }
            }, drain: { [shardID] snapshot, partition in
                try await placement.drainPlacement(snapshot, shard: shardID, partition: partition,
                    host: host, deadline: deadline)
            })
        _ = try await coordinator.transfer(partition: 0, expected: current.slots[0].owner,
            successor: successor, transferID: UUID())
        try await placement.refresh()
    }

    func close() async throws {}
}

private actor TestPlacementLog: V2ActorPlacementLog {
    private struct Key: Hashable {
        let requestID: UUID
        let kind: Int
    }

    private var machine: V2ActorPlacementStateMachine
    private var receipts: [Key: (command: V2ActorPlacementCommand, snapshot: V2ActorPlacementSnapshot)] = [:]

    init(_ snapshot: V2ActorPlacementSnapshot) { machine = .init(snapshot: snapshot) }

    func load() -> V2ActorPlacementSnapshot { machine.snapshot }

    func append(_ command: V2ActorPlacementCommand, evidence: V2ActorPlacementCommandEvidence,
                expected: V2ActorPlacementSnapshot, requestID: UUID, originRevision: UInt64) throws -> V2ActorPlacementSnapshot {
        let key = Key(requestID: requestID, kind: command.logKind)
        if let receipt = receipts[key] {
            guard receipt.command == command else { throw V2ActorPlacementError.invalidTransition }
            return receipt.snapshot
        }
        guard machine.snapshot == expected else { throw V2ActorPlacementError.staleRevision }
        try machine.apply(command, revision: expected.revision + 1)
        receipts[key] = (command, machine.snapshot)
        return machine.snapshot
    }
}

func withNativePlacementTestControl<Value: Sendable>(host: V2ActorHostIdentity, shardID: String,
    _ body: (V2NativePlacementTestControl) async throws -> Value) async throws -> Value {
    try await withNativePlacementTestControl(hosts: [host], initialHost: host, shardID: shardID, body)
}

func withNativePlacementTestControl<Value: Sendable>(hosts: [V2ActorHostIdentity], initialHost: V2ActorHostIdentity,
    shardID: String, _ body: (V2NativePlacementTestControl) async throws -> Value) async throws -> Value {
    let control = try await V2NativePlacementTestControl.open(hosts: hosts, initialHost: initialHost, shardID: shardID)
    let value: Value
    do { value = try await body(control) }
    catch { try? await control.close(); throw error }
    try await control.close()
    return value
}
