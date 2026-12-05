@testable import IMServerApplication
@testable import IMServerContracts
import FluentKit
import FluentPostgresDriver
import Foundation
import IMActorContracts
import IMActorRuntime
import IMCore
@testable import IMServer
@testable import IMServerInfrastructure
import SQLKit
import Testing

@Suite("Room Host concrete restore and retirement against PostgreSQL", .serialized, .timeLimit(.minutes(3)))
struct RoomHostPostgresLifecycleTests {
    @Test("pending concrete restore blocks takeover until physical drain; recovery gets a new epoch",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ACTOR_HOST_G2_DATABASE_IS_DISPOSABLE"] == "1"))
    func pendingRestoreBlocksTakeover() async throws {
        try await withG2HostDatabase { database, _, fixture, identity, placement, control in
            let owner = try RoomDataOwner(shardID: "room-a", epoch: 0)
            let barrier = G2PhaseBarrier(target: roomID)
            let config = try g2RuntimeConfiguration()
            let hosted = try g2Host(database: database, fixture: fixture, identity: identity, placement: placement,
                configuration: config, restoreBarrier: barrier)
            let host = hosted.host
            await host.start()
            do {
                let first = Task {
                    try await host.activate(roomID: roomID, owner: owner, deadline: .now + .seconds(5))
                }
                let old = try await barrier.waitForToken()
                #expect(await host.readyTokens().isEmpty)
                #expect(await host.snapshot().pendingRooms == 1)

                let stoppedEarly = await host.stop(deadline: .now + .milliseconds(60))
                #expect(!stoppedEarly.completed && stoppedEarly.proof == nil)
                #expect(stoppedEarly.remainingRooms == 1)
                let successor = ActorHostIdentity(hostID: identity.hostID, incarnationID: UUID())
                await #expect(throws: TestRoomCoreAdmission.Failure.alreadyRunning) {
                    _ = try await control.acquire(successor, shard: "room-a")
                }
                await g2ExpectFailure(.notAccepted(.retired), first)
                await barrier.open()
                #expect(try await g2StopAndRetire(hosted, placement: placement))
                #expect(await host.readyTokens().isEmpty)
                #expect(await hosted.budget.snapshot().commandCount == 0)

                let nextPlacement = try await control.acquire(successor, shard: "room-a")
                let recoveredHost = try g2Host(database: database, fixture: fixture,
                    identity: successor, placement: nextPlacement, configuration: config,
                    restoreBarrier: barrier)
                await recoveredHost.host.start()
                do {
                    guard case .ready(let recovered) = try await recoveredHost.host.activate(roomID: roomID,
                        owner: owner, deadline: .now + .seconds(5)) else {
                        throw G2TestFailure.recoveryNotReady
                    }
                    #expect(recovered.host == successor && recovered.activationEpoch > old.activationEpoch)
                    try await g2AssertConcreteRecovery(host: recoveredHost.host, token: recovered, room: roomID)
                    #expect(try await g2StopAndRetire(recoveredHost, placement: nextPlacement))
                } catch {
                    _ = try? await g2StopAndRetire(recoveredHost, placement: nextPlacement)
                    throw error
                }
            } catch {
                await barrier.open()
                _ = try? await g2StopAndRetire(hosted, placement: placement)
                throw error
            }
        }
    }

