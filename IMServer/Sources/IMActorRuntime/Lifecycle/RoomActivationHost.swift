import Foundation
import Synchronization
import IMActorContracts
import IMCore

public enum RoomActivationResolution: Equatable, Sendable {
    case ready(RoomActivationToken)
}



public struct RoomActivationDrainResult: Sendable {
    public let completed: Bool
    public let remainingRooms: Int
    public let proof: RoomHostDrainProof?
}

/// 负责一个进程实例的有界激活和物理退役。
/// 每个回调在修改房间条目前，都要与本地代次和完整激活令牌核对。
public actor RoomActivationHost<Request: Sendable, Response: Sendable> {
    private nonisolated let hostAdmission = RoomHostAdmission()
    private nonisolated let executionHandles = StripedRoomExecutionHandles<Request, Response>()
    private let identity: ActorHostIdentity
    private let placement: any RoomActorPlacementRouting
    private var activationCounter: UInt32 = 0
    private final class Activity: Sendable { let executingTurns = Atomic<Int>(0) }
    private nonisolated let activity = Activity()
    private var subscriptionBlockedAtLastProbe: Set<UUID> = []
    private var completedIdleRetirements: UInt64 = 0
    private var idleRetirementsInFlight: Set<UUID> = []
    private let maximumIdleRetirements = 8
    private let qualification: ActorServiceQualification
    private let configuration: RoomRuntimeConfiguration
    private let budget: RoomCommandBudget
    private let classify: @Sendable (Request) -> RoomTurnSchedulingClass
    private let factory: RoomActivationFactory<Request, Response>
    private let clock = ContinuousClock()
    private var started = false
    private var draining = false
    private nonisolated let authorityChanges = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    public nonisolated var authorityInvalidations: AsyncStream<Void> { authorityChanges.stream }
    private var accepting = false
    private var entries: [RoomID: Entry] = [:]
    private var activationQueue: [RoomID] = []
    private var runningActivations = 0
    private let hasSharedAdmission: Bool
    private var readyRoomCount = 0
    private var retiringRooms = 0
    private var pendingRooms = 0
    private var waiterCount = 0
    // Pure snapshot reads retain lifecycle ownership, never a command reservation.
    private var recoveryBatchesInFlight = 0
    // Pressure wakes the existing maintenance task. An admission burst can never
    // create a scan per caller or walk the resident room dictionary.
    private var pressureRequested = false
    private var nextPressureProbe = ContinuousClock.Instant.now
    private var idleDelay: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    // Exactly one indexed hint per ready activation. Activity advances lazily
    // when a hint becomes due, without a Host hop on each message.
    private var idleDeadlines = RoomTurnDeadlines()
    private var idleRooms: [UUID: RoomID] = [:]
    package private(set) var idleMaintenancePassCount: UInt64 = 0
    package private(set) var idleRoomProbeCount: UInt64 = 0
    package var scheduledIdleRoomCount: Int { idleDeadlines.count }
    private var qualificationWatchdog: Task<Void, Never>?
    private var qualificationLost = false
    // Controlled scheduler seam: production leaves this nil. The observer runs
    // only after the real lane/budget settlement, before Host state cleanup.
    private var reservationFinishObserver: (@Sendable (RoomReservation) async -> Void)?

    func observeReservationFinish(_ observer: @escaping @Sendable (RoomReservation) async -> Void) {
        reservationFinishObserver = observer
    }

    public init(
        identity: ActorHostIdentity,
        placement: any RoomActorPlacementRouting,
        configuration: RoomRuntimeConfiguration,
        budget: RoomCommandBudget,
        classify: @escaping @Sendable (Request) -> RoomTurnSchedulingClass,
        factory: RoomActivationFactory<Request, Response>,
        qualification: ActorServiceQualification = .standalone()
    ) {
        self.identity = identity
        self.placement = placement
        self.configuration = configuration
        self.budget = budget
        self.classify = classify
        self.factory = factory
        self.qualification = qualification
        hasSharedAdmission = placement.sharedAdmissionQualification === qualification
    }

    public func start() {
        guard !started, !draining else { return }
        started = true
        accepting = true
        hostAdmission.open()
        qualificationDidChange()
        idleTask = Task { [weak self] in await self?.idleLoop() }
    }

    /// Revocation is terminal for this Host. Only a new process can admit rooms again.
    public func qualificationDidChange() {
        guard qualification.snapshot() != nil else {
            authorityChanges.continuation.yield(())
            guard !qualificationLost else { return }
            qualificationLost = true
            qualificationWatchdog?.cancel()
            qualificationWatchdog = nil
            for entry in entries.values { beginRetirement(entry, uncertain: true) }
            return
        }
        guard started, accepting else { return }
        if qualificationWatchdog == nil {
            let observedQualification = qualification
            qualificationWatchdog = Task { [weak self] in
                while !Task.isCancelled {
                    guard let current = observedQualification.snapshot() else { break }
                    do { try await ContinuousClock().sleep(until: current.validUntil) } catch { return }
                }
                await self?.qualificationDidChange()
            }
        }
        pumpActivations()
    }

    private func hasQualification(_ entry: Entry) -> Bool {
        qualification.snapshot()?.generation == entry.qualificationGeneration
    }

    /// Admission health is independent of room population. Session acquisition
    /// must not materialize a room-statistics snapshot to read this scalar.
    public var isAcceptingRequests: Bool { accepting && qualification.snapshot() != nil }

    package var retainedRestoreTimerCount: Int {
        entries.values.reduce(0) { $0 + ($1.restoreTimer == nil ? 0 : 1) }
    }

    public func snapshot() -> RoomActivationHostSnapshot {
        let probe = SynchronousActorTurnProbe.start("host_snapshot_scan")
        defer { probe?.finish() }
        let qualified = qualification.snapshot() != nil
        let activeRooms: Int
        if hasSharedAdmission {
            activeRooms = qualified ? readyRoomCount : 0
        } else {
            activeRooms = entries.values.count { $0.phase == .ready && isSafe($0) }
        }
        return .init(
            accepting: accepting && qualified,
            activeRooms: activeRooms,
            pendingRooms: pendingRooms,
            activationWaiters: waiterCount,
            restoringRooms: runningActivations,
            retiringRooms: retiringRooms,
            completedIdleRetirements: completedIdleRetirements, executingRooms: activity.executingTurns.load(ordering: .relaxed),
            idleSubscriptionRooms: subscriptionBlockedAtLastProbe.count
        )
    }

    /// Used by lifecycle diagnostics and tests, never ordinary dispatch.
    package func readyTokens() -> [RoomActivationToken] {
        let probe = SynchronousActorTurnProbe.start("host_ready_tokens_scan")
        defer { probe?.finish() }
        return entries.values.compactMap { entry in
            entry.phase == .ready && isSafe(entry) ? entry.token : nil
        }
    }

    /// Constant-time readiness for an exact activation. This uses the same
    /// authority and watchdog checks as invocation; it never acquires a lease.
    public func isReady(token: RoomActivationToken) -> Bool {
        (try? readyEntry(token)) != nil
    }

    public func activate(
        roomID: RoomID,
        owner: RoomDataOwner,
        deadline: ContinuousClock.Instant
    ) async throws -> RoomActivationResolution {
        guard started, accepting else { throw RoomCallFailure.notAccepted(.retired) }
        guard let proof = qualification.snapshot() else { throw RoomCallFailure.notAccepted(.unavailable) }
        guard !Task.isCancelled else { throw RoomCallFailure.notAccepted(.cancelled) }
        guard clock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        guard waiterCount < configuration.maximumActivationWaitersPerHost else {
            throw RoomCallFailure.notAccepted(.overloaded)
        }
        if let entry = entries[roomID] {
            guard hasQualification(entry) else {
                beginRetirement(entry, uncertain: true)
                throw RoomCallFailure.notAccepted(.authorityLost)
            }
            guard entry.owner == owner else { throw RoomCallFailure.notAccepted(.staleActivation) }
            switch entry.phase {
            case .ready:
                guard let token = entry.token, isSafe(entry) else {
                    if let token = entry.token { scheduleAuthorityLoss(roomID: roomID, generation: entry.generation, token: token) }
                    throw RoomCallFailure.notAccepted(.authorityLost)
                }
                return .ready(token)
            case .acquiring, .restoring: break
            case .draining, .uncertain, .stopped:
                throw RoomCallFailure.notAccepted(.retired)
            }
        } else {
            guard entries.count < configuration.maximumActiveRooms else {
                if !pressureRequested, clock.now >= nextPressureProbe, !idleRooms.isEmpty {
                    pressureRequested = true
                    nextPressureProbe = clock.now + .milliseconds(100)
                    idleDelay?.cancel()
                }
                throw RoomCallFailure.notAccepted(.roomCapacityExhausted)
            }
            guard pendingRooms < configuration.maximumPendingActivations else {
                throw RoomCallFailure.notAccepted(.overloaded)
            }
            let entry = Entry(roomID: roomID, owner: owner, qualificationGeneration: proof.generation)
            entries[roomID] = entry
            pendingRooms += 1
            activationQueue.append(roomID)
        }
        guard let entry = entries[roomID],
              entry.waiters.count < configuration.maximumActivationWaitersPerRoom,
              waiterCount < configuration.maximumActivationWaitersPerHost
        else { throw RoomCallFailure.notAccepted(.overloaded) }
        let waiterID = UUID()
        let generation = entry.generation
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: RoomCallFailure.notAccepted(.cancelled))
                    if entry.waiters.isEmpty && !entry.activationJobRunning && entry.phase == .acquiring {
                        activationQueue.removeAll { $0 == roomID }
                        clearPending(entry)
                        entries.removeValue(forKey: roomID)
                        pumpActivations()
                    }
                    return
                }
                let timer = Task { [weak self] in
                    do { try await ContinuousClock().sleep(until: deadline) }
                    catch { return }
                    await self?.removeWaiter(roomID: roomID, generation: generation,
                                             waiterID: waiterID, reason: .deadlineExceeded)
                }
                entry.waiters[waiterID] = Waiter(
                    continuation: continuation, timer: timer, deadline: deadline
                )
                waiterCount += 1
                pumpActivations()
            }
        } onCancel: {
            Task { await self.removeWaiter(roomID: roomID, generation: generation,
                                           waiterID: waiterID, reason: .cancelled) }
        }
    }

    /// Local dispatch uses the authoritative ready index, which retirement also removes.
    package nonisolated func localReadyToken(for room: RoomID) -> RoomActivationToken? {
        guard hostAdmission.isAccepting else { return nil }
        let handle = executionHandles.handle(for: room)
        return handle?.readyToken
    }

    /// Ready room calls do not rendezvous with the node-wide lifecycle actor.
    public nonisolated func executionHandle(token: RoomActivationToken) throws -> RoomExecutionHandle<Request, Response> {
        guard hostAdmission.isAccepting, let handle = executionHandles.handle(for: token.roomID), handle.token == token else {
            throw RoomCallFailure.notAccepted(.staleActivation)
        }
        return handle
    }

    public nonisolated func invoke(token: RoomActivationToken, request: Request,
                                   deadline: ContinuousClock.Instant, joinDispatchedWork: Bool = false) async throws -> Response {
        if factory.pureRoomLogPull != nil,
           let concrete = request as? RoomRequest, case .roomLog(.pull) = concrete {
            return try await invokePureRead(token: token, request: request, deadline: deadline)
        }

        return try await executionHandle(token: token).invoke(decodedInvocation: RoomInvocation(request), deadline: deadline, joinDispatchedWork: joinDispatchedWork)
    }

    private func invokePureRead(token: RoomActivationToken,
                               request: Request, deadline: ContinuousClock.Instant) async throws -> Response {
        let entry = try readyEntry(token)
        guard let execute = factory.pureRoomLogPull else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        if let request = request as? RoomRequest, request.roomID != token.roomID {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        return try await invokePinnedRead(entry: entry, token: token,
            request: request, deadline: deadline, execute: execute)
    }



    private func invokePinnedRead(
        entry: Entry, token: RoomActivationToken,
        request: Request, deadline: ContinuousClock.Instant,
        execute: @Sendable (RoomActivationToken, Request, ContinuousClock.Instant) async -> RoomTransactionCompletion<Response>
    ) async throws -> Response {
        guard clock.now < deadline, !Task.isCancelled else {
            throw RoomCallFailure.notAccepted(Task.isCancelled ? .cancelled : .deadlineExceeded)
        }
        // Retain the exact lifecycle while executing the read. The same
        // count/bytes limits apply to reads and queued write-lane submissions.
        entry.inFlightCalls += 1
        defer { entry.inFlightCalls -= 1 }
        let permit = try budget.acquire(roomID: token.roomID, byteCount: ActorPayloadBudget.retainedBytes(of: request))
        do {
            guard entries[token.roomID] === entry, try readyEntry(token) === entry else {
                throw RoomCallFailure.notAccepted(.staleActivation)
            }
            guard clock.now < deadline, !Task.isCancelled else {
                throw RoomCallFailure.notAccepted(Task.isCancelled ? .cancelled : .deadlineExceeded)
            }
        } catch {
            budget.release(permit)
            throw error
        }
        // No separate Task, timeout release, or write-executor invalidation.
        // A caller cancellation cannot return this permit before the read/proof
        // execution and its owned callback have settled.
        let completion = await execute(token, request, deadline)
        budget.release(permit)
        switch completion {
        case .committed(let value):
            // Graceful drain closes new admission but permits an already owned
            // read to finish while the exact placement and qualification remain safe.
            guard entries[token.roomID] === entry, entry.token == token,
                  entry.phase == .ready || entry.phase == .draining else {
                throw RoomCallFailure.notAccepted(.staleActivation)
            }
            guard isSafe(entry) else { throw RoomCallFailure.notAccepted(.authorityLost) }
            guard clock.now < deadline, !Task.isCancelled else {
                throw RoomCallFailure.notAccepted(Task.isCancelled ? .cancelled : .deadlineExceeded)
            }
            return value
        case .rolledBack(let reason): throw RoomCallFailure.rolledBack(reason)
        // An unknown callback remains unknown even after retirement/deadline;
        // Read/proof uncertainty never poisons the separate write executor.
        case .outcomeUnknown: throw RoomCallFailure.outcomeUnknown
        }
    }

    public func reserve(
        token: RoomActivationToken,
        requestID: UUID,
        deadline: ContinuousClock.Instant
    ) async throws -> RoomReservation {
        let entry = try readyEntry(token)
        guard let lane = entry.lane else { throw RoomCallFailure.notAccepted(.notReady) }
        entry.inFlightCalls += 1
        defer { entry.inFlightCalls -= 1 }
        do {
            let grant = try await lane.reserve(requestID: requestID, deadline: deadline)
            guard entries[token.roomID] === entry, entry.token == token,
                  (entry.phase == .ready || entry.phase == .draining),
                  isSafe(entry), !Task.isCancelled else {
                _ = await lane.abortReservation(grant)
                throw RoomCallFailure.notAccepted(.authorityLost)
            }
            entry.heldReservation = grant
            entry.reservationDispatched = false
            return grant
        } catch {
            throw error
        }
    }

    public func markReservationDispatched(_ grant: RoomReservation) async throws {
        guard let entry = entries[grant.token.roomID], entry.token == grant.token,
              entry.phase == .ready || entry.phase == .draining,
              isSafe(entry) else { throw RoomCallFailure.notAccepted(.staleActivation) }
        guard entry.heldReservation == grant, !entry.reservationDispatched else {
            throw RoomCallFailure.notAccepted(.staleActivation)
        }
        guard let lane = entry.lane else { throw RoomCallFailure.notAccepted(.notReady) }
        try await lane.markReservationDispatched(grant)
        guard entries[grant.token.roomID] === entry, entry.heldReservation == grant,
              (entry.phase == .ready || entry.phase == .draining), isSafe(entry) else {
            scheduleAuthorityLoss(roomID: grant.token.roomID, generation: entry.generation,
                              token: grant.token)
            throw RoomCallFailure.notAccepted(.authorityLost)
        }
        entry.reservationDispatched = true
    }

    public func abortReservation(_ grant: RoomReservation) async -> Bool {
        guard let entry = entries[grant.token.roomID], entry.token == grant.token,
              entry.heldReservation == grant, !entry.reservationDispatched,
              let lane = entry.lane else { return false }
        let aborted = await lane.abortReservation(grant)
        if aborted, entries[grant.token.roomID] === entry, entry.heldReservation == grant {
            entry.heldReservation = nil
            entry.reservationDispatched = false
        }
        return aborted
    }

    /// 重复的完成通知不会让执行器状态失效两次。屏障一直保持到失效操作结束；
    /// 之后通道才可完成并接受下一轮次。
    /// A different held grant proves the preceding lane already settled. Its
    /// late Host continuation cannot block completion of the current grant.
    public func finishReservation(
        _ grant: RoomReservation,
        completion: RoomReservationCompletion
    ) async -> Bool {
        guard let entry = entries[grant.token.roomID], entry.token == grant.token,
              (entry.phase == .ready || entry.phase == .draining),
              entry.heldReservation == grant, entry.reservationDispatched,
              entry.finishingReservation != grant, let lane = entry.lane,
              let executor = entry.executor else { return false }
        entry.finishingReservation = grant
        defer {
            if entries[grant.token.roomID] === entry, entry.finishingReservation == grant {
                entry.finishingReservation = nil
            }
        }
        let snapshot = await lane.snapshot()
        guard snapshot.hasReservation, entries[grant.token.roomID] === entry,
              entry.token == grant.token, isSafe(entry),
              entry.phase == .ready || entry.phase == .draining else {
            if !isSafe(entry) { scheduleAuthorityLoss(roomID: grant.token.roomID,
                                                   generation: entry.generation, token: grant.token) }
            return false
        }
        // 调用方取消不能缩短执行器失效流程，
        // 也不能把结果不明的 SQL 转成可安全释放的屏障。
        let invalidation = Task.detached { await executor.invalidateReservation(grant) }
        await invalidation.value
        guard entries[grant.token.roomID] === entry,
              entry.token == grant.token, entry.finishingReservation == grant,
              isSafe(entry), entry.phase == .ready || entry.phase == .draining else {
            if !isSafe(entry) { scheduleAuthorityLoss(roomID: grant.token.roomID,
                                                   generation: entry.generation, token: grant.token) }
            return false
        }
        let finished = await lane.finishReservation(grant, completion: completion)
        if let reservationFinishObserver { await reservationFinishObserver(grant) }
        // The lane has already released its permit and may have admitted a
        // successor while this continuation was suspended. Never clear that
        // successor's Host capability with the old grant's completion.
        if finished, entries[grant.token.roomID] === entry, entry.heldReservation == grant {
            entry.heldReservation = nil
            entry.reservationDispatched = false
        }
        return finished
    }

    /// 在向任何通道让出执行权前关闭准入。已接受的调用和预留
    /// 继续持有租约，直到其事务结束。
    public func beginDrain() async {
        // A successful drain proof permanently closes this Host instance,
        // including when startup has not yet reached start(). Otherwise a late
        // startup callback could reopen admission after ownership was retired.
        draining = true
        authorityChanges.continuation.yield(())
        guard accepting else { return }
        accepting = false
        hostAdmission.close()
        qualificationWatchdog?.cancel(); qualificationWatchdog = nil
        idleTask?.cancel()
        idleDelay?.cancel()
        for entry in Array(entries.values) { beginRetirement(entry, uncertain: false) }
    }

    public func drain(deadline: ContinuousClock.Instant) async -> RoomActivationDrainResult {
        await beginDrain()
        while !entries.isEmpty && clock.now < deadline {
            do { try await clock.sleep(for: .milliseconds(10)) }
            catch { break }
        }
        return .init(completed: entries.isEmpty, remainingRooms: entries.count,
                     proof: entries.isEmpty ? .init(host: identity) : nil)
    }

    public func stop(deadline: ContinuousClock.Instant) async -> RoomActivationDrainResult {
        await drain(deadline: deadline)
    }

    private func readyEntry(_ token: RoomActivationToken) throws -> Entry {
        guard accepting, let entry = entries[token.roomID], entry.token == token else {
            throw RoomCallFailure.notAccepted(.staleActivation)
        }
        guard entry.phase == .ready else { throw RoomCallFailure.notAccepted(.retired) }
        guard isSafe(entry) else {
            scheduleAuthorityLoss(roomID: token.roomID, generation: entry.generation, token: token)
            throw RoomCallFailure.notAccepted(.authorityLost)
        }
        return entry
    }

    private func isSafe(_ entry: Entry) -> Bool {
        guard hasQualification(entry) else { return false }
        return entry.phase == .draining || entry.placementAdmission?() == true
    }

    private func pumpActivations() {
        guard accepting, qualification.snapshot() != nil else { return }
        while runningActivations < configuration.maximumConcurrentRestores, !activationQueue.isEmpty {
            let roomID = activationQueue.removeFirst()
            guard let entry = entries[roomID], entry.phase == .acquiring else { continue }
            guard hasQualification(entry) else { beginRetirement(entry, uncertain: true); continue }
            runningActivations += 1
            let generation = entry.generation
            entry.activationJobRunning = true
            Task { [weak self] in await self?.activateEntry(roomID: roomID, generation: generation) }
        }
    }

    private func activateEntry(roomID: RoomID, generation: UUID) async {
        defer { activationFinished(roomID: roomID, generation: generation) }
        guard let entry = entries[roomID], entry.generation == generation,
              entry.phase == .acquiring else { return }
        guard accepting, hasQualification(entry) else { beginRetirement(entry, uncertain: true); return }
        do {
            let grant = try placement.grant(roomID: roomID, owner: entry.owner)
            guard grant.host == identity, activationCounter < UInt32.max else {
                throw RoomCallFailure.notAccepted(.staleActivation)
            }
            activationCounter += 1
            let token = RoomActivationToken(roomID: roomID, owner: entry.owner,
                activationEpoch: try grant.activationEpoch(counter: activationCounter), host: identity)
            let admission = try placement.admission(for: token)
            guard admission(), hasQualification(entry) else {
                throw RoomCallFailure.notAccepted(.staleActivation)
            }
            entry.token = token
            entry.placementAdmission = admission
            entry.phase = .restoring
            let executor = factory.make(token)
            entry.executor = executor
            entry.restoreInFlight = true
            let restoreDeadline = min(clock.now + configuration.callTimeout.duration,
                                      qualification.snapshot()?.validUntil ?? clock.now)
            entry.restoreTimer = Task { [weak self] in
                do {
                    try await ContinuousClock().sleep(until: restoreDeadline)
                    await self?.restoreTimedOut(roomID: roomID, generation: generation, token: token)
                } catch { }
                // Cancel requests do not settle the task. Release its handle
                // only after sleep/timeout handling actually returns; a late
                // predecessor cannot clear a successor's deadline ownership.
                await self?.restoreTimerSettled(roomID: roomID, generation: generation)
            }
            do {
                let restoration = RoomActivationRestorationContext(token: token,
                    deadline: restoreDeadline, lifetime: lifetime(token: token, generation: generation), check: { [weak self] in
                        guard let self else { throw RoomCallFailure.notAccepted(.retired) }
                        try await self.validateRestoration(token: token, generation: generation)
                    })
                try await restoration.validate()
                try await executor.restore(restoration)
                entry.restoreInFlight = false
                entry.restoreTimer?.cancel()
                guard entries[roomID] === entry else { await executor.close(); return }
                guard entry.phase == .restoring, isSafe(entry), clock.now < restoreDeadline else {
                    beginRetirement(entry, uncertain: true)
                    return
                }
                let authority = RoomExecutionAuthority(admission: admission,
                    qualification: qualification, generation: entry.qualificationGeneration, hostAdmission: hostAdmission)
                entry.executionAuthority = authority
                entry.lane = RoomTurnLane(
                    token: token, configuration: configuration, budget: budget,
                    classify: classify, execute: { [authority, activity] turn in
                        // Retirement closes authority synchronously before the lane's
                        // asynchronous drain callback; already dispatched SQL retains ownership.
                        guard let validUntil = authority.deadline() else { return .rolledBack(.authorityLost) }
                        let context = RoomTurnContext(token: turn.context.token, turnID: turn.context.turnID,
                            batchDeadline: turn.context.batchDeadline, activationValidUntil: validUntil,
                            queueWaitDuration: turn.context.queueWaitDuration)
                        activity.executingTurns.wrappingAdd(1, ordering: .relaxed)
                        defer { activity.executingTurns.wrappingSubtract(1, ordering: .relaxed) }
                        return await executor.execute(.init(context: context, items: turn.items))
                    },
                    onUncertain: { [weak self] token in
                        // 通道消费方绝不等待退役完成。
                        await self?.scheduleAuthorityLoss(roomID: token.roomID,
                                                      generation: generation, token: token)
                    }
                )
                entry.phase = .ready
                if hasSharedAdmission { readyRoomCount += 1 }
                scheduleIdleProbe(entry, at: entry.lane!.idleDeadline(timeout: configuration.idleTimeout.duration))
                authority.setPhase(.ready)
                let handle = RoomExecutionHandle(token: token, lane: entry.lane!, authority: authority)
                executionHandles.set(handle, for: roomID)
                clearPending(entry)
                completeWaiters(entry, result: .success(.ready(token)))
            } catch {
                entry.restoreInFlight = false
                entry.restoreTimer?.cancel()
                guard entries[roomID] === entry else { await executor.close(); return }
                completeWaiters(entry, result: .failure(RoomCallFailure.notAccepted(.unavailable)))
                beginRetirement(entry, uncertain: false)
            }
        } catch {
            guard entries[roomID] === entry else { return }
            finishPending(entry, result: .failure(error))
        }
    }

    private func activationFinished(roomID: RoomID, generation: UUID) {
        if let entry = entries[roomID], entry.generation == generation {
            entry.activationJobRunning = false
        }
        runningActivations -= 1
        pumpActivations()
    }

    private func lifetime(token: RoomActivationToken, generation: UUID) -> RoomActivationLifetime {
        .init(token: token, begin: { [weak self] id, deadline in
            guard let self else { throw RoomCallFailure.notAccepted(.retired) }
            return try await self.beginLifetimePin(token: token, generation: generation, id: id, deadline: deadline)
        }, validate: { [weak self] in
            guard let self else { throw RoomCallFailure.notAccepted(.retired) }
            try await self.validateLifetime(token: token, generation: generation)
        }, finish: { [weak self] id in
            await self?.finishLifetimePin(token: token, generation: generation, id: id)
        })
    }

    private func validateLifetime(token: RoomActivationToken, generation: UUID) throws {
        guard accepting, let entry = entries[token.roomID], entry.generation == generation,
              entry.token == token, entry.phase == .restoring || entry.phase == .ready,
              isSafe(entry) else { throw RoomCallFailure.notAccepted(.staleActivation) }
    }

    private func beginLifetimePin(token: RoomActivationToken, generation: UUID,
                                  id: UUID, deadline: ContinuousClock.Instant) throws -> RoomActivationLifetime.Bounds {
        try Task.checkCancellation()
        try validateLifetime(token: token, generation: generation)
        guard let entry = entries[token.roomID], let proof = qualification.snapshot(), clock.now < deadline else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        // An RPC/SQL work budget is not the lifetime of successfully observed
        // authority. Keep the captured qualification bound for evidence, while
        // retaining the earlier caller deadline for actual work and settlement.
        let authorizationValidUntil = min(proof.validUntil, clock.now + .seconds(30))
        guard entry.lifetimePins.insert(id).inserted else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        entry.inFlightCalls += 1
        return .init(deadline: min(deadline, authorizationValidUntil), authorizationValidUntil: authorizationValidUntil)
    }

    private func finishLifetimePin(token: RoomActivationToken, generation: UUID, id: UUID) {
        guard let entry = entries[token.roomID], entry.generation == generation,
              entry.token == token, entry.lifetimePins.remove(id) != nil else { return }
        precondition(entry.inFlightCalls > 0)
        entry.inFlightCalls -= 1
    }

    private func validateRestoration(token: RoomActivationToken, generation: UUID) throws {
        guard accepting, let entry = entries[token.roomID], entry.generation == generation,
              entry.token == token, entry.phase == .restoring, entry.restoreInFlight else {
            throw RoomCallFailure.notAccepted(.staleActivation)
        }
        guard isSafe(entry) else { throw RoomCallFailure.notAccepted(.authorityLost) }
    }

    private func restoreTimedOut(roomID: RoomID, generation: UUID, token: RoomActivationToken) {
        guard let entry = entries[roomID], entry.generation == generation,
              entry.token == token, entry.restoreInFlight, entry.phase == .restoring else { return }
        beginRetirement(entry, uncertain: true)
    }

    private func restoreTimerSettled(roomID: RoomID, generation: UUID) {
        guard let entry = entries[roomID], entry.generation == generation else { return }
        entry.restoreTimer = nil
    }

    private func scheduleAuthorityLoss(roomID: RoomID, generation: UUID, token: RoomActivationToken) {
        guard let entry = entries[roomID], entry.generation == generation,
              entry.token == token else { return }
        beginRetirement(entry, uncertain: true)
    }

    private func beginRetirement(_ entry: Entry, uncertain: Bool) {
        subscriptionBlockedAtLastProbe.remove(entry.generation)
        guard entries[entry.roomID] === entry, entry.phase != .stopped else { return }
        removeIdleProbe(entry)
        if entry.phase == .uncertain || (entry.phase == .draining && !uncertain) { return }
        let wasReady = entry.phase == .ready
        if wasReady && hasSharedAdmission {
            precondition(readyRoomCount > 0)
            readyRoomCount -= 1
        }
        if entry.phase != .draining { retiringRooms += 1 }
        if uncertain { entry.phase = .uncertain; entry.idleRetirement = false }
        else if entry.phase != .uncertain { entry.phase = .draining }
        entry.executionAuthority?.setPhase(entry.phase)
        // Keep a closed handle until retirement completes so exact callers retain
        // the existing retired result; process drain removes public admission immediately.
        if !accepting {
            executionHandles.removeIfMatching(roomID: entry.roomID, token: entry.token)
        }
        completeWaiters(entry, result: .failure(RoomCallFailure.notAccepted(
            uncertain ? .authorityLost : .retired
        )))
        if let lane = entry.lane {
            Task {
                if uncertain { await lane.loseExecutionAuthority() }
                else { await lane.beginDrain() }
            }
        }
        guard entry.retireTask == nil else { return }
        let roomID = entry.roomID
        let generation = entry.generation
        entry.retireTask = Task { [weak self] in
            await self?.retireLoop(roomID: roomID, generation: generation)
        }
    }

    private func retireLoop(roomID: RoomID, generation: UUID) async {
        var retryDelayMilliseconds: Int64 = 25
        while true {
            guard let entry = entries[roomID], entry.generation == generation else { return }
            if !entry.activationJobRunning && !entry.restoreInFlight &&
                entry.inFlightCalls == 0 && (entry.executionAuthority?.inFlight ?? 0) == 0 && entry.finishingReservation == nil {
                let laneSnapshot = await entry.lane?.snapshot()
                guard entries[roomID] === entry else { return }
                if laneSnapshot == nil || (laneSnapshot!.executingCount == 0 &&
                                           laneSnapshot!.queuedCount == 0 && !laneSnapshot!.hasReservation) {
                    if await closeAndRelease(entry) { return }
                    retryDelayMilliseconds = min(retryDelayMilliseconds * 2, 5_000)
                }
            }
            do { try await clock.sleep(for: .milliseconds(retryDelayMilliseconds)) }
            catch { return }
        }
    }

    private func closeAndRelease(_ entry: Entry) async -> Bool {
        guard entries[entry.roomID] === entry else { return true }
        if !entry.executorClosed {
            entry.executorClosed = true
            await entry.executor?.close()
        }
        guard entries[entry.roomID] === entry else { return true }
        if let lane = entry.lane {
            guard await lane.completeRetirement() else { return false }
        }
        entry.restoreTimer?.cancel()
        removeIdleProbe(entry)
        clearPending(entry)
        retiringRooms -= 1
        entry.phase = .stopped
        entry.executionAuthority?.setPhase(.stopped)
        executionHandles.removeIfMatching(roomID: entry.roomID, token: entry.token)
        entries.removeValue(forKey: entry.roomID)
        if idleRetirementsInFlight.remove(entry.generation) != nil,
           let next = idleDeadlines.first, next.deadline <= clock.now {
            idleDelay?.cancel()
        }
        // Count the completed native lifecycle, never an idle scan or the
        // start of a drain which may still own SQL, pins or reservations.
        if entry.idleRetirement { completedIdleRetirements += 1 }
        return true
    }

    private func finishPending(_ entry: Entry, result: Result<RoomActivationResolution, any Error>) {
        guard entries[entry.roomID] === entry else { return }
        removeIdleProbe(entry)
        clearPending(entry)
        completeWaiters(entry, result: result)
        entries.removeValue(forKey: entry.roomID)
    }

    private func completeWaiters(_ entry: Entry, result: Result<RoomActivationResolution, any Error>) {
        let waiters = entry.waiters
        entry.waiters.removeAll()
        waiterCount -= waiters.count
        for waiter in waiters.values {
            waiter.timer.cancel()
            if waiter.deadline <= clock.now {
                waiter.continuation.resume(throwing: RoomCallFailure.notAccepted(.deadlineExceeded))
            } else {
                waiter.continuation.resume(with: result)
            }
        }
    }

    private func clearPending(_ entry: Entry) {
        if entry.countedPending {
            entry.countedPending = false
            pendingRooms -= 1
        }
    }

    private func removeWaiter(roomID: RoomID, generation: UUID, waiterID: UUID,
                              reason: RoomFailureReason) {
        guard let entry = entries[roomID], entry.generation == generation,
              let waiter = entry.waiters.removeValue(forKey: waiterID) else { return }
        waiterCount -= 1
        waiter.timer.cancel()
        waiter.continuation.resume(throwing: RoomCallFailure.notAccepted(reason))
        // Acquiring jobs become actual owners before their Task is created.
        // Never remove started work or execution authority just because its caller leaves.
        if entry.waiters.isEmpty, !entry.activationJobRunning, entry.phase == .acquiring {
            activationQueue.removeAll { $0 == roomID }
            clearPending(entry)
            entries.removeValue(forKey: roomID)
            pumpActivations()
        }
    }

    private func scheduleIdleProbe(_ entry: Entry, at deadline: ContinuousClock.Instant) {
        guard accepting, entries[entry.roomID] === entry, entry.phase == .ready else { return }
        idleDeadlines.remove(entry.generation)
        idleDeadlines.insert(id: entry.generation, deadline: deadline)
        idleRooms[entry.generation] = entry.roomID
    }

    private func removeIdleProbe(_ entry: Entry) {
        idleDeadlines.remove(entry.generation)
        idleRooms.removeValue(forKey: entry.generation)
    }

    private func idleLoop() async {
        let interval = min(configuration.idleTimeout.duration, .seconds(1))
        while accepting {
            if idleRetirementsInFlight.count >= maximumIdleRetirements
                || (!pressureRequested && idleDeadlines.first.map({ $0.deadline > clock.now }) != false) {
                let delay = Task<Void, Never> { try? await Task.sleep(for: interval) }
                idleDelay = delay
                await delay.value
                idleDelay = nil
            }
            guard accepting else { return }
            idleMaintenancePassCount &+= 1
            var probe = SynchronousActorTurnProbe.start("host_idle_scan")
            let pressure = pressureRequested && entries.count >= configuration.maximumActiveRooms
            pressureRequested = false
            let ttl = configuration.idleTimeout.duration
            let grace = pressure ? min(ttl, .seconds(1)) : ttl
            let cut = clock.now + (ttl - grace)
            var remainingProbes = pressure ? 8 : Int.max
            // Idle closures may publish terminal authorization and trigger
            // Gateway repairs. Do not release an entire expired cohort at once.
            var availableRetirements = maximumIdleRetirements - idleRetirementsInFlight.count
            while availableRetirements > 0, remainingProbes > 0,
                  let due = idleDeadlines.first, due.deadline <= cut {
                remainingProbes -= 1
                idleDeadlines.remove(due.id)
                guard let roomID = idleRooms.removeValue(forKey: due.id), let entry = entries[roomID],
                      entry.generation == due.id, entry.phase == .ready, let lane = entry.lane else { continue }
                idleRoomProbeCount &+= 1
                subscriptionBlockedAtLastProbe.remove(entry.generation)
                guard entry.inFlightCalls == 0, (entry.executionAuthority?.inFlight ?? 0) == 0 else {
                    scheduleIdleProbe(entry, at: pressure ? clock.now + ttl : clock.now + interval)
                    continue
                }
                let next = lane.idleDeadline(timeout: configuration.idleTimeout.duration)
                if next > cut {
                    scheduleIdleProbe(entry, at: next)
                    continue
                }
                var effectiveCutoff = clock.now - grace
                probe?.finish(); probe = nil
                if let check = entry.executor?.hasLiveSubscriptions, await check() {
                    if let subscribedTTL = configuration.idleEvictSubscribedAfter?.duration {
                        let subscribedDeadline = lane.idleDeadline(timeout: subscribedTTL)
                        if subscribedDeadline > clock.now {
                            if entries[entry.roomID] === entry, entry.phase == .ready {
                                subscriptionBlockedAtLastProbe.insert(entry.generation)
                                scheduleIdleProbe(entry, at: subscribedDeadline)
                            }
                            probe = SynchronousActorTurnProbe.start("host_idle_scan")
                            continue
                        }
                        effectiveCutoff = min(effectiveCutoff, clock.now - subscribedTTL)
                    } else {
                        if entries[entry.roomID] === entry, entry.phase == .ready {
                            subscriptionBlockedAtLastProbe.insert(entry.generation)
                            scheduleIdleProbe(entry, at: clock.now + configuration.idleTimeout.duration)
                        }
                        probe = SynchronousActorTurnProbe.start("host_idle_scan")
                        continue
                    }
                }
                let claimed = await lane.beginIdleDrain(ifLastActivityAtOrBefore: effectiveCutoff)
                probe = SynchronousActorTurnProbe.start("host_idle_scan")
                guard entries[entry.roomID] === entry, entry.phase == .ready else { continue }
                if claimed {
                    entry.idleRetirement = true
                    idleRetirementsInFlight.insert(entry.generation)
                    availableRetirements -= 1
                    beginRetirement(entry, uncertain: false)
                } else {
                    scheduleIdleProbe(entry, at: max(pressure ? clock.now + ttl : clock.now + interval,
                        lane.idleDeadline(timeout: configuration.idleTimeout.duration)))
                }
            }
            probe?.finish()
        }
    }

    private final class Entry {
        let roomID: RoomID
        let owner: RoomDataOwner
        let generation = UUID()
        var phase: RoomActivationPhase = .acquiring
        var countedPending = true
        var activationJobRunning = false
        var waiters: [UUID: Waiter] = [:]
        var token: RoomActivationToken?
        var placementAdmission: (@Sendable () -> Bool)?
        var executionAuthority: RoomExecutionAuthority?
        var lane: RoomTurnLane<Request, Response>?
        var executor: RoomActivationExecutor<Request, Response>?
        var executorClosed = false
        var idleRetirement = false
        var restoreInFlight = false
        var lifetimePins: Set<UUID> = []
        var inFlightCalls = 0
        var finishingReservation: RoomReservation?
        var heldReservation: RoomReservation?
        var reservationDispatched = false
        var restoreTimer: Task<Void, Never>?
        var retireTask: Task<Void, Never>?

        let qualificationGeneration: UUID

        init(roomID: RoomID, owner: RoomDataOwner, qualificationGeneration: UUID) {
            self.roomID = roomID
            self.owner = owner
            self.qualificationGeneration = qualificationGeneration
        }
    }

    private struct Waiter {
        let continuation: CheckedContinuation<RoomActivationResolution, any Error>
        let timer: Task<Void, Never>
        let deadline: ContinuousClock.Instant
    }
}

