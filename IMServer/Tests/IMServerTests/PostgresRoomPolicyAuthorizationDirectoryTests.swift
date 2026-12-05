import Foundation
import IMActorContracts
import IMCore
@testable import IMServerApplication
@testable import IMServerInfrastructure
import Testing

@Suite("room policy activation directory", .serialized, .timeLimit(.minutes(2)))
struct PostgresRoomPolicyAuthorizationDirectoryTests {
    @Test("policy shutdown still joins a cancelled caller's in-progress snapshot load")
    func shutdownDrainsInlineSnapshotLoad() async throws {
        let gate = CreationGate()
        let authorization = PostgresRoomPolicyAuthorization(activation: try token(), sender: UUID(),
            recipient: nil, currentLoader: {
                await gate.hold()
                try Task.checkCancellation()
                throw PolicyAuthorizationLifecycleError.invalidRequest
            })
        let loading = Task { try await authorization.warm() }
        var closing: Task<Void, Never>?
        do {
            try await eventually { await gate.calls == 1 }
            loading.cancel()
            closing = Task { await authorization.shutdown() }
            try await eventually { await authorization.pressure().closed }
            #expect(await authorization.pressure().loading)
            await gate.release()
            await #expect(throws: CancellationError.self) { try await loading.value }
            await closing?.value
            #expect(await authorization.pressure().loading == false)
        } catch {
            await gate.release()
            _ = await loading.result
            await closing?.value
            throw error
        }
    }

    @Test("initialized registry references are shared by concurrent readers and close atomically")
    func initializedReferencesAndShutdown() async throws {
        let token = try token()
        let registry = PostgresRoomPolicyAuthorizationRegistry(activation: token, endpoint: "room-b",
            currentLoader: { _, _ in throw PolicyAuthorizationLifecycleError.invalidRequest })
        let directory = PostgresRoomPolicyAuthorizationDirectory(endpoint: "room-b", maximumRooms: 1,
            factory: { _ in
                Issue.record("Initialized registry unexpectedly entered cold creation")
                return registry
            }, initializedFactory: { _ in registry })
        try await directory.install(.init(token: token, kind: "group", directState: nil))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<128 {
                group.addTask {
                    let found = try await directory.registry(token: token)
                    #expect(found === registry)
                }
            }
            try await group.waitForAll()
        }
        #expect(await directory.pressure().creations == 0)
        await directory.shutdown()
        #expect(await registry.pressure().closed)
        await #expect(throws: PolicyAuthorizationLifecycleError.closed) {
            try await directory.registry(token: token)
        }
    }

    @Test("cancelled creation keeps capacity, completed creation coalesces, and stale retirement cannot close a replacement")
    func creationAndReplacement() async throws {
        let gate = CreationGate(), token = try token(), participants = (UUID(), UUID())
        let directory = makeDirectory(participants: participants, gate: gate)
        await #expect(throws: RoomCallFailure.notAccepted(.deadlineExceeded)) {
            try await RoomSQLDeadline.withDeadline(.now - .seconds(1)) { try await directory.registry(token: token) }
        }
        #expect(await gate.calls == 0)
        #expect(await directory.pressure().creations == 0)
        let callerDeadline = ContinuousClock.now + .seconds(5)
        let first = Task {
            try await RoomSQLDeadline.withDeadline(callerDeadline) { try await directory.registry(token: token) }
        }
        do {
            try await eventually { await gate.calls == 1 }
            #expect(await gate.deadline == callerDeadline)
            first.cancel()
            #expect(await directory.pressure().creations == 1)
            await #expect(throws: PolicyAuthorizationLifecycleError.busy) {
                try await directory.registry(token: self.token())
            }
            let replacement = RoomActivationToken(roomID: token.roomID, owner: token.owner,
                activationEpoch: token.activationEpoch,
                host: .init(hostID: token.host.hostID, incarnationID: UUID()))
            await #expect(throws: PolicyAuthorizationLifecycleError.ownerChanged) {
                try await directory.registry(token: replacement)
            }
            let second = Task { try await directory.registry(token: token) }
            await gate.release()
            let registry = try await second.value
            #expect(try await directory.registry(token: token) === registry)
            #expect(await gate.calls == 1)
            await #expect(throws: CancellationError.self) { try await first.value }
            await directory.retire(token: token)
            #expect(await registry.pressure().closed)
            #expect(await directory.pressure().rooms == 0)
            let new = try await directory.registry(token: replacement)
            #expect(new !== registry)
            await directory.retire(token: token)
            #expect(await new.pressure().closed == false)
            #expect(await directory.pressure().rooms == 1)
            await directory.shutdown()
            #expect(await new.pressure().closed)
            #expect(await directory.pressure().rooms == 0)
        } catch {
            await gate.release(); _ = await first.result; await directory.shutdown(); throw error
        }
    }

    @Test("retirement during creation seals ingress and joins the actual creation before freeing the slot")
    func retireDuringCreation() async throws {
        let gate = CreationGate(), token = try token()
        let directory = makeDirectory(participants: (UUID(), UUID()), gate: gate)
        let loading = Task { try await directory.registry(token: token) }
        var retiring: Task<Void, Never>?
        do {
            try await eventually { await gate.calls == 1 }
            retiring = Task { await directory.retire(token: token) }
            try await eventually { await directory.pressure().retiring == 1 }
            #expect(await directory.pressure().rooms == 1)
            #expect(await directory.pressure().creations == 1)
            await #expect(throws: PolicyAuthorizationLifecycleError.closed) {
                try await directory.registry(token: token)
            }
            await #expect(throws: PolicyAuthorizationLifecycleError.busy) {
                try await directory.registry(token: self.token())
            }
            await gate.release()
            await #expect(throws: PolicyAuthorizationLifecycleError.closed) { try await loading.value }
            await retiring?.value
            #expect(await directory.pressure().rooms == 0)
            #expect(await directory.pressure().creations == 0)
            await directory.shutdown()
        } catch {
            await gate.release(); _ = await loading.result; _ = await retiring?.result
            await directory.shutdown(); throw error
        }
    }

    private func makeDirectory(participants: (UUID, UUID), gate: CreationGate)
        -> PostgresRoomPolicyAuthorizationDirectory {
        return .init(endpoint: "room-b", maximumRooms: 1, maximumCreations: 1, factory: { token in
            await gate.hold()
            return PostgresRoomPolicyAuthorizationRegistry(activation: token, participants: participants,
                endpoint: "room-b", currentLoader: { _, _ in
                    Issue.record("Unwarmed registry unexpectedly cold-loaded policy")
                    throw PolicyAuthorizationLifecycleError.invalidRequest
                })
        })
    }
    private func token() throws -> RoomActivationToken {
        .init(roomID: .init(uuid: UUID()), owner: try .init(shardID: "room-b", epoch: 0),
            activationEpoch: try .init(1), host: .init(hostID: .init(uuid: UUID()), incarnationID: UUID()))
    }
    private func eventually(_ predicate: @Sendable () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while .now < deadline { if try await predicate() { return }; await Task.yield() }
        throw PolicyAuthorizationLifecycleError.notDrained
    }
}

private actor CreationGate {
    private(set) var calls = 0
    private(set) var deadline: ContinuousClock.Instant?
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() async {
        calls += 1
        deadline = RoomSQLDeadline.current
        guard !released else { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
