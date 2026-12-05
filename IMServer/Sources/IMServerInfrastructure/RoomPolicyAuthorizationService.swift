import Foundation
import FluentKit
import IMActorContracts
import IMServerApplication
import IMCore

private func currentPolicySnapshot(
    sender: UUID, recipient: UUID?, recipientReplyConfirmed: Bool,
    cachedRead: @escaping @Sendable ([PolicyAuthorizationScope]) async throws -> [PolicyFactsSnapshot]?,
    read: @escaping @Sendable ([PolicyAuthorizationScope]) async throws -> [PolicyFactsSnapshot],
    metrics: SendOperationBatchMetrics?
) async throws -> CurrentRoomPolicySnapshot {
    let scopes: [PolicyAuthorizationScope] = recipient.map { [.account(sender), .account($0), .pair(sender, $0)] } ?? [.account(sender)]
    let states = try await measureSendOperationStage(.policyOwnerState, metrics: metrics) {
        let trace = SendPathTrace.current
        let probeStartedAt = ContinuousClock.now
        var states = try await measureSendOperationStage(.policyOwnerMemoryProbe, metrics: metrics) { try await cachedRead(scopes) }
        trace?.record("policy_cache_probe", from: probeStartedAt)
        trace?.mark(states == nil ? "policy_cache_miss" : "policy_cache_hit")
        metrics?.recordPolicyMemoryEvent(states == nil ? .snapshotProbeMiss : .snapshotProbeHit)
        if states == nil {
            let startedAt = ContinuousClock.now
            states = try await read(scopes)
            trace?.record("policy_missing_read", from: startedAt)
        }
        var result = states!
        if let recipient {
            guard let relationship = result.first(where: { $0.scope == PolicyAuthorizationScope.pair(sender, recipient).canonical }),
                  case .pair(let pair) = relationship.facts else { throw PolicyAuthorizationLifecycleError.invalidTarget }
            let ordinaryAccounts = result.filter { snapshot in
                guard case .account(let account) = snapshot.facts else { return false }
                return account.specialKind == nil
            }.count == 2
            if !pair.isFriend && !(recipientReplyConfirmed && ordinaryAccounts) {
                let stranger: [PolicyAuthorizationScope] = [.stranger(recipient)]
                let startedAt = ContinuousClock.now
                if let cached = try await cachedRead(stranger) {
                    trace?.mark("policy_stranger_hit")
                    result += cached
                } else {
                    trace?.mark("policy_stranger_miss")
                    result += try await read(stranger)
                }
                trace?.record("policy_stranger_read", from: startedAt)
            }
        }
        return result
    }
    if let recipient { return try .direct(pair: .init(sender: sender, recipient: recipient), snapshots: states, recipientReplyConfirmed: recipientReplyConfirmed) }
    return try .account(sender: sender, snapshots: states)
}