public extension RoomActivationHost where Request == RoomRequest, Response == RoomResponse {
    /// Pure state snapshots pin each exact ready activation until the actual
    /// owner SQL settles, independently of the room's command lane.
    func invokeRecoveryBatch(items: [RoomRecoveryBatchCallItem],
                             deadline: ContinuousClock.Instant) async -> [RoomRecoveryBatchCallOutcome] {
        func rejected(_ item: RoomRecoveryBatchCallItem, _ failure: RoomCallFailure) -> RoomRecoveryBatchCallOutcome {
            .init(token: item.token, query: item.query, outcome: .failure(failure))
        }
        guard !items.isEmpty, items.count <= 100, let execute = factory.recoveryBatch,
              items.allSatisfy({ $0.query.kind == .state && $0.token.roomID == $0.query.roomID && $0.token.host == identity }),
              Set(items.map { RecoveryPair(room: $0.token.roomID, viewer: $0.query.actorUserID) }).count == items.count,
              Set(items.map { $0.token.owner }).count == 1 else {
            return items.map { rejected($0, .notAccepted(.invalidRequest)) }
        }
        let requestBytes = ActorPayloadBudget.retainedBytes(of: items.map {
            RoomRecoveryRetainedItem(token: $0.token, query: $0.query)
        })
        guard requestBytes <= 64 * 1_024 else {
            return items.map { rejected($0, .notAccepted(.invalidRequest)) }
        }
        let end = min(deadline, items.map(\.deadline).min()!)
        guard started, accepting, recoveryBatchesInFlight < 4 else {
            return items.map { rejected($0, .notAccepted(accepting ? .overloaded : .retired)) }
        }
        guard !Task.isCancelled, clock.now < end else {
            return items.map { rejected($0, .notAccepted(Task.isCancelled ? .cancelled : .deadlineExceeded)) }
        }
        let rooms = Dictionary(grouping: items.indices, by: { items[$0].token.roomID })
        var failures: [Int: RoomCallFailure] = [:]
        var pins: [RoomID: Entry] = [:]
        // Synchronous exact lifecycle admission: no room is held while waiting
        // for another room's command lane. SQL remains the token authority.
        for (room, indices) in rooms {
            let token = items[indices[0]].token
            do {
                guard indices.allSatisfy({ items[$0].token == token }) else {
                    throw RoomCallFailure.notAccepted(.staleActivation)
                }
                pins[room] = try readyEntry(token)
            } catch {
                let failure = (error as? RoomCallFailure) ?? .notAccepted(.unavailable)
                for index in indices { failures[index] = failure }
            }
        }
        let selected = items.indices.filter { failures[$0] == nil }
        var answers: [Int: RoomRecoveryBatchCallOutcome] = [:]
        if !selected.isEmpty {
            recoveryBatchesInFlight += 1
            for entry in pins.values { entry.inFlightCalls += 1 }
            defer {
                recoveryBatchesInFlight -= 1
                for entry in pins.values { entry.inFlightCalls -= 1 }
            }
            let selectedItems = selected.map {
                RoomRecoveryBatchCallItem(token: items[$0].token, query: items[$0].query, deadline: end)
            }
            // Cancellation/retirement cannot release pins before the actual
            // owned callback settles. A SELECT failure never invalidates write
            // hints or makes an uncommitted write outcome certain.
            let completion = await execute(selectedItems)
            switch completion {
            case .committed(let values):
                if values.count == selected.count,
                   ActorPayloadBudget.retainedBytes(of: values) <= 256 * 1_024, zip(selectedItems, values).allSatisfy({
                    $0.0.token == $0.1.token && $0.0.query == $0.1.query
                }) {
                    for (index, value) in zip(selected, values) { answers[index] = value }
                } else {
                    for index in selected { failures[index] = .outcomeUnknown }
                }
            case .rolledBack(let reason):
                for index in selected { failures[index] = .rolledBack(reason) }
            case .outcomeUnknown:
                for index in selected { failures[index] = .outcomeUnknown }
            }
            for index in selected {
                let token = items[index].token
                let pin = pins[token.roomID]!
                let failure: RoomCallFailure?
                if Task.isCancelled { failure = .notAccepted(.cancelled) }
                else if clock.now >= min(end, items[index].deadline) { failure = .notAccepted(.deadlineExceeded) }
                else if entries[token.roomID] !== pin || pin.token != token { failure = .notAccepted(.staleActivation) }
                else if !isSafe(pin) { failure = .notAccepted(.authorityLost) }
                else if !accepting || pin.phase != .ready { failure = .notAccepted(.retired) }
                else { failure = nil }
                // Preserve unknown as unknown; never turn it into safe retry.
                if let failure, let answer = answers[index], case .result = answer.outcome {
                    answers.removeValue(forKey: index); failures[index] = failure
                }
            }
        }
        return items.indices.map { index in
            if let answer = answers[index] {
                if case .result = answer.outcome, ContinuousClock.now >= min(end, items[index].deadline) {
                    return rejected(items[index], .notAccepted(.deadlineExceeded))
                }
                return answer
            }
            return rejected(items[index], failures[index] ?? .outcomeUnknown)
        }
    }

