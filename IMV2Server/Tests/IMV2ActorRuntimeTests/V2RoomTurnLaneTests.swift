import Foundation
import Synchronization
import IMV2ActorContracts
import IMV2Core
import Testing
@testable import IMV2ActorRuntime

@Suite("Room turns serialize across suspension and preserve cancellation evidence")
struct V2RoomTurnLaneTests {
    @Test("idle drain atomically rejects stale activity snapshots and closes new admission")
    func idleDrainUsesCurrentActivity() async throws {
        let fixture = try Fixture()
        let observed = await fixture.lane.snapshot()
        #expect(fixture.lane.idleDeadline(timeout: .seconds(300)) == observed.lastActivity + .seconds(300))
        #expect(fixture.lane.idleDeadline(timeout: .zero) == observed.lastActivity)
        let executing = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let queued = fixture.submit(.init(id: 1, send: false))
        do {
            try await fixture.waitForQueue(1)
            #expect(fixture.lane.idleDeadline(timeout: .zero) > observed.lastActivity)
            // A recent synchronous observation is merely a filter; when a
            // probe proceeds, executing/queued ownership is still authoritative.
            #expect(await fixture.lane.beginIdleDrain(ifLastActivityAtOrBefore: .now) == false)
            await fixture.executor.release()
            _ = try await executing.value
            _ = try await queued.value
            // The Host may still hold the original idle snapshot. Both turns
            // completed, but the atomic cutoff checks their newer activity.
            #expect(await fixture.lane.beginIdleDrain(ifLastActivityAtOrBefore: observed.lastActivity) == false)
            #expect(await fixture.lane.snapshot().phase == .ready)
            let finalActivity = await fixture.lane.snapshot().lastActivity
            #expect(fixture.lane.idleDeadline(timeout: .zero) <= .now)
            #expect(await fixture.lane.beginIdleDrain(ifLastActivityAtOrBefore: .now))
            let late = fixture.submit(.init(id: 2, send: false))
            await expectFailure(.notAccepted(.retired), from: late)
            #expect(await fixture.lane.snapshot().lastActivity == finalActivity)
            #expect(await fixture.executor.starts == [[0], [1]])
            try await fixture.waitForBudget(0)
        } catch {
            await fixture.executor.release()
            _ = await executing.result
            _ = await queued.result
            throw error
        }
    }