/// Composition capability: policy facts and executing permits stay private to
/// Infrastructure. Install only after policy routing and writers are cut over.
package final class RoomPolicyAuthorizationService: Sendable {
    private let directory: PostgresRoomPolicyAuthorizationDirectory

    private let prefetch: DirectRoomPolicyPrefetch?

    init(directory: PostgresRoomPolicyAuthorizationDirectory, prefetch: DirectRoomPolicyPrefetch? = nil) {
        self.directory = directory
        self.prefetch = prefetch
    }

    package var endpoint: String { directory.endpoint }

    package convenience init(roomDatabase: any Database,
        policyOwners: PostgresRemotePolicyOwners, locator: RoomPolicyEndpointLocator, maximumRooms: Int,
        prefetchDirectRooms: Bool = false,
        roomPreparationAdmission: DatabaseWorkAdmissionController? = nil,
        sendOperationMetrics: SendOperationBatchMetrics? = nil) {
        self.init(roomDatabase: roomDatabase, policyOwners: policyOwners,
            endpoint: locator.encoded, maximumRooms: maximumRooms, prefetchDirectRooms: prefetchDirectRooms,
            roomPreparationAdmission: roomPreparationAdmission, sendOperationMetrics: sendOperationMetrics)
    }

    package convenience init(roomDatabase: any Database,
        policyOwners: PostgresRemotePolicyOwners, endpoint: String, maximumRooms: Int,
        prefetchDirectRooms: Bool = false,
        roomPreparationAdmission: DatabaseWorkAdmissionController? = nil,
        sendOperationMetrics: SendOperationBatchMetrics? = nil) {
        let prefetch = prefetchDirectRooms ? DirectRoomPolicyPrefetch { lower, higher in
            _ = try await policyOwners.registrationSnapshots(scopes: [.account(lower), .account(higher), .pair(lower, higher)])
        } : nil
        self.init(directory: .init(database: roomDatabase, endpoint: endpoint, maximumRooms: maximumRooms,
            databaseWorkAdmission: roomPreparationAdmission, currentLoader: { _, sender, recipient, replied in
                try await currentPolicySnapshot(sender: sender, recipient: recipient,
                    recipientReplyConfirmed: replied,
                    cachedRead: { try await policyOwners.cachedSnapshots(scopes: $0) },
                    read: { try await policyOwners.registrationSnapshots(scopes: $0) },
                    metrics: sendOperationMetrics)
            }), prefetch: prefetch)
    }

    package convenience init(roomDatabase: any Database,
        policyOwners: PostgresPolicyOwnerDirectory, endpoint: String, maximumRooms: Int,
        roomPreparationAdmission: DatabaseWorkAdmissionController? = nil,
        sendOperationMetrics: SendOperationBatchMetrics? = nil) {
        self.init(directory: .init(database: roomDatabase, endpoint: endpoint, maximumRooms: maximumRooms,
            databaseWorkAdmission: roomPreparationAdmission, currentLoader: { _, sender, recipient, replied in
                try await currentPolicySnapshot(sender: sender, recipient: recipient,
                    recipientReplyConfirmed: replied,
                    cachedRead: { try await policyOwners.cachedSnapshots(scopes: $0) },
                    read: { try await policyOwners.registrationSnapshots(scopes: $0) },
                    metrics: sendOperationMetrics)
            }))
    }

    package func prepareOwnerBatches(store: PostgresMessageSendOperationStore,
        requests: [MessageSendPreparationRequest],
        now: @escaping @Sendable () -> Date) async throws
        -> [Result<PreparedMessageSendBatch, any Error>] {
        try await store.prepareOwnerBatches(requests, policyDirectory: directory,
            now: now)
    }

    package func prepareOwnerPolicyInput(store: PostgresMessageSendOperationStore,
        input: OwnerMessageSendPreparationInput) async throws -> PreparedMessageSendBatch {
        try await store.prepareOwnerPolicyInput(input, policyDirectory: directory)
    }

    /// Only trusted forward workflows call this boundary. Their actual room
    /// transaction still validates source/inbox authority and exact command.
    func executeForward<Value: Sendable>(command: SendMessageCommand, token: RoomActivationToken,
        operation: @escaping @Sendable (RoomPolicyExecution) async throws -> Value) async throws -> Value {
        guard command.forwardedFrom != nil, let sender = command.senderUserID.uuidValue,
              command.roomID == token.roomID else { throw PolicyAuthorizationLifecycleError.invalidRequest }
        let registry = try await directory.registry(token: token)
        let runtime = try await registry.runtime(sender: sender, token: token)
        let preparation = try await runtime.prepareBatch(commands: [command],
            callerDeadline: RoomSQLDeadline.boundedTransactionDeadline(), trustedForward: true)
        return try await runtime.executePreparedBatch(preparation, operation: operation)
    }

    package func installRoomInitialization(_ initialization: RoomSendInitialization) async throws {
        try await directory.install(initialization)
        if initialization.kind == "direct", let pair = initialization.directState {
            prefetch?.offer(pair.lower, pair.higher)
        }
    }

    package func retire(token: RoomActivationToken) async { await directory.retire(token: token) }
    package func shutdown() async {
        prefetch?.stop()
        await directory.shutdown()
        await prefetch?.join()
    }
}

/// Reads the existing versioned account and pair snapshots after a direct room
/// restores. Foreground sends still validate current policy and commit normally.
final class DirectRoomPolicyPrefetch: Sendable {
    private let pending: AsyncStream<(UUID, UUID)>.Continuation
    private let worker: Task<Void, Never>

    init(maximumPending: Int = 1_024, read: @escaping @Sendable (UUID, UUID) async throws -> Void) {
        let work = AsyncStream<(UUID, UUID)>.makeStream(bufferingPolicy: .bufferingOldest(maximumPending))
        pending = work.continuation
        worker = Task.detached(priority: .utility) {
            for await (lower, higher) in work.stream {
                guard !Task.isCancelled else { break }
                // Failed or dropped hints are loaded on the ordinary send path.
                try? await read(lower, higher)
            }
        }
    }

    func offer(_ lower: UUID, _ higher: UUID) { pending.yield((lower, higher)) }

    func stop() {
        pending.finish()
        worker.cancel()
    }

    func join() async { await worker.value }

    deinit {
        pending.finish()
        worker.cancel()
    }
}
