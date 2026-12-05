@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
@testable import IMServerInfrastructure
import Testing
import Synchronization

@Suite("live presence renewal batching")
struct LivePresenceRenewalBatcherTests {
    @Test("invalid clocks cannot enter or poison a coalesced heartbeat")
    func invalidClockDoesNotEnterBatch() async throws {
        let leases = RecordingRenewalLeases()
        let batcher = LivePresenceRenewalBatcher(leases: leases,
            configuration: .init(maximumBatchSize: 1, maximumDelay: .zero))
        let identity = AuthenticatedConnection(userID: .init(uuid: UUID()), deviceID: .init(uuid: UUID()), capabilityProfile: "base")
        let connectionID = UUID()
        for seconds in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 1e14, -1e14, -1e12] {
            await #expect(throws: LiveActivityStoreError.corruptPersistenceState) {
                try await batcher.renew(identity: identity, connectionID: connectionID, now: Date(timeIntervalSince1970: seconds))
            }
        }
        #expect(await leases.batchSizes().isEmpty)
        let before = await batcher.snapshot()
        #expect(before.submittedRequests == 0 && before.pendingConnections == 0)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let result = try await batcher.renew(identity: identity, connectionID: connectionID, now: now)
        #expect(result.outcome == .accepted(expiresAt: now.addingTimeInterval(90)))
        #expect(await leases.batchSizes() == [1])
    }

    @Test("concurrent heartbeats share bounded renewal calls")
    func coalescesConcurrentHeartbeats() async throws {
        let leases = RecordingRenewalLeases()
        let batcher = LivePresenceRenewalBatcher(
            leases: leases,
            configuration: .init(maximumBatchSize: 16, maximumDelay: .milliseconds(20))
        )
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let accepted = try await withThrowingTaskGroup(of: Bool.self) { group in
            for index in 1...64 {
                group.addTask {
                    let identity = try AuthenticatedConnection(
                        userID: .init(String(format: "00000000-0000-0000-0001-%012d", index)),
                        deviceID: .init(String(format: "00000000-0000-0000-0002-%012d", index)),
                        capabilityProfile: "base"
                    )
                    let refresh = try await batcher.renew(
                        identity: identity,
                        connectionID: UUID(
                            uuidString: String(format: "00000000-0000-0000-0003-%012d", index)
                        )!,
                        now: now
                    )
                    guard case .accepted = refresh.outcome else { return false }
                    return refresh.allowsOnlinePresence
                }
            }
            var results: [Bool] = []
            for try await result in group { results.append(result) }
            return results
        }

        #expect(accepted.count == 64)
        #expect(accepted.allSatisfy { $0 })
        let calls = await leases.batchSizes()
        #expect(calls.reduce(0, +) == 64)
        #expect(calls.count < 64)
        #expect(calls.max() ?? 0 > 1)
        #expect(calls.allSatisfy { $0 <= 16 })
        #expect(await leases.singletonRenewalCalls() == 0)
        let snapshot = await batcher.snapshot()
        #expect(snapshot.submittedRequests == 64)
        #expect(snapshot.executedBatches == UInt64(calls.count))
        #expect(snapshot.failedBatches == 0)
        #expect(snapshot.pendingConnections == 0)
    }

    @Test("actual batches retain the slot after caller cancellation and repeated shutdown drains them")
    func cancelledActualBatchStillDrains() async throws {
        let leases = RecordingRenewalLeases(block: true)
        let batcher = LivePresenceRenewalBatcher(leases: leases,
            configuration: .init(maximumBatchSize: 1, maximumDelay: .zero), maximumPendingConnections: 2)
        let identity = AuthenticatedConnection(userID: .init(uuid: UUID()), deviceID: .init(uuid: UUID()), capabilityProfile: "base")
        let actual = Task { try await batcher.renew(identity: identity, connectionID: UUID(), now: Date()) }
        let bound = ContinuousClock.now + .seconds(2)
        while await leases.batchSizes().isEmpty {
            guard ContinuousClock.now < bound else { throw CancellationError() }
            await Task.yield()
        }
        actual.cancel()
        let queuedID = UUID()
        #expect(await batcher.enqueue(identity: identity, connectionID: queuedID, now: Date(), completion: { _ in }))
        #expect(await batcher.enqueue(identity: identity, connectionID: queuedID, now: Date(), completion: { _ in }))
        #expect(await batcher.snapshot().pendingConnections == 1)
        #expect(await leases.batchSizes() == [1])
        let state = RenewalDrainResult()
        let shutdown = Task { await batcher.finish(); state.mark() }
        let repeated = Task { await batcher.finish() }
        await Task.yield()
        #expect(!state.completed)
        #expect(await leases.batchSizes() == [1])
        await leases.release()
        _ = try await actual.value
        await shutdown.value; await repeated.value
        #expect(state.completed)
        #expect(await batcher.snapshot().pendingConnections == 0)
        #expect(!(await batcher.enqueue(identity: identity, connectionID: UUID(), now: Date(), completion: { _ in })))
    }

    @Test("a store that omits a renewal fails that connection closed")
    func missingRenewalFailsClosed() async throws {
        let leases = RecordingRenewalLeases(omitResults: true)
        let batcher = LivePresenceRenewalBatcher(
            leases: leases,
            configuration: .init(maximumBatchSize: 1, maximumDelay: .zero)
        )
        let identity = try AuthenticatedConnection(
            userID: .init("00000000-0000-0000-0000-000000000001"),
            deviceID: .init("00000000-0000-0000-0000-000000000002"),
            capabilityProfile: "base"
        )
        let refresh = try await batcher.renew(
            identity: identity,
            connectionID: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
            now: Date()
        )

        #expect(refresh.outcome == .rejected)
        #expect(!refresh.allowsOnlinePresence)
    }
}