    @Test("profile cohorts obey target budgets and cannot cross send or write barriers")
    func profileCohortBoundaries() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        var tasks: [Task<Int, any Error>] = []
        do {
            let commands: [Command] = [
                .init(id: 1, send: false, profileTargets: 60), .init(id: 2, send: false, profileTargets: 40),
                .init(id: 3, send: false, profileTargets: 1), .init(id: 4, send: false),
                .init(id: 5, send: false, profileTargets: 1), .init(id: 6, send: true),
                .init(id: 7, send: false, profileTargets: 1), .init(id: 8, send: false, profileTargets: 1)
            ]
            for command in commands {
                tasks.append(fixture.submit(command))
                try await fixture.waitForQueue(tasks.count)
            }
            await fixture.executor.release()
            _ = try await first.value
            for task in tasks { _ = try await task.value }
            #expect(await fixture.executor.starts == [[0], [1, 2], [3], [4], [5], [6], [7, 8]])
            #expect(await fixture.executor.observations().maximumConcurrentTurns == 1)
            try await fixture.waitForBudget(0)
        } catch {
            await fixture.executor.release()
            _ = await first.result
            for task in tasks { _ = await task.result }
            throw error
        }
    }

    @Test("profile cohorts bound retained bytes and treat invalid costs as barriers")
    func profileCohortByteAndCostLimits() async throws {
        let fixture = try Fixture()
        let oversized = fixture.submit(.init(id: -1, send: false, profileTargets: 1,
                                             padding: String(repeating: "x", count: 64 * 1_024)))
        await expectFailure(.notAccepted(.invalidRequest), from: oversized)
        try await fixture.waitForBudget(0)
        #expect(await fixture.executor.starts.isEmpty)
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        var tasks: [Task<Int, any Error>] = []
        do {
            let commands: [Command] = [
                .init(id: 1, send: false, profileTargets: 1, padding: String(repeating: "x", count: 17_000)),
                .init(id: 2, send: false, profileTargets: 1, padding: String(repeating: "x", count: 17_000)),
                .init(id: 3, send: false, profileTargets: Int.max),
                .init(id: 4, send: false, profileTargets: Int.min),
                .init(id: 5, send: false, profileTargets: 0),
                .init(id: 6, send: false, profileTargets: 1)
            ]
            for command in commands {
                tasks.append(fixture.submit(command))
                try await fixture.waitForQueue(tasks.count)
            }
            await fixture.executor.release()
            _ = try await first.value
            for task in tasks { _ = try await task.value }
            #expect(await fixture.executor.starts == [[0], [1], [2], [3], [4], [5], [6]])
            try await fixture.waitForBudget(0)
        } catch {
            await fixture.executor.release()
            _ = await first.result
            for task in tasks { _ = await task.result }
            throw error
        }
    }

    @Test("cancelling a dispatched profile viewer retains the entire read turn until completion")
    func profileCohortCancellation() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let a = fixture.submit(.init(id: 1, send: false, hold: true, profileTargets: 1))
        try await fixture.waitForQueue(1)
        let b = fixture.submit(.init(id: 2, send: false, profileTargets: 1))
        try await fixture.waitForQueue(2)
        await fixture.executor.release()
        _ = try await first.value
        await fixture.executor.waitForStarts(2)
        a.cancel()
        await expectFailure(.outcomeUnknown, from: a)
        #expect(fixture.budget.snapshot().commandCount == 2)
        let write = fixture.submit(.init(id: 3, send: false))
        do {
            try await fixture.waitForQueue(1)
            #expect(await fixture.executor.starts == [[0], [1, 2]])
            await fixture.executor.release()
            #expect(try await b.value == 2)
            #expect(try await write.value == 3)
            try await fixture.waitForBudget(0)
        } catch {
            await fixture.executor.release()
            _ = await b.result; _ = await write.result
            throw error
        }
    }

    @Test("expired queued profile demand is removed and command-count limits still split cohorts")
    func profileCohortDeadlineAndCommandLimit() async throws {
        let fixture = try Fixture(configuration: .init(maximumCommandsPerTurn: 2))
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let expired = fixture.submit(.init(id: 1, send: false, profileTargets: 1),
                                     deadline: .now + .milliseconds(100))
        await expectFailure(.notAccepted(.deadlineExceeded), from: expired)
        var tasks: [Task<Int, any Error>] = []
        do {
            for id in 2...6 {
                tasks.append(fixture.submit(.init(id: id, send: false, profileTargets: 1)))
                try await fixture.waitForQueue(tasks.count)
            }
            await fixture.executor.release()
            _ = try await first.value
            for task in tasks { _ = try await task.value }
            #expect(await fixture.executor.starts == [[0], [2, 3], [4, 5], [6]])
            try await fixture.waitForBudget(0)
        } catch {
            await fixture.executor.release()
            _ = await first.result
            for task in tasks { _ = await task.result }
            throw error
        }
    }

    @Test("one room wake expires an earlier middle deadline without releasing an executing turn")
    func sharedDeadlineWake() async throws {
        let fixture = try Fixture()
        let held = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let head = fixture.submit(.init(id: 1, send: false))
        try await fixture.waitForQueue(1)
        let middle = fixture.submit(.init(id: 2, send: false), deadline: .now + .milliseconds(200))
        try await fixture.waitForQueue(2)
        let tail = fixture.submit(.init(id: 3, send: false))
        do {
            try await fixture.waitForQueue(3)
            #expect(await fixture.lane.deadlineTrackingSnapshot().entries == 4)
            #expect(await fixture.lane.deadlineTrackingSnapshot().hasWake)
            await expectFailure(.notAccepted(.deadlineExceeded), from: middle)
            try await fixture.waitForQueue(2)
            try await fixture.waitForBudget(3)
            #expect(await fixture.lane.deadlineTrackingSnapshot().entries == 3)
            #expect(await fixture.executor.starts == [[0]])
            head.cancel()
            await expectFailure(.notAccepted(.cancelled), from: head)
            try await fixture.waitForBudget(2)
            await fixture.executor.release()
            #expect(try await held.value == 0)
            #expect(try await tail.value == 3)
            try await fixture.waitForBudget(0)
            #expect(await fixture.lane.deadlineTrackingSnapshot().entries == 0)
            #expect(await fixture.lane.deadlineTrackingSnapshot().hasWake == false)
            #expect(await fixture.executor.starts == [[0], [3]])
        } catch {
            await fixture.executor.release()
            for task in [held, head, middle, tail] { task.cancel(); _ = await task.result }
            throw error
        }
    }

    @Test("withdrawing the head, middle and tail preserves queued room order and releases only their permits")
    func indexedQueueWithdrawalOrder() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        var queued: [Task<Int, any Error>] = []
        do {
            for id in 1...8 {
                queued.append(fixture.submit(.init(id: id, send: false)))
                try await fixture.waitForQueue(id)
            }
            for id in [1, 4, 8] {
                queued[id - 1].cancel()
                await expectFailure(.notAccepted(.cancelled), from: queued[id - 1])
            }
            try await fixture.waitForQueue(5)
            try await fixture.waitForBudget(6)
            #expect(await fixture.executor.starts == [[0]])
            await fixture.executor.release()
            #expect(try await first.value == 0)
            for id in [2, 3, 5, 6, 7] {
                #expect(try await queued[id - 1].value == id)
            }
            let observed = await fixture.executor.observations()
            #expect(observed.starts == [[0], [2], [3], [5], [6], [7]])
            #expect(observed.ordinals == [1, 3, 4, 6, 7, 8])
            #expect(observed.maximumConcurrentTurns == 1)
            try await fixture.waitForBudget(0)
        } catch {
            await fixture.executor.release()
            _ = await first.result
            for task in queued { task.cancel(); _ = await task.result }
            throw error
        }
    }

    @Test("send batches stop at a barrier and never overlap an awaited turn")
    func fifoAndBatching() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let send1 = fixture.submit(.init(id: 1, send: true))
        try await fixture.waitForQueue(1)
        let send2 = fixture.submit(.init(id: 2, send: true))
        try await fixture.waitForQueue(2)
        let barrier = fixture.submit(.init(id: 3, send: false))
        try await fixture.waitForQueue(3)
        let send3 = fixture.submit(.init(id: 4, send: true))
        try await fixture.waitForQueue(4)
        #expect(await fixture.executor.starts == [[0]])
        await fixture.executor.release()
        #expect(try await first.value == 0)
        #expect(try await send1.value == 1)
        #expect(try await send2.value == 2)
        #expect(try await barrier.value == 3)
        #expect(try await send3.value == 4)
        let observed = await fixture.executor.observations()
        #expect(observed.starts == [[0], [1, 2], [3], [4]])
        #expect(observed.maximumConcurrentTurns == 1)
        #expect(observed.ordinals == [1, 2, 3, 4, 5])
        #expect(observed.expiredBatchDeadlines.count == 2)
        try await fixture.waitForBudget(0)
    }

    @Test("durable send operations batch together but remain separated from legacy sends")
    func durableOperationSendBatchBoundaries() async throws {
        let fixture = try Fixture()
        let hold = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let first = fixture.submit(.init(id: 1, send: false, operationSend: true))
        try await fixture.waitForQueue(1)
        let second = fixture.submit(.init(id: 2, send: false, operationSend: true))
        try await fixture.waitForQueue(2)
        let legacy = fixture.submit(.init(id: 3, send: true))
        try await fixture.waitForQueue(3)
        let last = fixture.submit(.init(id: 4, send: false, operationSend: true))
        try await fixture.waitForQueue(4)
        await fixture.executor.release()
        _ = try await hold.value
        _ = try await first.value
        _ = try await second.value
        _ = try await legacy.value
        _ = try await last.value
        #expect(await fixture.executor.starts == [[0], [1, 2], [3], [4]])
        try await fixture.waitForBudget(0)
    }

    @Test("durable sends collect arrivals within one admission-based window")
    func durableOperationCollectionWindow() async throws {
        let fixture = try Fixture(configuration: .init(batchWaitMilliseconds: 1_000,
            durableSendCollectionWindowEnabled: true))
        let first = fixture.submit(.init(id: 1, send: false, operationSend: true))
        try await fixture.waitForQueue(1)
        let second = fixture.submit(.init(id: 2, send: false, operationSend: true))
        #expect(try await first.value == 1)
        #expect(try await second.value == 2)
        #expect(await fixture.executor.starts == [[1, 2]])
        try await fixture.waitForBudget(0)
    }

    @Test("a durable send deadline ends collection and releases its permit")
    func durableOperationDeadlineDuringCollection() async throws {
        let fixture = try Fixture(configuration: .init(batchWaitMilliseconds: 1_000,
            durableSendCollectionWindowEnabled: true))
        let expired = fixture.submit(.init(id: 1, send: false, operationSend: true),
            deadline: .now + .milliseconds(50))
        await expectFailure(.notAccepted(.deadlineExceeded), from: expired)
        #expect(await fixture.executor.starts.isEmpty)
        try await fixture.waitForBudget(0)
    }

    @Test("opportunistic durable sends do not wait for an empty collection window")
    func durableOperationStartsWithoutWindow() async throws {
        let fixture = try Fixture(configuration: .init(batchWaitMilliseconds: 1_000))
        let first = fixture.submit(.init(id: 1, send: false, operationSend: true),
            deadline: .now + .milliseconds(500))
        #expect(try await first.value == 1)
        #expect(await fixture.executor.starts == [[1]])
        try await fixture.waitForBudget(0)
    }

    @Test("an idle room can immediately execute consecutive sends after a synchronous completion")
    func consecutiveImmediateSends() async throws {
        let fixture = try Fixture()
        let lane = V2RoomTurnLane<Command, Int>(
            token: await fixture.lane.token, configuration: try .init(), budget: fixture.budget,
            classify: { _ in .sendOperation }, execute: { .committed($0.items.map(\.request.id)) },
            onUncertain: { _ in })
        for id in 1...2 {
            let value = try await lane.submit(request: .init(id: id, send: false, operationSend: true),
                                              deadline: .now + .seconds(2))
            #expect(value == id)
        }
        #expect(await lane.snapshot().isIdle)
        try await fixture.waitForBudget(0)
    }

    @Test("a joined write keeps its deadline only while queued and holds its permit until completion")
    func joinedWriteDeadlineOwnership() async throws {
        let fixture = try Fixture()
        func submit(_ id: Int, hold: Bool, deadline: ContinuousClock.Instant) -> Task<Int, any Error> {
            Task {
                try await fixture.lane.submit(decodedInvocation: V2RoomInvocation(
                    Command(id: id, send: false, operationSend: true, hold: hold)),
                    deadline: deadline, joinDispatchedWork: true)
            }
        }
        let running = submit(1, hold: true, deadline: .now + .seconds(5))
        await fixture.executor.waitForStarts(1)
        let tracking = await fixture.lane.deadlineTrackingSnapshot()
        #expect(tracking.entries == 0 && !tracking.hasWake)
        let queued = submit(2, hold: false, deadline: .now + .milliseconds(50))
        await expectFailure(.notAccepted(.deadlineExceeded), from: queued)
        running.cancel()
        await fixture.executor.release()
        #expect(try await running.value == 1)
        #expect(await fixture.executor.starts == [[1]])
        try await fixture.waitForBudget(0)
    }

    @Test("room publishes one result per registered write and withdraws only the queued item")
    func directRoomReplyOwnership() async throws {
        let fixture = try Fixture(), observed = Mutex<[Int: [Result<Int, V2RoomCallFailure>]]>([:])
        func register(_ id: Int, hold: Bool) async throws -> (@Sendable () -> Void)? {
            try await fixture.lane.enqueueJoined(V2RoomInvocation(
                Command(id: id, send: false, operationSend: true, hold: hold)), deadline: .now + .seconds(5)) { value in
                observed.withLock { $0[id, default: []].append(value) }
            }
        }
        let dispatched = try await register(1, hold: true)
        await fixture.executor.waitForStarts(1)
        do {
            let queued = try #require(try await register(2, hold: false))
            queued(); queued(); dispatched?()
            try await fixture.waitForBudget(1)
            _ = await fixture.lane.snapshot()
            #expect(observed.withLock { $0[2] } == [.failure(.notAccepted(.cancelled))])
            #expect(observed.withLock { $0[1] } == nil)
            await fixture.executor.release()
            try await fixture.waitForBudget(0)
            _ = await fixture.lane.snapshot()
            #expect(observed.withLock { $0[1] } == [.success(1)])
            #expect(await fixture.executor.starts == [[1]])
        } catch { await fixture.executor.release(); throw error }
    }

    @Test("a fresh send leaves its collection window to the shared owner batcher")
    func collectionWindowRemainsForOwnerBatcher() async throws {
        let fixture = try Fixture(configuration: .init(batchWaitMilliseconds: 1_000))
        let send = fixture.submit(.init(id: 1, send: true))
        #expect(try await send.value == 1)
        let observed = await fixture.executor.observations()
        #expect(observed.starts == [[1]])
        #expect(observed.expiredBatchDeadlines == [false])
        try await fixture.waitForBudget(0)
    }

    @Test("queued cancellation is definitely unaccepted and frees only its permit")
    func queuedCancellation() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let cancelled = fixture.submit(.init(id: 1, send: false))
        try await fixture.waitForQueue(1)
        cancelled.cancel()
        await expectFailure(.notAccepted(.cancelled), from: cancelled)
        try await fixture.waitForBudget(1)
        #expect(await fixture.executor.starts == [[0]])
        await fixture.executor.release()
        #expect(try await first.value == 0)
        try await fixture.waitForBudget(0)
    }

    @Test("in-flight cancellation detaches the caller without releasing the turn")
    func inFlightCancellation() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        first.cancel()
        await expectFailure(.outcomeUnknown, from: first)
        #expect(fixture.budget.snapshot().commandCount == 1)
        let next = fixture.submit(.init(id: 1, send: false))
        try await fixture.waitForQueue(1)
        #expect(await fixture.executor.starts == [[0]])
        let beforeActualCompletion = ContinuousClock.now
        await fixture.executor.release()
        #expect(try await next.value == 1)
        #expect(await fixture.executor.observations().maximumConcurrentTurns == 1)
        try await fixture.waitForBudget(0)
        #expect(fixture.lane.idleDeadline(timeout: .zero) > beforeActualCompletion)
    }

    @Test("unknown transaction stops successors and holds capacity until fenced retirement")
    func unknownCompletion() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true, unknown: true))
        await fixture.executor.waitForStarts(1)
        let next = fixture.submit(.init(id: 1, send: false))
        try await fixture.waitForQueue(1)
        await fixture.executor.release()
        await expectFailure(.outcomeUnknown, from: first)
        await expectFailure(.notAccepted(.authorityLost), from: next)
        try await fixture.waitForBudget(1)
        #expect(await fixture.lane.snapshot().phase == .uncertain)
        #expect(await fixture.lane.snapshot().unresolvedCount == 1)
        #expect(await fixture.executor.starts == [[0]])
        // A host invokes this only after database fencing and executor shutdown.
        #expect(await fixture.lane.completeRetirement())
        #expect(fixture.budget.snapshot().commandCount == 0)
        #expect(await fixture.lane.completeRetirement())
        #expect(fixture.budget.snapshot().commandCount == 0)
    }

    @Test("drain rejects new calls but completes already admitted work")
    func drainRace() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let queued = fixture.submit(.init(id: 1, send: false))
        try await fixture.waitForQueue(1)
        await fixture.lane.beginDrain()
        await expectFailure(.notAccepted(.retired), from: fixture.submit(.init(id: 2, send: false)))
        #expect(!(await fixture.lane.completeRetirement()))
        await fixture.executor.release()
        #expect(try await first.value == 0)
        #expect(try await queued.value == 1)
        try await fixture.waitForBudget(0)
        #expect(await fixture.lane.snapshot().isIdle)
    }

    @Test("deadline before dispatch differs from timeout while SQL is running")
    func deadlines() async throws {
        let fixture = try Fixture()
        let expired = fixture.submit(.init(id: 0, send: false), deadline: .now - .seconds(1))
        await expectFailure(.notAccepted(.deadlineExceeded), from: expired)
        let executing = fixture.submit(.init(id: 1, send: false, hold: true), deadline: .now + .milliseconds(100))
        await fixture.executor.waitForStarts(1)
        await expectFailure(.outcomeUnknown, from: executing)
        #expect(fixture.budget.snapshot().commandCount == 1)
        #expect(!(await fixture.lane.completeRetirement()))
        await fixture.executor.release()
        try await fixture.waitForBudget(0)
    }

    @Test("oversized retained request is rejected without consuming capacity")
    func invalidWire() async throws {
        let fixture = try Fixture()
        do {
            _ = try await fixture.lane.submit(request: Command(id: 1, send: false, padding: String(repeating: "x", count: 2_000_000)), deadline: .now + .seconds(1))
            Issue.record("invalid request unexpectedly succeeded")
        } catch {
            #expect(error as? V2RoomCallFailure == .notAccepted(.invalidRequest))
        }
        #expect(fixture.budget.snapshot().commandCount == 0)
        #expect(await fixture.executor.starts.isEmpty)
    }

    @Test("a reservation is a FIFO barrier and late completion cannot unlock another grant")
    func reservationBarrier() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let reserved = Task { try await fixture.lane.reserve(requestID: UUID(), deadline: .now + .seconds(3)) }
        try await fixture.waitForQueue(1)
        let next = fixture.submit(.init(id: 1, send: true))
        try await fixture.waitForQueue(2)
        await fixture.executor.release()
        #expect(try await first.value == 0)
        let grant = try await reserved.value
        #expect(await fixture.lane.snapshot().hasReservation)
        #expect(await fixture.executor.starts == [[0]])
        try await fixture.lane.markReservationDispatched(grant)
        #expect(!(await fixture.lane.abortReservation(grant)))
        let beforeFinish = ContinuousClock.now
        #expect(await fixture.lane.finishReservation(grant, completion: .committed))
        #expect(fixture.lane.idleDeadline(timeout: .zero) > beforeFinish)
        #expect(try await next.value == 1)
        try await fixture.waitForBudget(0)
        let successor = try await fixture.lane.reserve(requestID: UUID(), deadline: .now + .seconds(3))
        #expect(!(await fixture.lane.finishReservation(grant, completion: .committed)))
        #expect(await fixture.lane.snapshot().hasReservation)
        let beforeAbort = ContinuousClock.now
        #expect(await fixture.lane.abortReservation(successor))
        #expect(fixture.lane.idleDeadline(timeout: .zero) > beforeAbort)
        try await fixture.waitForBudget(0)
    }

    @Test("queued reservation cancellation releases its host capacity without cancelling a turn")
    func reservationCancellation() async throws {
        let fixture = try Fixture()
        let first = fixture.submit(.init(id: 0, send: false, hold: true))
        await fixture.executor.waitForStarts(1)
        let reserved = Task { try await fixture.lane.reserve(requestID: UUID(), deadline: .now + .seconds(3)) }
        try await fixture.waitForQueue(1)
        #expect(fixture.budget.snapshot().reservationCount == 1)
        reserved.cancel()
        await expectFailure(.notAccepted(.cancelled), from: reserved)
        try await fixture.waitForBudget(1)
        #expect(fixture.budget.snapshot().reservationCount == 0)
        await fixture.executor.release()
        #expect(try await first.value == 0)
        try await fixture.waitForBudget(0)
    }

    @Test("reservation expiry retires the epoch rather than releasing the next command")
    func reservationExpiry() async throws {
        let fixture = try Fixture()
        let grant = try await fixture.lane.reserve(requestID: UUID(), deadline: .now + .milliseconds(100))
        try await fixture.lane.markReservationDispatched(grant)
        let next = fixture.submit(.init(id: 1, send: false))
        await expectFailure(.notAccepted(.authorityLost), from: next)
        #expect(await fixture.lane.snapshot().phase == .uncertain)
        #expect(await fixture.lane.snapshot().unresolvedCount == 1)
        #expect(fixture.budget.snapshot().reservationCount == 1)
        #expect(await fixture.executor.starts.isEmpty)
        #expect(!(await fixture.lane.finishReservation(grant, completion: .committed)))
        #expect(await fixture.lane.completeRetirement())
        #expect(fixture.budget.snapshot().reservationCount == 0)
    }

    @Test("unknown reservation completion stops queued work and rejects stale dispatch")
    func reservationUnknown() async throws {
        let fixture = try Fixture()
        let grant = try await fixture.lane.reserve(requestID: UUID(), deadline: .now + .seconds(3))
        try await fixture.lane.markReservationDispatched(grant)
        let next = fixture.submit(.init(id: 1, send: false))
        try await fixture.waitForQueue(1)
        #expect(await fixture.lane.finishReservation(grant, completion: .outcomeUnknown))
        await expectFailure(.notAccepted(.authorityLost), from: next)
        do {
            try await fixture.lane.markReservationDispatched(grant)
            Issue.record("stale grant was acknowledged")
        } catch { #expect(error as? V2RoomCallFailure == .notAccepted(.staleActivation)) }
        #expect(await fixture.lane.completeRetirement())
        #expect(fixture.budget.snapshot().commandCount == 0)
    }

    @Test("reservation capacity is shared across every room on the host")
    func reservationCapacity() async throws {
        let config = try V2RoomRuntimeConfiguration(maximumConcurrentReservations: 1)
        let budget = V2RoomCommandBudget(configuration: config)
        let first = try Fixture(configuration: config, sharedBudget: budget)
        let second = try Fixture(configuration: config, sharedBudget: budget)
        let grant = try await first.lane.reserve(requestID: UUID(), deadline: .now + .seconds(3))
        let rejected = Task { try await second.lane.reserve(requestID: UUID(), deadline: .now + .seconds(3)) }
        await expectFailure(.notAccepted(.overloaded), from: rejected)
        #expect(budget.snapshot().reservationCount == 1)
        #expect(await first.lane.abortReservation(grant))
        let next = try await second.lane.reserve(requestID: UUID(), deadline: .now + .seconds(3))
        #expect(await second.lane.abortReservation(next))
        #expect(budget.snapshot().commandCount == 0)
    }

    private func expectFailure<Value: Sendable>(_ expected: V2RoomCallFailure, from task: Task<Value, any Error>) async {
        do {
            _ = try await task.value
            Issue.record("request unexpectedly succeeded")
        } catch { #expect(error as? V2RoomCallFailure == expected) }
    }

    private struct Command: Codable, Sendable {
        let id: Int
        let send: Bool
        var operationSend = false
        var hold = false
        var unknown = false
        var profileTargets: Int? = nil
        var padding = ""
    }

    private struct Fixture {
        let budget: V2RoomCommandBudget
        let lane: V2RoomTurnLane<Command, Int>
        let executor: Executor

        init(configuration: V2RoomRuntimeConfiguration? = nil, sharedBudget: V2RoomCommandBudget? = nil) throws {
            let config = try configuration ?? V2RoomRuntimeConfiguration()
            budget = sharedBudget ?? .init(configuration: config)
            executor = Executor()
            let executor = executor
            lane = .init(
                token: .init(
                    roomID: RoomID(uuid: UUID()), owner: try .init(shardID: "test", epoch: 0),
                    activationEpoch: try .init(1),
                    host: .init(hostID: V2ActorHostID(uuid: UUID()), incarnationID: UUID())
                ),
                configuration: config, budget: budget,
                classify: { command in
                    if command.operationSend { return .sendOperation }
                    if command.send { return .send }
                    if let count = command.profileTargets { return .profileVisibility(targetCount: count) }
                    return .barrier
                },
                execute: { await executor.run($0) }, onUncertain: { _ in }
            )
        }

        func submit(_ command: Command, deadline: ContinuousClock.Instant = .now + .seconds(5)) -> Task<Int, any Error> {
            Task { try await lane.submit(request: command, deadline: deadline) }
        }

        func waitForQueue(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while await lane.snapshot().queuedCount != count {
                guard ContinuousClock.now < deadline else { throw WaitFailure.phaseNotReached }
                await Task.yield()
            }
        }

        func waitForBudget(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while budget.snapshot().commandCount != count {
                guard ContinuousClock.now < deadline else { throw WaitFailure.phaseNotReached }
                await Task.yield()
            }
        }
    }

    private enum WaitFailure: Error { case phaseNotReached }

    private actor Executor {
        var starts: [[Int]] = []
        private var concurrentTurns = 0
        private var maximumConcurrentTurns = 0
        private var ordinals: [UInt64] = []
        private var expiredBatchDeadlines: [Bool] = []
        private var gate: CheckedContinuation<Void, Never>?
        private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

        func run(_ turn: V2RoomTurn<Command>) async -> V2RoomTransactionCompletion<[Int]> {
            concurrentTurns += 1
            maximumConcurrentTurns = max(maximumConcurrentTurns, concurrentTurns)
            starts.append(turn.items.map(\.request.id))
            ordinals.append(contentsOf: turn.items.map(\.ordinal))
            if turn.items.first?.request.send == true {
                expiredBatchDeadlines.append(turn.context.batchDeadline <= ContinuousClock.now)
            }
            let ready = startWaiters.filter { $0.0 <= starts.count }
            startWaiters.removeAll { $0.0 <= starts.count }
            // Install the hold before waking phase observers.
            if turn.items.contains(where: { $0.request.hold }) {
                await withCheckedContinuation { continuation in
                    gate = continuation
                    for (_, waiter) in ready { waiter.resume() }
                }
            } else {
                for (_, waiter) in ready { waiter.resume() }
            }
            concurrentTurns -= 1
            return turn.items.contains(where: { $0.request.unknown })
                ? .outcomeUnknown : .committed(turn.items.map(\.request.id))
        }

        func waitForStarts(_ count: Int) async {
            if starts.count >= count { return }
            await withCheckedContinuation { startWaiters.append((count, $0)) }
        }

        func release() {
            let held = gate
            gate = nil
            held?.resume()
        }

        func observations() -> (starts: [[Int]], maximumConcurrentTurns: Int, ordinals: [UInt64], expiredBatchDeadlines: [Bool]) {
            (starts, maximumConcurrentTurns, ordinals, expiredBatchDeadlines)
        }
    }
}