    @Test("one cancelled waiter cannot cancel a shared concrete restore",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ACTOR_HOST_G2_DATABASE_IS_DISPOSABLE"] == "1"))
    func cancelledWaiterSharesRestore() async throws {
        try await withG2HostDatabase { database, _, fixture, identity, placement, control in
            let owner = try RoomDataOwner(shardID: "room-a", epoch: 0)
            let barrier = G2PhaseBarrier(target: roomID)
            let hosted = try g2Host(database: database, fixture: fixture, identity: identity, placement: placement,
                configuration: g2RuntimeConfiguration(), restoreBarrier: barrier)
            let host = hosted.host
            await host.start()
            do {
                let first = Task {
                    try await host.activate(roomID: roomID, owner: owner, deadline: .now + .seconds(5))
                }
                let tokenBeforeReady = try await barrier.waitForToken()
                let second = Task {
                    try await host.activate(roomID: roomID, owner: owner, deadline: .now + .seconds(5))
                }
                try await g2WaitUntil { await host.snapshot().activationWaiters == 2 }
                first.cancel()
                await g2ExpectFailure(.notAccepted(.cancelled), first)
                #expect(await host.snapshot().activationWaiters == 1)
                #expect(await host.readyTokens().isEmpty)
                await barrier.open()
                guard case .ready(let token) = try await second.value else {
                    throw G2TestFailure.recoveryNotReady
                }
                #expect(token == tokenBeforeReady)
                #expect(token.host == identity)
                try await g2AssertConcreteRecovery(host: host, token: token, room: roomID)
                #expect(await host.snapshot().activationWaiters == 0)
                #expect(await hosted.budget.snapshot().commandCount == 0)
                #expect(try await g2StopAndRetire(hosted, placement: placement))
                #expect(await control.currentHost == nil)
            } catch {
                await barrier.open()
                _ = try? await g2StopAndRetire(hosted, placement: placement)
                throw error
            }
        }
    }

    @Test("stalled restore and idle retirement preserve healthy service and exact-token handoff",
          .enabled(if: ProcessInfo.processInfo.environment["IM_ACTOR_HOST_G2_DATABASE_IS_DISPOSABLE"] == "1"))
    func saturatedRestoreAndIdleHandoff() async throws {
        try await withG2HostDatabase { database, sql, fixture, identity, placement, control in
            let hotUUID = UUID(), excessUUID = UUID()
            let hotRoom = RoomID(uuid: hotUUID), excessRoom = RoomID(uuid: excessUUID)
            try await sql.raw("""
                INSERT INTO im.rooms (room_id, room_shard_id, capacity_profile_id)
                VALUES (\(bind: hotUUID), 'room-a', 'standard'),
                       (\(bind: excessUUID), 'room-a', 'standard')
                """).run()
            let owner = try RoomDataOwner(shardID: "room-a", epoch: 0)
            let restoreGate = G2PhaseBarrier(target: hotRoom)
            let closeGate = G2PhaseBarrier(target: hotRoom)
            let hosted = try g2Host(database: database, fixture: fixture, identity: identity, placement: placement,
                configuration: g2RuntimeConfiguration(idleMilliseconds: 800),
                restoreBarrier: restoreGate, closeBarrier: closeGate)
            let host = hosted.host
            await host.start()
            do {
                guard case .ready(let healthy) = try await host.activate(roomID: roomID,
                    owner: owner, deadline: .now + .seconds(5)) else {
                    throw G2TestFailure.recoveryNotReady
                }
                let hot = Task {
                    try await host.activate(roomID: hotRoom, owner: owner,
                        deadline: .now + .seconds(5))
                }
                let hotBeforeReady = try await restoreGate.waitForToken()
                #expect(await host.snapshot().restoringRooms == 1)
                #expect(await host.snapshot().pendingRooms == 1)
                #expect(await host.readyTokens() == [healthy])
                await g2ExpectFailure(.notAccepted(.roomCapacityExhausted), Task {
                    try await host.activate(roomID: excessRoom, owner: owner,
                        deadline: .now + .seconds(1))
                })
                #expect(!(await host.readyTokens()).contains(where: { $0.roomID == excessRoom }))
                try await g2AssertConcreteRecovery(host: host, token: healthy, room: roomID)
                #expect(await hosted.budget.snapshot().commandCount == 0)

                await restoreGate.open()
                guard case .ready(let firstHot) = try await hot.value else {
                    throw G2TestFailure.recoveryNotReady
                }
                #expect(firstHot == hotBeforeReady)
                #expect(try await closeGate.waitForToken() == firstHot)
                await g2ExpectFailure(.notAccepted(.retired), Task {
                    try await host.activate(roomID: hotRoom, owner: owner,
                        deadline: .now + .seconds(1))
                })
                #expect(await host.snapshot().retiringRooms >= 1)
                await closeGate.open()
                try await g2WaitUntil {
                    await host.snapshot().retiringRooms == 0
                }
                guard case .ready(let nextHot) = try await host.activate(roomID: hotRoom,
                    owner: owner, deadline: .now + .seconds(5)) else {
                    throw G2TestFailure.recoveryNotReady
                }
                #expect(nextHot.activationEpoch > firstHot.activationEpoch)
                await g2ExpectFailure(.notAccepted(.staleActivation), Task {
                    try await host.invoke(token: firstHot,
                        request: .recovery(.init(roomID: hotRoom, actorUserID: senderID, kind: .state)),
                        deadline: .now + .seconds(1))
                })
                #expect((await host.readyTokens()).contains(nextHot))
                #expect(try await g2StopAndRetire(hosted, placement: placement))
                #expect(await hosted.budget.snapshot().commandCount == 0)
            } catch {
                await restoreGate.open()
                await closeGate.open()
                _ = try? await g2StopAndRetire(hosted, placement: placement)
                throw error
            }
        }
    }
}

private struct G2HostedRoom {
    let host: RoomActivationHost<RoomRequest, RoomResponse>
    let budget: RoomCommandBudget
}

private func g2StopAndRetire(_ hosted: G2HostedRoom,
                             placement: TestRoomCoreLease) async throws -> Bool {
    let drained = await hosted.host.stop(deadline: .now + .seconds(5))
    guard drained.completed, let proof = drained.proof else { return false }
    try await placement.release(after: proof)
    return true
}

private func g2RuntimeConfiguration(idleMilliseconds: Int64 = 300_000) throws -> RoomRuntimeConfiguration {
    try .init(maximumActiveRooms: 2, maximumConcurrentRestores: 1,
        maximumActivationWaitersPerRoom: 2, maximumPendingActivations: 1,
        maximumActivationWaitersPerHost: 4, maximumConcurrentResolutions: 1,
        maximumConcurrentReservations: 2, idleTimeoutMilliseconds: idleMilliseconds)
}

private func g2Host(database: any Database, fixture: PostgresRoomWriteStoreIntegrationTests,
    identity: ActorHostIdentity, placement: TestRoomCoreLease, configuration: RoomRuntimeConfiguration,
    restoreBarrier: G2PhaseBarrier, closeBarrier: G2PhaseBarrier? = nil) throws -> G2HostedRoom {
    let writes = PostgresRoomWriteStore(database: database)
    let ownerResources = try RoomServerOwnerResources(database: database, initializationDatabase: database, sendDatabase: try fixtureMessageWriteDatabase(database, capacity: 1), writes: writes,
        membershipIdentities: PostgresMembershipIdentitySnapshotValidator(database: database),
        invitationIdentities: PostgresGroupInvitationIdentityReader(database: database),
        invitationSecretIssuer: try .init(rawKey: Data(repeating: 0x73, count: 32)),
        receiptProjectionDelivery: G2ProjectionDelivery(),
        capacityProfile: fixture.forwardImportTestProfile(),
        messageLimits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64,
        contentReviewMode: .disabled, queryBatchConfiguration: .init())
    let concrete = try RoomServerActivationFactory(shardID: "room-a", resources: ownerResources.usingFixturePolicyAuthorizations(endpoint: "room-a"),
        safetyActorUserID: senderID).runtimeFactory()
    let wrapped = RoomActivationFactory<RoomRequest, RoomResponse> { token in
        let actual = concrete.make(token)
        return .init(restore: { deadline in
            await restoreBarrier.enterIfTarget(token)
            try await actual.restore(deadline)
        }, execute: actual.execute, invalidateReservation: actual.invalidateReservation,
        close: {
            if let closeBarrier { await closeBarrier.enterIfTarget(token) }
            await actual.close()
        })
    }
    let budget = RoomCommandBudget(configuration: configuration)
    return .init(host: .init(identity: identity, placement: placement.routing,
        configuration: configuration, budget: budget,
        classify: { _ in .barrier }, factory: wrapped), budget: budget)
}

private func g2AssertConcreteRecovery(host: RoomActivationHost<RoomRequest, RoomResponse>,
    token: RoomActivationToken, room: RoomID) async throws {
    let request = RoomRequest.recovery(.init(roomID: room, actorUserID: senderID, kind: .state))
    let response = try await host.invoke(token: token,
        request: request, deadline: .now + .seconds(5))
    guard case .recovery(.state(.state(let state))) = response,
          state.roomID == room else { throw G2TestFailure.recoveryQueryFailed }
}

private func g2ExpectFailure<T: Sendable>(_ expected: RoomCallFailure,
    _ task: Task<T, any Error>) async {
    do { _ = try await task.value; Issue.record("unexpected success; expected \(expected)") }
    catch { #expect(error as? RoomCallFailure == expected) }
}

private func g2WaitUntil(_ condition: @escaping @Sendable () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while try !(await condition()) {
        guard ContinuousClock.now < deadline else { throw G2TestFailure.phaseTimeout }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private actor G2PhaseBarrier {
    private let target: RoomID
    private var token: RoomActivationToken?
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(target: RoomID) { self.target = target }

    func enterIfTarget(_ value: RoomActivationToken) async {
        guard value.roomID == target, !opened else { return }
        token = value
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForToken() async throws -> RoomActivationToken {
        let deadline = ContinuousClock.now + .seconds(5)
        while token == nil {
            guard ContinuousClock.now < deadline else { throw G2TestFailure.phaseTimeout }
            try await Task.sleep(for: .milliseconds(5))
        }
        return token!
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private struct G2ProjectionDelivery: UserShardProjectionDelivering {
    func deliverToCurrentShard(userID: UserID, sourceEventID: EventID,
        projectionKinds: Set<String>) async throws -> UInt64? { nil }
}

private enum G2TestFailure: Error {
    case disposableDatabaseRequired
    case successorUnavailable
    case recoveryNotReady
    case recoveryQueryFailed
    case phaseTimeout
}

private func withG2HostDatabase(_ operation: (any Database, any SQLDatabase,
    PostgresRoomWriteStoreIntegrationTests, ActorHostIdentity, TestRoomCoreLease,
    TestRoomCoreAdmission) async throws -> Void) async throws {
    guard ProcessInfo.processInfo.environment["IM_ACTOR_HOST_G2_DATABASE_IS_DISPOSABLE"] == "1" else {
        throw G2TestFailure.disposableDatabaseRequired
    }
    let url = try #require(ProcessInfo.processInfo.environment["IM_ACTOR_HOST_G2_DATABASE_URL"])
    let resources = makeDatabaseTestResources()
    var installed = false
    do {
        resources.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: 4),
            as: .psql, isDefault: true)
        let database = resources.database(.psql)
        let sql = try #require(database as? any SQLDatabase)
        guard try await sql.raw("SELECT to_regnamespace('im') IS NOT NULL AS value")
            .first(decoding: G2BoolRow.self)?.value == false else {
            throw TestConfigurationError.schemaAlreadyExists
        }
        let fixture = PostgresRoomWriteStoreIntegrationTests()
        installed = true
        try await fixture.installSchema(on: sql)
        try await fixture.seedRoom(on: sql)
        try await sql.raw("UPDATE im.rooms SET membership_revision = 1").run()
        try await sql.raw("UPDATE im.room_memberships SET joined_revision = 1").run()
        let identity = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
        try await withTestRoomCoreAdmission(host: identity, shardID: "room-a") { control in
            let placement = try await control.acquire(identity, shard: "room-a")
            try await operation(database, sql, fixture, identity, placement, control)
        }
        try await sql.raw("DROP SCHEMA im CASCADE").run()
        installed = false
        try await resources.shutdown()
    } catch {
        if installed, let sql = resources.database(.psql) as? any SQLDatabase {
            try? await sql.raw("DROP SCHEMA IF EXISTS im CASCADE").run()
        }
        try? await resources.shutdown()
        throw error
    }
}

private struct G2BoolRow: Decodable { let value: Bool }