private actor RecordingRenewalLeases: LivePresenceLeaseManaging {
    func admitConnectionRefresh(identity: AuthenticatedConnection, connectionID: UUID,
        publicationSuppressed: Bool, policy: AuthenticatedConnectionAdmissionPolicy, now: Date) async throws -> LivePresenceLeaseRefresh {
        try await fixtureAdmitConnectionRefresh(store: self, identity: identity, connectionID: connectionID,
            publicationSuppressed: publicationSuppressed, policy: policy, now: now)
    }

    private let omitResults: Bool
    private var blocked: Bool
    private var gate: CheckedContinuation<Void, Never>?
    private var batches: [Int] = []
    private var singletonCalls = 0

    init(omitResults: Bool = false, block: Bool = false) {
        self.blocked = block
        self.omitResults = omitResults
    }

    func setPresencePublication(identity: AuthenticatedConnection, connectionID: UUID,
        suppressed: Bool, now: Date) throws -> PresencePublicationLeaseObservation {
        Issue.record("Renewing a lease must not change publication policy")
        throw CancellationError()
    }

    func admitConnection(
        identity _: AuthenticatedConnection,
        connectionID _: UUID,
        publicationSuppressed _: Bool,
        policy _: AuthenticatedConnectionAdmissionPolicy,
        now: Date
    ) -> AuthenticatedConnectionLeaseOutcome {
        .accepted(expiresAt: now.addingTimeInterval(90))
    }

    func renewConnection(
        identity _: AuthenticatedConnection,
        connectionID _: UUID,
        now: Date
    ) -> AuthenticatedConnectionLeaseOutcome {
        singletonCalls += 1
        return .accepted(expiresAt: now.addingTimeInterval(90))
    }

    func renewConnections(
        _ requests: [LivePresenceLeaseRenewalRequest]
    ) async -> [UUID: LivePresenceLeaseRefresh] {
        batches.append(requests.count)
        if blocked { await withCheckedContinuation { gate = $0 } }
        guard !omitResults else { return [:] }
        return Dictionary(uniqueKeysWithValues: requests.map { request in
            (
                request.connectionID,
                .init(
                    outcome: .accepted(expiresAt: request.now.addingTimeInterval(90)),
                    allowsOnlinePresence: true
                )
            )
        })
    }

    func removePresence(
        identity _: AuthenticatedConnection,
        connectionID _: UUID,
        now _: Date
    ) -> Bool { false }

    func allowsOnlinePresence(userID _: UserID) -> Bool { true }
    func release() { blocked = false; gate?.resume(); gate = nil }
    func batchSizes() -> [Int] { batches }
    func singletonRenewalCalls() -> Int { singletonCalls }
}

private final class RenewalDrainResult: Sendable {
    private let state = Mutex(false)
    func mark() { state.withLock { $0 = true } }
    var completed: Bool { state.withLock { $0 } }
}