    private struct RecoveryPair: Hashable { let room: RoomID; let viewer: UserID }
}

/// 64 分片互斥路由表，消除热路径房间句柄查询在单锁上的竞争。
private final class StripedRoomExecutionHandles<Request: Sendable, Response: Sendable>: Sendable {
    private static var stripeCount: Int { 64 }
    private static var stripeMask: Int { 63 }

    private final class Stripe: Sendable {
        let handles = Mutex<[RoomID: RoomExecutionHandle<Request, Response>]>([:])
    }

    private let stripes: [Stripe]

    init() {
        self.stripes = (0 ..< Self.stripeCount).map { _ in Stripe() }
    }

    @inline(__always)
    private func stripeIndex(for roomID: RoomID) -> Int {
        roomID.hashValue & Self.stripeMask
    }

    @inline(__always)
    func handle(for roomID: RoomID) -> RoomExecutionHandle<Request, Response>? {
        stripes[stripeIndex(for: roomID)].handles.withLock { $0[roomID] }
    }

    @inline(__always)
    func set(_ handle: RoomExecutionHandle<Request, Response>, for roomID: RoomID) {
        stripes[stripeIndex(for: roomID)].handles.withLock { $0[roomID] = handle }
    }

    @inline(__always)
    func removeIfMatching(roomID: RoomID, token: RoomActivationToken?) {
        stripes[stripeIndex(for: roomID)].handles.withLock { handles in
            if handles[roomID]?.token == token {
                handles.removeValue(forKey: roomID)
            }
        }
    }
}
