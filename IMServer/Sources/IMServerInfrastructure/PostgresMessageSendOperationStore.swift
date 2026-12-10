import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import SQLKit
import NIOCore
import PostgresNIO
import Synchronization

public struct PostgresMessageSendOperationStore:Sendable {
    private var database:any Database
    private let initializationDatabase: any Database
    private var executionPrepared = false
    private var postCommitWork: OwnerPostCommitWork?

    private func afterCommit(_ action: @escaping @Sendable () async -> Void) async {
        if let postCommitWork { postCommitWork.append(action) }
        else { await action() }
    }
    private var writes:PostgresRoomWriteStore
    private let clock:@Sendable () -> Date
    private let committedMessageObserver: (any CommittedMessageBatchObserving)?
    private let sendOperationMetrics: SendOperationBatchMetrics?
    private let preparationOwner = UUID()
    private let preparationMemory = SendPreparationResultMemory()
    private let roomAcceptance = DirectRoomSendAcceptanceMemory()

    package func installSendInitialization(_ initialization: RoomSendInitialization) async {
        roomAcceptance.install(initialization)
    }

    package func invalidateSendState(token: RoomActivationToken) async {
        roomAcceptance.invalidate(token)
    }
    private var pinnedOwnerConnection: BorrowedRoomConnection?
    private var messageConnectionGate: MessageWriteConnectionGate?
    private var pinnedOwnerConnectionIsUsable: (@Sendable () -> Bool)?
    private var ownerTransactionObserver: (@Sendable (Int32, Bool, Int) async throws -> Void)?
    /// Opt in only when database and writes read the same physical owner.
    /// Control reservations still run after the owner connection is released.
    public init(database:any Database,writes:PostgresRoomWriteStore,clock:@escaping @Sendable () -> Date = Date.init, committedMessageObserver: (any CommittedMessageBatchObserving)? = nil, sendOperationMetrics: SendOperationBatchMetrics? = nil,
                initializationDatabase: (any Database)? = nil) {
        self.database=(database as? EventLoopBalancedDatabase)?.usingObservationSource(.durableOwner) ?? database
        let reader = initializationDatabase ?? database
        self.initializationDatabase = (reader as? EventLoopBalancedDatabase)?.usingObservationSource(.roomSendInitialization) ?? reader
        self.writes=writes;self.clock=clock;self.committedMessageObserver=committedMessageObserver
        self.sendOperationMetrics=sendOperationMetrics
    }
    /// Binds a runtime-owned actual operation, never a queued preparation.
    /// The runtime must retain this execution through the complete SQL future.
    func usingPolicyExecution(_ execution: RoomPolicyExecution) throws -> Self {
        var copy = self
        copy.writes = try writes.usingActivationScope(.init(tokens: [execution.activation], reliesOnRuntimeLifecycle: true))
            .usingPolicyExecution(execution)
        return copy
    }

    package func ownsPreparedBatch(_ prepared: borrowing PreparedMessageSendBatch) -> Bool {
        prepared.owner == preparationOwner
    }

    public func send(_ command: MessageSendOperationCommand, token: RoomActivationToken,
        capacityProfile: CapacityProfile, identifiers: AcceptanceIdentifiers) async throws -> MessageSendOperationRecoveryResult {
        guard let messageID = identifiers.messageID.uuidValue, let eventID = identifiers.eventID.uuidValue else {
            throw MessageOperationValidationError.invalidReceipt
        }
        let nextEvent = Mutex(false)
        let factory = AcceptanceIDFactory(makeUUID: {
            nextEvent.withLock { next in
                defer { next.toggle() }
                return next ? eventID : messageID
            }
        })
        let results = try await sendBatch([command], token: token, capacityProfile: capacityProfile,
            identifiers: factory, now: clock)
        guard results.count == 1, case .sendOperation(let result) = results[0] else {
            throw MessageOperationValidationError.invalidReceipt
        }
        return result
    }

    /// Uses the same Policy Owner preparation and room execution as the Actor path.
    public func sendBatch(_ commands: [MessageSendOperationCommand], token: RoomActivationToken,
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date) async throws -> [RoomMessagingResult] {
        guard let policies = writes.currentPolicyAuthorizations else {
            throw ActorContractError.invalidConfiguration("message policy preparation required")
        }
        let prepared = try await policies.prepareOwnerBatches(store: self, requests: [
            .init(commands: commands, token: token, deadline: RoomSQLDeadline.boundedTransactionDeadline())
        ], now: now)[0].get()
        return try await executePreparedSendBatch(prepared, capacityProfile: capacityProfile,
            identifiers: identifiers, now: now)
    }

    /// Retains actual permits around the physical SQL future, never in queued
    /// handles. All promotions complete before the first connection is borrowed.
    private func withPreparedPolicies<Value: Sendable>(_ prepared: PreparedMessageSendBatch,
        operation: @escaping @Sendable (PreparedMessageSendBatch) async throws -> Value) async throws -> Value {
        guard prepared.owner == preparationOwner else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        guard let policy = prepared.policyPreparations.first else { return try await operation(prepared) }
        let sendTrace = SendPathTrace.current, promotionStartedAt = ContinuousClock.now
        let connectionTimeline = OwnerConnectionTimeline.current
        // The policy task owns execution lifetime independently of its caller.
        // Explicitly carry the physical loan's preference across that detached
        // boundary, including recursive promotions.
        return try await policy.runtime.executePreparedBatch(policy,
            executorPreference: pinnedOwnerConnection?.taskExecutor) { execution in
            try await SendPathTrace.$current.withValue(sendTrace) {
            try await OwnerConnectionTimeline.$current.withValue(connectionTimeline) {
            sendTrace?.record("permission_promotion", from: promotionStartedAt)
            var rebound = prepared
            guard rebound.token == execution.activation else { throw RoomActorStateError.activationChanged }
            let scoped = try self.writes.usingActivationScope(.init(tokens: [rebound.token], reliesOnRuntimeLifecycle: true)).usingPolicyExecution(execution)
            var preparations = rebound.preparations
            for command in rebound.commands where try policy.contains(command.command) {
                preparations[try PreparedSendKey(command)] = try scoped.operationBatchScopedStore(for: command.command)
            }
            rebound.preparations = preparations
            rebound.policyPreparations.removeFirst()
            return try await self.withPreparedPolicies(rebound, operation: operation)
            }
            }
        }
    }

    /// Prepares current Policy Owner permissions independently for each room.
    /// No durable authorization reservation is created during preparation.
    func prepareOwnerBatches(_ requests: [MessageSendPreparationRequest],
        policyDirectory: PostgresRoomPolicyAuthorizationDirectory,
        now: @escaping @Sendable () -> Date) async throws
        -> [Result<PreparedMessageSendBatch, any Error>] {
        let inputs = try await readOwnerPreparationInputs(requests, now: now)
        // One Room Actor turn supplies one request. Keep preparation on its
        // calling task and reserve the group for truly independent requests.
        if inputs.count == 1, let input = inputs.first {
            do {
                let prepared = try await prepareOwnerPolicyInput(input.get(), policyDirectory: policyDirectory)
                return [.success(prepared)]
            } catch {
                return [.failure(error)]
            }
        }
        var results = Array<Result<PreparedMessageSendBatch, any Error>?>(repeating: nil, count: inputs.count)
        await withTaskGroup(of: (Int, Result<PreparedMessageSendBatch, any Error>).self) { group in
            var next = 0
            func enqueue(_ index: Int) {
                group.addTask {
                    do {
                        return (index, .success(try await prepareOwnerPolicyInput(inputs[index].get(),
                            policyDirectory: policyDirectory)))
                    } catch { return (index, .failure(error)) }
                }
            }
            while next < min(8, inputs.count) { enqueue(next); next += 1 }
            for await (index, result) in group {
                results[index] = result
                if next < inputs.count { enqueue(next); next += 1 }
            }
        }
        return try results.map { guard let result = $0 else { throw MessageOperationValidationError.invalidReceipt }; return result }
    }

    /// Current policy preparation reads only bounded recent results in memory.
    /// The opaque input can be retained through policy demand; it never grants
    /// execution authority; the accepted Actor turn owns the execution lifetime.
    package func readOwnerPreparationInputs(_ requests: [MessageSendPreparationRequest],
        now: @escaping @Sendable () -> Date) async throws
        -> [Result<OwnerMessageSendPreparationInput, any Error>] {
        guard writes.currentPolicyAuthorizations != nil else {
            throw ActorContractError.invalidConfiguration("message policy preparation required")
        }
        let preparationReadStartedAt = ContinuousClock.now
        defer { SendPathTrace.current?.record("prepare_inputs", from: preparationReadStartedAt) }
        guard !requests.isEmpty, requests.count <= 128,
              requests.reduce(0, { $0 + $1.commands.count }) <= 256 else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        try Task.checkCancellation()
        let inherited = RoomSQLDeadline.current
        var results = Array<Result<OwnerMessageSendPreparationInput, any Error>?>(repeating: nil, count: requests.count)
        var selected: [(Int, ContinuousClock.Instant)] = []
        for (index, request) in requests.enumerated() {
            do {
                guard !request.commands.isEmpty,
                      request.commands.allSatisfy({ $0.command.roomID == request.token.roomID }) else {
                    throw RoomCallFailure.notAccepted(.invalidRequest)
                }
                for command in request.commands { _ = try PostgresMessageSendResults.Key(command.identity); _ = try command.fingerprint }
                let deadline = inherited.map { min($0, request.deadline) } ?? request.deadline
                guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
                selected.append((index, deadline))
            } catch { results[index] = .failure(error) }
        }
        if !selected.isEmpty {
            let commands = selected.flatMap { requests[$0.0].commands }
            let snapshot = preparationMemory.snapshot(commands)
            let current = try timestamp(now())
            for (index, deadline) in selected {
                do {
                    guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
                    let request = requests[index]
                    let pending = try request.commands.filter {
                        snapshot[try PreparedSendKey($0)] == nil
                            && $0.firstSubmissionDeadlineMilliseconds > current
                            && $0.firstSubmissionDeadlineMilliseconds - current <= 86_400_000
                    }
                    results[index] = .success(.init(owner: preparationOwner,
                        request: .init(commands: request.commands, token: request.token, deadline: deadline),
                        pending: pending, preparationSnapshot: snapshot))
                } catch { results[index] = .failure(error) }
            }
        }
        return try results.map { guard let result = $0 else { throw MessageOperationValidationError.invalidReceipt }; return result }
    }

    /// Resumes the original immutable input. A different store, expired input
    /// or changed command/token cannot mint a prepared execution handle.
    func prepareOwnerPolicyInput(_ input: OwnerMessageSendPreparationInput,
        policyDirectory: PostgresRoomPolicyAuthorizationDirectory) async throws -> PreparedMessageSendBatch {
        guard input.owner == preparationOwner else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        try Task.checkCancellation()
        let request = input.request
        let deadline = RoomSQLDeadline.current.map { min($0, request.deadline) } ?? request.deadline
        guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        let policies: [RoomPolicyPreparation]
        let stateProbeStartedAt = ContinuousClock.now
        let needsInitialization: Bool
        if input.pending.isEmpty { needsInitialization = false }
        else { needsInitialization = roomAcceptance.needsInitialization(token: request.token) }
        SendPathTrace.current?.record("prepare_state_probe", from: stateProbeStartedAt)
        if needsInitialization {
            // Only cold/invalidated state creates parallel child tasks.
            async let initialized: Void = initializeRoomSendState(token: request.token)
            async let loadedPolicies = prepareRoomPolicies(input, directory: policyDirectory, deadline: deadline)
            (_, policies) = try await (initialized, loadedPolicies)
        } else {
            policies = try await prepareRoomPolicies(input, directory: policyDirectory, deadline: deadline)
        }
        try Task.checkCancellation()
        guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        var accepted: [PreparedSendKey: AcceptedDirectSend] = [:]
        let acceptanceStartedAt = ContinuousClock.now
        for policy in policies {
            guard let current = policy.currentDirectPolicy else { continue }
            for command in input.pending where try policy.contains(command.command) {
                if let decision = try roomAcceptance.accept(command: command.command, token: request.token,
                    policy: current, now: clock()) {
                    accepted[try PreparedSendKey(command)] = decision
                }
            }
        }
        SendPathTrace.current?.record("prepare_memory_acceptance", from: acceptanceStartedAt)
        let retainedByteBudget = request.commands.reduce(0) { total, command in
            let (sum, overflow) = total.addingReportingOverflow(command.estimatedRetainedBytes)
            return overflow ? Int.max : sum
        }
        return .init(owner: preparationOwner, commands: request.commands,
            retainedByteBudget: retainedByteBudget, token: request.token,
            preparations: [:], deadline: policies.reduce(deadline) { min($0, $1.deadline) },
            preparationSnapshot: input.preparationSnapshot, policyPreparations: policies, acceptedDirect: accepted)
    }

    private func initializeRoomSendState(token: RoomActivationToken) async throws {
        let startedAt = ContinuousClock.now
        defer { SendPathTrace.current?.record("prepare_room_state_initialization", from: startedAt) }
        try await roomAcceptance.initializeIfNeeded(token: token, database: initializationDatabase)
    }

    private func prepareRoomPolicies(_ input: OwnerMessageSendPreparationInput,
        directory: PostgresRoomPolicyAuthorizationDirectory, deadline: ContinuousClock.Instant) async throws -> [RoomPolicyPreparation] {
        let request = input.request
        var policies: [RoomPolicyPreparation] = []
        if !input.pending.isEmpty {
            let registryStartedAt = ContinuousClock.now
            let registry = try await RoomSQLDeadline.withDeadline(deadline) {
                try await directory.registry(token: request.token)
            }
            SendPathTrace.current?.record("prepare_registry", from: registryStartedAt)
            if input.pending.count == 1, let operation = input.pending.first {
                guard let user = operation.command.senderUserID.uuidValue else {
                    throw RoomCallFailure.notAccepted(.invalidRequest)
                }
                let runtimeStartedAt = ContinuousClock.now
                let runtime = try await registry.runtime(sender: user, token: request.token)
                SendPathTrace.current?.record("prepare_runtime", from: runtimeStartedAt)
                let policyStartedAt = ContinuousClock.now
                let policy = try await runtime.prepareBatch(commands: [operation.command], callerDeadline: deadline)
                SendPathTrace.current?.record("prepare_policy_snapshot", from: policyStartedAt)
                return [policy]
            }
            let directions = Dictionary(grouping: input.pending, by: { $0.command.senderUserID })
            for sender in directions.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                guard let user = sender.uuidValue, let commands = directions[sender] else {
                    throw RoomCallFailure.notAccepted(.invalidRequest)
                }
                let runtimeStartedAt = ContinuousClock.now
                let runtime = try await registry.runtime(sender: user, token: request.token)
                SendPathTrace.current?.record("prepare_runtime", from: runtimeStartedAt)
                let policyStartedAt = ContinuousClock.now
                policies.append(try await runtime.prepareBatch(commands: commands.map(\.command), callerDeadline: deadline))
                SendPathTrace.current?.record("prepare_policy_snapshot", from: policyStartedAt)
            }
        }
        return policies
    }

    /// Only this store (or its immutable value copy) can execute the prepared
    /// handle. Receipt, owner epoch, activation and authorization are rechecked
    /// in the original transaction; preparation is never a write permission.
    /// Prepared permanent envelopes are immutable and bound to the complete
    /// command identity/fingerprint. Replays require no policy or write transaction.
    private func preparedReplay(_ prepared: borrowing PreparedMessageSendBatch) throws -> [RoomMessagingResult]? {
        guard !prepared.preparationSnapshot.isEmpty, !prepared.commands.isEmpty, prepared.deadline > .now,
              RoomSQLDeadline.current.map({ $0 > .now }) ?? true else { return nil }
        var values: [RoomMessagingResult] = []
        for command in prepared.commands {
            let identity = try command.identity, key = try PreparedSendKey(command)
            guard let row = prepared.preparationSnapshot[key] else { return nil }
            values.append(.sendOperation(try row.result(
                identity: identity, fingerprint: command.fingerprint, domain: command.command.fingerprint)))
        }
        try Task.checkCancellation()
        return values
    }

    public func executePreparedSendBatch(_ prepared: PreparedMessageSendBatch,
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date) async throws -> [RoomMessagingResult] {
        if !writes.contentReviewMode.enqueuesJobs,
           !prepared.commands.isEmpty,
           (prepared.acceptedDirect.count == prepared.commands.count || prepared.acceptedDirect.isEmpty),
           prepared.commands.allSatisfy({ $0.command.media.isEmpty && $0.command.mentions.isEmpty
               && $0.command.replyTo == nil && $0.command.forwardedFrom == nil }) {
            return try await executePreparedRoomSend(prepared, capacityProfile: capacityProfile,
                identifiers: identifiers, now: now)
        }
        return try await executePreparedScalarSendBatch(prepared, capacityProfile: capacityProfile,
            identifiers: identifiers, now: now)
    }

    private func executePreparedScalarSendBatch(_ prepared: PreparedMessageSendBatch,
                                        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
                                        now: @escaping @Sendable () -> Date) async throws -> [RoomMessagingResult] {
        guard prepared.owner == preparationOwner else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        if let replay = try preparedReplay(prepared) { return replay }
        if !executionPrepared {
            return try await withPreparedExecution {
                try await $0.executePreparedScalarSendBatch(prepared, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
            }
        }
        if !prepared.policyPreparations.isEmpty {
            return try await withPreparedPolicies(prepared) { upgraded in
                try await self.executePreparedScalarSendBatch(upgraded, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
            }
        }
        try Task.checkCancellation()
        let selectedDeadline = RoomSQLDeadline.current.map { min($0, prepared.deadline) } ?? prepared.deadline
        guard ContinuousClock.now < selectedDeadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        return try await RoomSQLDeadline.withDeadline(selectedDeadline) {
            do {
                let results = try await executePreparedBody(prepared, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
                await afterCommit { [preparationMemory, roomAcceptance] in
                    preparationMemory.remember(commands: prepared.commands, results: results)
                    roomAcceptance.invalidate(prepared.token)
                }
                return results
            } catch {
                roomAcceptance.invalidate(prepared.token)
                throw error
            }
        }
    }

    /// One room turn owns one transaction; other rooms never share its rollback.
    /// Confirmed pre-COMMIT rollback may retry the strict scalar implementation.
    public func executePreparedRoomSend(_ prepared: PreparedMessageSendBatch,
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date
    ) async throws -> [RoomMessagingResult] {
        guard prepared.owner == preparationOwner, !prepared.commands.isEmpty,
              prepared.commands.count <= 256 else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        if let replay = try preparedReplay(prepared) { return replay }
        if !executionPrepared {
            return try await withPreparedExecution {
                try await $0.executePreparedRoomSend(prepared, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
            }
        }
        if !prepared.policyPreparations.isEmpty {
            return try await withPreparedPolicies(prepared) {
                try await self.executePreparedRoomSend($0, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
            }
        }
        let deadline = RoomSQLDeadline.current.map { min($0, prepared.deadline) } ?? prepared.deadline
        return try await RoomSQLDeadline.withDeadline(deadline) {
            if let gate = messageConnectionGate, let connection = pinnedOwnerConnection {
                let simple = !writes.contentReviewMode.enqueuesJobs && prepared.commands.allSatisfy {
                    $0.command.media.isEmpty && $0.command.mentions.isEmpty && $0.command.replyTo == nil && $0.command.forwardedFrom == nil
                }
                let keys = try prepared.commandPlan?.operationKeys ?? prepared.commands.map(PreparedSendKey.init)
                if simple, (keys.count == 1 || Set(keys).count == keys.count), ownerTransactionObserver == nil {
                    let fast = try await gate.withAccess(shared: true) {
                        var copy = self
                        copy.pinnedOwnerConnection = connection.independentQueryCycle()
                        return try await copy.executeSingleStatementRoomTurn(prepared,
                            capacityProfile: capacityProfile, identifiers: identifiers, now: now)
                    }
                    if let fast { return fast }
                }
                return try await gate.withAccess(shared: false) {
                    var copy = self
                    copy.messageConnectionGate = nil
                    let outcome: Result<[RoomMessagingResult], any Error>
                    do { outcome = .success(try await copy.executePreparedRoomSend(prepared,
                        capacityProfile: capacityProfile, identifiers: identifiers, now: now)) }
                    catch { outcome = .failure(error) }
                    do {
                        guard try await connection.physical.confirmReadyForQuery().get() == .idle else {
                            throw RoomTransactionOutcomeUnknown()
                        }
                    } catch {
                        try? await connection.physical.close().get()
                        if case .success = outcome { throw RoomTransactionOutcomeUnknown() }
                    }
                    return try outcome.get()
                }
            }
            let complex = writes.contentReviewMode.enqueuesJobs || prepared.commands.contains {
                !$0.command.media.isEmpty || !$0.command.mentions.isEmpty || $0.command.replyTo != nil || $0.command.forwardedFrom != nil
            }
            let keys = try prepared.commandPlan?.operationKeys ?? prepared.commands.map(PreparedSendKey.init)
            var reason: SendOperationOwnerScalarFallbackReason = complex ? .complexPayload : .optimizationNotApplicable
            let isGroupTurn = !keys.isEmpty && keys.allSatisfy { key in
                guard let execution = prepared.preparations[key]?.policyExecution else { return false }
                return execution.snapshot.account != nil && execution.snapshot.policy == nil
            }
            if !complex, (keys.count == 1 || Set(keys).count == keys.count) {
                if let values = try await executeSingleStatementRoomTurn(prepared,
                    capacityProfile: capacityProfile, identifiers: identifiers, now: now) {
                    return values
                }
                if !isGroupTurn {
                    switch try await executePlainRoomTurn(prepared, capacityProfile: capacityProfile, identifiers: identifiers, now: now) {
                    case .committed(let results): return results
                    case .scalarFallback(let fallback): reason = fallback
                    }
                }
            }
            sendOperationMetrics?.recordOwnerScalarFallback(handleCount: 1, commandCount: prepared.commands.count, reason: reason)
            guard pinnedOwnerConnectionIsUsable?() != false else { throw RoomCallFailure.notAccepted(.unavailable) }
            return try await executePreparedScalarSendBatch(prepared, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
        }
    }

    /// Promote policy before borrowing, then retain the same physical loan across
    /// confirmed rollback and scalar fallback for this room alone.
    package func executePreparedRoomSendPreborrowing(_ prepared: PreparedMessageSendBatch,
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date, control: OwnerBatchBorrowControl
    ) async throws -> [RoomMessagingResult] {
        guard prepared.owner == preparationOwner else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        if let replay = try preparedReplay(prepared) { return replay }
        if !executionPrepared {
            return try await withPreparedExecution {
                try await $0.executePreparedRoomSendPreborrowing(prepared, capacityProfile: capacityProfile,
                    identifiers: identifiers, now: now, control: control)
            }
        }
        let deadline = RoomSQLDeadline.current.map { min($0, prepared.deadline) } ?? prepared.deadline
        try await control.beforeFirstBegin()
        if let isUsable = pinnedOwnerConnectionIsUsable {
            guard isUsable() else { throw RoomCallFailure.notAccepted(.unavailable) }
            return try await withPreparedPolicies(prepared) { upgraded in
                try await RoomSQLDeadline.withDeadline(deadline) {
                    try await self.executePreparedRoomSend(upgraded, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
                }
            }
        }
        return try await withPreparedPolicies(prepared) { upgraded in
            try await withOwnerBatchConnection(database: database, deadline: deadline,
                metrics: sendOperationMetrics, interrupted: control.interrupted) { borrowed, isUsable in
                try await control.connectionAcquired()
                try Task.checkCancellation()
                guard deadline > .now else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
                guard isUsable() else { throw RoomCallFailure.notAccepted(.unavailable) }
                var copy = self
                copy.database = borrowed
                copy.pinnedOwnerConnectionIsUsable = isUsable
                copy.pinnedOwnerConnection = BorrowedRoomConnectionScope.current
                let owned = copy
                return try await RoomSQLDeadline.withDeadline(deadline) {
                    try await owned.executePreparedRoomSend(upgraded, capacityProfile: capacityProfile, identifiers: identifiers, now: now)
                }
            }
        }
    }

    package func replayedPreparedBatch(_ prepared: borrowing PreparedMessageSendBatch) throws -> [RoomMessagingResult]? {
        guard ownsPreparedBatch(prepared) else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        return try preparedReplay(prepared)
    }

    /// Pool capacity is the only production execution limit. Non-pool test
    /// databases use the explicit dispatcher capacity supplied by their fixture.
    package var scheduledSendConnectionCapacity: Int? {
        guard let pool = database as? EventLoopBalancedDatabase else { return nil }
        return pool.ordinaryConnectionCapacity
    }

    /// Commands are immutable across policy promotion. Cache only their identity
    /// material here; live authorization, sequence allocation and timestamps stay
    /// at their existing execution boundaries.
    package func preparingScheduledCommandPlan(_ prepared: consuming PreparedMessageSendBatch) throws -> PreparedMessageSendBatch {
        guard ownsPreparedBatch(prepared) else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        if prepared.commandPlan != nil { return prepared }
        let plan = try commandPlan(prepared)
        var owned = consume prepared
        owned.commandPlan = plan
        return owned
    }

    private func commandPlan(_ prepared: borrowing PreparedMessageSendBatch) throws -> PreparedRoomCommandPlan {
        let commands = prepared.commands
        let operationKeys = try commands.map(PreparedSendKey.init)
        let roomID = prepared.token.roomID.uuidValue
        guard operationKeys.allSatisfy({ $0.room == roomID }) else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        let ordered: [Int]
        if commands.count == 1 {
            ordered = [0]
        } else {
            let receiptKeys = try commands.map { try DurableSendBatchReceiptInput(command: $0).key }
            ordered = commands.indices.sorted { receiptKeys[$0] < receiptKeys[$1] }
        }
        return .init(ordered: ordered,
            operationKeys: operationKeys,
            successMetadata: try commands.map { try SendSuccessMetadata.Prepared($0) })
    }

    package var scheduledSendMetrics: SendOperationBatchMetrics? { sendOperationMetrics }

    /// Lease once for the worker session. Acquisition timeout ends at driver
    /// entry; each independent turn installs its own absolute SQL deadline.
    package func withMessageWriteConnection<Value: Sendable>(deadline: ContinuousClock.Instant, pipelineDepth: Int = 1,
        _ body: @escaping @Sendable (OwnerConnectionExecutor) async throws -> Value
    ) async throws -> Value {
        try await withOwnerBatchConnection(database: database, deadline: deadline,
            metrics: sendOperationMetrics, acquisitionOnly: true, interrupted: { _ in }) { borrowed, isUsable in
            guard let connection = BorrowedRoomConnectionScope.current else {
                throw RoomWriteStoreError.corruptPersistenceState
            }
            #if VolatileSendBenchmark
            // A benchmark build cannot acknowledge a durable send. Only the scenario runner
            // creates both markers in its freshly seeded, randomly named disposable database.
            guard let sql = borrowed as? any SQLDatabase,
                try await sql.raw("""
                    SELECT set_config('application_name','im-prewrite-sink',false),
                           set_config('role','im_volatile_sink',false),
                           set_config('default_transaction_read_only','on',false) WHERE current_database() ~ '^im_va_actor_candidate_[0-9a-f]{12}$'
                    AND EXISTS (SELECT FROM public.im_volatile_send_benchmark b
                      JOIN public.im_disposable_fixture_guard g USING (fixture_id))
                    """).first() != nil else { throw RoomCallFailure.notAccepted(.invalidRequest) }
            // Detached policy promotion must keep the identical executor preference
            // used by the persistent path, even when no SQL is issued.
            var copy = self
            copy.database = borrowed
            copy.pinnedOwnerConnection = connection
            copy.pinnedOwnerConnectionIsUsable = isUsable
            let pinned = copy
            return try await body(.init(isUsable: isUsable, observeClose: { _ in {} },
                confirmIdle: { isUsable() }, makeTurn: {
                    let finalization = OwnerPostCommitWork()
                    return .init(executeGroup: { handles, capacity, identifiers, now in
                        try await pinned.volatileBenchmarkOutcomes(handles, capacity, identifiers, now)
                    }, finalize: { await finalization.finish() }, execute: { prepared, capacity, identifiers, now in
                        let outcomes = try await pinned.volatileBenchmarkOutcomes([prepared], capacity, identifiers, now)
                        let one = outcomes[0]
                        await finalization.append { one.finalize() }
                        return try one.result.get()
                    })
                }, independentlySettledTurns: pipelineDepth > 1, taskExecutor: connection.taskExecutor))
            #else
            let source = self
            let gate = pipelineDepth > 1 ? MessageWriteConnectionGate() : nil
            return try await body(.init(isUsable: isUsable, observeClose: { callback in
                let observation = MessageWriteConnectionCloseObservation(callback)
                connection.physical.closeFuture.whenComplete { _ in observation.notify() }
                return { observation.disarm() }
            }, confirmIdle: {
                guard isUsable() else { return false }
                do {
                    if try await connection.physical.confirmReadyForQuery().get() == .idle { return true }
                } catch { }
                // Failed/unknown transaction state must never reach another room.
                try? await connection.physical.close().get()
                return false
            }, makeTurn: {
                let finalization = OwnerPostCommitWork()
                var copy = source
                copy.database = borrowed
                copy.pinnedOwnerConnectionIsUsable = isUsable
                copy.pinnedOwnerConnection = connection
                copy.postCommitWork = finalization
                copy.messageConnectionGate = gate
                let pinned = copy
                return .init(executeGroup: { handles, capacity, identifiers, now in
                    try await pinned.executeCrossRoom(handles, capacity: capacity, identifiers: identifiers, now: now)
                }, finalize: { await finalization.finish() }, execute: { prepared, capacity, identifiers, now in
                    guard isUsable() else { throw RoomCallFailure.notAccepted(.unavailable) }
                    return try await pinned.executePreparedRoomSend(prepared,
                        capacityProfile: capacity, identifiers: identifiers, now: now)
                })
            }, independentlySettledTurns: pipelineDepth > 1, taskExecutor: connection.taskExecutor))
            #endif
        }
    }

    /// Disposable-database tests observe only backend identity and path kind;
    /// neither a borrowed database nor client configuration escapes this owner.
    package func observingOwnerTransactions(
        _ observer: @escaping @Sendable (Int32, Bool, Int) async throws -> Void
    ) -> Self {
        var copy = self; copy.ownerTransactionObserver = observer; return copy
    }
    private func observeOwnerTransaction(sql: any SQLDatabase, scalar: Bool, handles: Int) async throws {
        guard let observer = ownerTransactionObserver else { return }
        struct Backend: Decodable { let pid: Int32 }
        guard let backend = try await sql.raw("SELECT pg_backend_pid() AS pid").first(decoding: Backend.self) else {
            throw MessageOperationValidationError.invalidReceipt
        }
        try await observer(backend.pid, scalar, handles)
    }

    /// Only an established, fully reduced current-policy room can use a single
    /// statement. No policy/projection mutation or receipt lookup follows it.
    private func executeSingleStatementRoomTurn(_ prepared: PreparedMessageSendBatch,
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date
    ) async throws -> [RoomMessagingResult]? {
        let planForKind = try? (prepared.commandPlan ?? commandPlan(prepared))
        let isGroupTurn = planForKind.map { p in
            !p.operationKeys.isEmpty && p.operationKeys.allSatisfy { key in
                guard let execution = prepared.preparations[key]?.policyExecution else { return false }
                return execution.snapshot.account != nil && execution.snapshot.policy == nil
            }
        } ?? false
        if isGroupTurn {
            return try await executeSingleStatementGroupRoomTurn(prepared,
                capacityProfile: capacityProfile, identifiers: identifiers, now: now)
        }
        guard let connection = pinnedOwnerConnection,
              (connection.borrowed as? any RoomSQLSessionDefaults)?.roomSQLSessionTimeouts == .default,
              !prepared.commands.isEmpty else { return nil }
        guard let plan = try await preparePlainWrite(prepared, capacityProfile: capacityProfile,
            identifiers: identifiers, now: now) else { return nil }
        sendOperationMetrics?.recordOwnerCohortStarted(handleCount: 1, commandCount: prepared.commands.count)
        do {
            try await observeOwnerTransaction(sql: connection.sql, scalar: false, handles: 1)
            try await SendSuccessMetadata.$current.withValue(plan.metadata) {
                try await RoomWriteDirectBatchPath.persistSingleStatement(plan.appends, connection: connection,
                    receipts: plan.receipts, metrics: sendOperationMetrics)
            }
            let outcomes = plan.appends.map { $0.commit.outcome }
            await afterCommit { [preparationMemory, roomAcceptance, sendOperationMetrics, committedMessageObserver] in
                preparationMemory.remember(commands: prepared.commands, results: plan.values)
                roomAcceptance.committed(commands: prepared.commands, results: plan.values, token: prepared.token)
                sendOperationMetrics?.recordOwnerCohortCommitted(acceptedCommandCount: plan.values.count, replayedCommandCount: 0)
                committedMessageObserver?.observeCommittedMessages(outcomes, activation: prepared.token)
            }
            return plan.values
        } catch {
            roomAcceptance.invalidate(prepared.token)
            if case PostgresIndependentQueryError.notSubmitted = error { return nil }
            // The runner exposes raw constraint failures only after an idle
            // confirmation proved the failed statement has settled. A stale
            // cursor is eligible only when all durable mutation counts were zero.
            if durableOwnerConstraintFailure(error) || error is RoomWriteStoreError {
                guard connection.isUsable() else { throw error }
                sendOperationMetrics?.recordOwnerCohortIsolation()
                return nil
            }
            throw error
        }
    }

    private func executeSingleStatementGroupRoomTurn(_ prepared: PreparedMessageSendBatch,
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date
    ) async throws -> [RoomMessagingResult]? {
        guard !prepared.commands.isEmpty, prepared.commands.count <= 256,
              let roomUUID = prepared.token.roomID.uuidValue,
              let groupState = roomAcceptance.groupCursor(token: prepared.token),
              groupState.roomShardID == prepared.token.owner.shardID,
              groupState.capacityProfileID == capacityProfile.id,
              groupState.roomSequence >= 0,
              groupState.timelineSequence >= 0,
              groupState.membershipRevision >= 0,
              groupState.roomSequence <= Int64.max - Int64(prepared.commands.count),
              groupState.timelineSequence <= Int64.max - Int64(prepared.commands.count) else { return nil }
        let connection = pinnedOwnerConnection
        if let connection,
           (connection.borrowed as? any RoomSQLSessionDefaults)?.roomSQLSessionTimeouts != .default {
            return nil
        }
        guard let targetSQL = connection?.sql ?? (database as? any SQLDatabase) else { return nil }

        let plan = try prepared.commandPlan ?? commandPlan(prepared)
        let resolvedAt = now(), milliseconds = try timestamp(resolvedAt)
        let createdAtPostgresMicroseconds = try roomWritePostgresMicroseconds(resolvedAt)
        let projectionCreatedAtUnixMilliseconds = try roomWriteProjectionMilliseconds(resolvedAt)
        let acceptedMembershipRevision = UInt64(groupState.membershipRevision)
        let groupCapacityClass = groupState.capacityClass
        var policyInputs: [(execution: RoomPolicyExecution, command: SendMessageCommand)] = []
        var inputs: [PlainGroupRoomLogBatchWritePath.Input] = []
        var values: [RoomMessagingResult] = []
        var outcomes: [SendMessageOutcome] = []
        policyInputs.reserveCapacity(prepared.commands.count)
        inputs.reserveCapacity(prepared.commands.count)
        values.reserveCapacity(prepared.commands.count)
        outcomes.reserveCapacity(prepared.commands.count)

        for ordinal in prepared.commands.indices {
            let command = prepared.commands[ordinal]
            let key = plan.operationKeys[ordinal]
            guard MessageSendSubmissionWindow.isWithinFirstSubmissionHorizon(
                      firstSubmissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds,
                      nowMilliseconds: milliseconds
                  ),
                  !MessageSendSubmissionWindow.isPastRecoveryRetention(
                      firstSubmissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds,
                      nowMilliseconds: milliseconds
                  ),
                  command.command.roomID == prepared.token.roomID,
                  let store = prepared.preparations[key],
                  let execution = store.policyExecution, execution.activation == prepared.token,
                  execution.snapshot.policy == nil,
                  let account = execution.snapshot.account,
                  account.userID == key.sender,
                  account.isActive,
                  account.specialKind == nil,
                  let fingerprintVersion = Int16(exactly: command.command.fingerprint.version) else {
                return nil
            }
            try store.validateAuthorizationCommand(command.command)
            if let routes = store.ownerRoutes {
                guard let route = routes[key.room],
                      route.shardID == prepared.token.owner.shardID,
                      route.epoch == prepared.token.owner.epoch else { return nil }
            }
            guard store.controlScopeRoomKinds?[key.room] == nil
                    || store.controlScopeRoomKinds?[key.room] == "group" else { return nil }
            policyInputs.append((execution, command.command))

            let generated = try identifiers.make(at: resolvedAt)
            let messageUUID = try generated.messageID.requireUUID()
            let eventUUID = try generated.eventID.requireUUID()
            let entry = try SendSuccessMetadata.Entry(plan.successMetadata[ordinal], now: resolvedAt)
            let richEntitiesText = command.command.entities.isEmpty
                ? "[]"
                : try roomWriteJSON(command.command.entities)
            let delta = Int64(ordinal + 1)
            let assignedRoomSeq = groupState.roomSequence + delta
            let assignedTimelineSeq = groupState.timelineSequence + delta
            let roomSeq = UInt64(assignedRoomSeq)
            let timelineSeq = UInt64(assignedTimelineSeq)
            let acceptedMessage = AcceptedMessage(
                messageID: generated.messageID,
                roomID: command.command.roomID,
                roomSequence: roomSeq,
                timelineSequence: timelineSeq,
                senderUserID: command.command.senderUserID,
                clientMessageID: command.command.clientMessageID,
                text: command.command.text,
                media: [],
                mediaPresentations: [],
                mentions: [],
                entities: command.command.entities,
                replyTo: nil,
                groupCapacityClass: groupCapacityClass,
                sourceEventID: generated.eventID,
                acceptedMembershipRevision: acceptedMembershipRevision,
                directRecipientUserID: nil,
                projectionCreatedAtUnixMilliseconds: projectionCreatedAtUnixMilliseconds,
                createdAt: resolvedAt
            )
            let projectionState = try MessageProjectionState(
                accepted: acceptedMessage,
                forwardedFromMessageID: nil,
                forwardedFromUserID: nil
            )
            let storedState = try StoredMessageProjectionState(
                state: projectionState,
                originEventID: eventUUID,
                stateEventID: eventUUID,
                createdAt: resolvedAt
            )
            let receipt = try MessageSendOperationReceipt(
                identity: command.identity,
                fingerprint: command.fingerprint,
                outcome: .accepted(.init(messageID: generated.messageID, roomSequence: roomSeq)),
                resolvedAtMilliseconds: milliseconds
            )
            values.append(.sendOperation(.receipt(receipt)))
            outcomes.append(.accepted(acceptedMessage))
            inputs.append(.init(
                ordinal: delta,
                messageID: messageUUID,
                eventID: eventUUID,
                stateID: storedState.stateID,
                senderID: key.sender,
                clientMessageID: key.message,
                roomSequence: assignedRoomSeq,
                timelineSequence: assignedTimelineSeq,
                fingerprintVersion: fingerprintVersion,
                requestFingerprint: command.command.fingerprint.digest,
                text: command.command.text,
                richEntitiesText: richEntitiesText,
                eventPayload: storedState.payloadData,
                createdAtPostgresMicroseconds: createdAtPostgresMicroseconds,
                operationFingerprint: entry.fingerprint,
                operationResolvedAtMs: Int64(entry.resolvedAt),
                submissionDeadlineMs: entry.submissionDeadlineMilliseconds
            ))
        }
        try await RoomPolicyExecution.validateActive(policyInputs)

        sendOperationMetrics?.recordOwnerCohortStarted(handleCount: 1, commandCount: prepared.commands.count)
        do {
            try await observeOwnerTransaction(sql: targetSQL, scalar: false, handles: 1)
            let committed = try await PlainGroupRoomLogBatchWritePath.persist(
                roomID: roomUUID,
                shardID: prepared.token.owner.shardID,
                ownerEpoch: prepared.token.owner.epoch,
                capacityProfileID: capacityProfile.id,
                previousRoomSequence: groupState.roomSequence,
                previousTimelineSequence: groupState.timelineSequence,
                expectedMembershipRevision: groupState.membershipRevision,
                expectedCapacityClass: groupCapacityClass.rawValue,
                inputs: inputs,
                sql: targetSQL,
                implicitConnection: connection,
                metrics: sendOperationMetrics
            )
            guard committed else {
                roomAcceptance.invalidate(prepared.token)
                return nil
            }
            let committedValues = values
            let committedOutcomes = outcomes
            await afterCommit { [preparationMemory, roomAcceptance, sendOperationMetrics, committedMessageObserver] in
                preparationMemory.remember(commands: prepared.commands, results: committedValues)
                roomAcceptance.committed(commands: prepared.commands, results: committedValues, token: prepared.token)
                sendOperationMetrics?.recordOwnerCohortCommitted(acceptedCommandCount: committedValues.count, replayedCommandCount: 0)
                committedMessageObserver?.observeCommittedMessages(committedOutcomes, activation: prepared.token)
            }
            return committedValues
        } catch {
            roomAcceptance.invalidate(prepared.token)
            if case PostgresIndependentQueryError.notSubmitted = error { return nil }
            if durableOwnerConstraintFailure(error) || error is RoomWriteStoreError {
                if let connection { guard connection.isUsable() else { throw error } }
                sendOperationMetrics?.recordOwnerCohortIsolation()
                return nil
            }
            throw error
        }
    }

    private struct PlainWrite: Sendable {
        let appends: [PreparedDirectRoomLogAppend]
        let receipts: [DurableSendBatchPermanentReceipt]
        let values: [RoomMessagingResult]
        let metadata: [SendSuccessMetadata.Entry]
    }

    private func preparePlainWrite(_ prepared: PreparedMessageSendBatch,
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date
    ) async throws -> PlainWrite? {
        let plan = try prepared.commandPlan ?? commandPlan(prepared)
        let resolvedAt = now(), milliseconds = try timestamp(resolvedAt)
        var items: [RoomWriteDurableOwnerBatchPath.Item] = []
        var policyInputs: [(execution: RoomPolicyExecution, command: SendMessageCommand)] = []
        var rows: [PlainDirectRoomLogBatchPreflightRow] = []
        items.reserveCapacity(prepared.commands.count)
        policyInputs.reserveCapacity(prepared.commands.count)
        rows.reserveCapacity(prepared.commands.count)
        // Receipt lookup order is independent of the FIFO supplied by the room actor.
        for ordinal in prepared.commands.indices {
            let command = prepared.commands[ordinal]
            guard command.firstSubmissionDeadlineMilliseconds > milliseconds,
                  command.firstSubmissionDeadlineMilliseconds - milliseconds <= 86_400_000,
                  command.command.roomID == prepared.token.roomID,
                  let store = prepared.preparations[plan.operationKeys[ordinal]],
                  let execution = store.policyExecution, execution.activation == prepared.token,
                  let policy = execution.snapshot.policy,
                  let accepted = prepared.acceptedDirect[plan.operationKeys[ordinal]] else { return nil }
            try store.validateAuthorizationCommand(command.command)
            policyInputs.append((execution, command.command))
            let key = plan.operationKeys[ordinal]
            if let routes = store.ownerRoutes {
                guard let route = routes[key.room], route.shardID == prepared.token.owner.shardID,
                      route.epoch == prepared.token.owner.epoch else { return nil }
            }
            guard store.controlScopeRoomKinds?[key.room] == nil || store.controlScopeRoomKinds?[key.room] == "direct" else { return nil }
            guard let row = try await measureSendOperationStage(.ownerRuntimeState, metrics: sendOperationMetrics, {
                try roomAcceptance.preflight(command: command.command, token: prepared.token,
                    policy: policy, ordinal: ordinal, now: resolvedAt)
            }), row.usesRuntimeState else { return nil }
            rows.append(row)
            let request = RoomWriteRequest(command: command.command, capacityProfile: capacityProfile,
                identifiers: try identifiers.make(at: resolvedAt), now: resolvedAt)
            items.append(.init(index: ordinal, request: request, roomID: key.room, senderID: key.sender,
                operationID: key.message,
                policy: .init(controlPolicyScope: [.init(roomID: key.room, senderID: key.sender): policy],
                    controlScopeRoomKinds: store.controlScopeRoomKinds), leasedPolicy: policy, accepted: accepted))
        }
        try await RoomPolicyExecution.validateActive(policyInputs)
        let path = RoomWriteDurableOwnerBatchPath(profileDatabase: writes.controlDatabase as? any SQLDatabase, strangerMessagePolicy: writes.strangerMessagePolicy)
        let appends = try path.reduce(items, rows: rows, usesPreloadedRows: true, metrics: sendOperationMetrics)
        guard RoomWriteDirectBatchPath.supportsSingleStatement(appends) else { return nil }
        let combined = DurableOwnerCombinedWrite(commands: prepared.commands, resolvedAtMilliseconds: milliseconds)
        var receipts: [DurableSendBatchPermanentReceipt] = []
        var values: [RoomMessagingResult] = []
        receipts.reserveCapacity(appends.count)
        values.reserveCapacity(appends.count)
        // Reduction receives items in command order and returns the whole room or none.
        for (ordinal, append) in appends.enumerated() {
            guard append.originalIndex == ordinal else { throw MessageOperationValidationError.invalidReceipt }
            let receipt = try combined.receipt(for: append)
            receipts.append(receipt)
            values.append(.sendOperation(.receipt(receipt.receipt)))
        }
        let metadata = try prepared.commands.indices.map { try SendSuccessMetadata.Entry(plan.successMetadata[$0], now: resolvedAt) }
        return PlainWrite(appends: appends, receipts: receipts, values: values, metadata: metadata)
    }

    #if VolatileSendBenchmark
    /// Executes the ordinary direct-room policy promotion, sequence reduction, ID/receipt
    /// construction and bounded cache finalization. Unsupported input cannot fall through to SQL.
    private func volatileBenchmarkOutcomes(_ handles: [PreparedMessageSendBatch], _ capacity: CapacityProfile,
        _ identifiers: AcceptanceIDFactory, _ now: @escaping @Sendable () -> Date) async throws -> [ScheduledSendOutcome] {
        guard !handles.isEmpty, !writes.contentReviewMode.enqueuesJobs else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        @Sendable func promote(_ plans: [PlainWrite]) async throws -> [ScheduledSendOutcome] {
            guard plans.count < handles.count else {
                let count = plans.reduce(0) { $0 + $1.values.count }
                sendOperationMetrics?.recordOwnerCohortStarted(handleCount: plans.count, commandCount: count)
                sendOperationMetrics?.recordOwnerCohortCommitted(acceptedCommandCount: count, replayedCommandCount: 0, roomCount: plans.count)
                return zip(handles, plans).map { handle, plan in
                    .init(result: .success(plan.values), finalize: { [preparationMemory, roomAcceptance] in
                        preparationMemory.remember(commands: handle.commands, results: plan.values)
                        roomAcceptance.committed(commands: handle.commands, results: plan.values, token: handle.token)
                        // This receipt is volatile. Never publish a durable commit or wake CDC.
                    })
                }
            }
            let handle = handles[plans.count]
            guard ownsPreparedBatch(handle), .now < handle.originalDeadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            return try await withPreparedPolicies(handle) { upgraded in
                guard let plan = try await self.preparePlainWrite(upgraded, capacityProfile: capacity, identifiers: identifiers, now: now)
                else { throw RoomCallFailure.notAccepted(.invalidRequest) }
                return try await promote(plans + [plan])
            }
        }
        return try await promote([])
    }
    #endif

    /// All promoted policy lifetimes surround the same physical transaction. A
    /// nil result is safe to isolate by room; uncertain commits always throw.
    private func executeCrossRoom(_ handles: [PreparedMessageSendBatch], capacity: CapacityProfile,
        identifiers: AcceptanceIDFactory, now: @escaping @Sendable () -> Date
    ) async throws -> [ScheduledSendOutcome]? {
        let limit = SendOperationSchedulingConfiguration.supportedCrossRoomMessageLimit.upperBound
        guard let connection = pinnedOwnerConnection, !writes.contentReviewMode.enqueuesJobs,
              (2...limit).contains(handles.count), handles.reduce(0, { $0 + $1.commands.count }) <= limit,
              handles.allSatisfy({ self.ownsPreparedBatch($0) && $0.canCombineRoomTurn })
        else { return nil }
        guard let scope = try? RoomActivationWriteScope(tokens: handles.map(\.token)),
              let earliest = handles.map(\.deadline).min() else { return nil }
        let deadline = min(earliest, RoomSQLDeadline.boundedTransactionDeadline())
        @Sendable func promote(_ plans: [PlainWrite]) async throws -> [ScheduledSendOutcome]? {
            if plans.count < handles.count {
                return try await self.withPreparedPolicies(handles[plans.count]) { upgraded in
                    guard let plan = try await self.preparePlainWrite(upgraded, capacityProfile: capacity,
                        identifiers: identifiers, now: now) else { return nil }
                    return try await promote(plans + [plan])
                }
            }
            return try await self.commitCrossRoom(plans, handles: handles, scope: scope, connection: connection, deadline: deadline)
        }
        do { return try await promote([]) }
        catch {
            for handle in handles { roomAcceptance.invalidate(handle.token) }
            guard connection.isUsable() else { throw error }
            if case RoomActorStateError.outcomeUnknown = error { throw error }
            if case RoomCallFailure.notAccepted(.deadlineExceeded) = error { return nil }
            if error is RoomPolicyExecutionFailure || error is PolicyAuthorizationLifecycleError
                || error is RoomActorStateError || error is RoomOwnerFenceError
                || error is AtomicRoomWriteBatchError || error is RoomWriteStoreError || durableOwnerConstraintFailure(error) {
                sendOperationMetrics?.recordOwnerCohortIsolation()
                return nil
            }
            throw error
        }
    }

    private func commitCrossRoom(_ plans: [PlainWrite], handles: [PreparedMessageSendBatch],
        scope: RoomActivationWriteScope, connection: BorrowedRoomConnection, deadline: ContinuousClock.Instant
    ) async throws -> [ScheduledSendOutcome] {
        let inputs = plans.flatMap(\.appends).enumerated().map { $1.input.withOrdinal($0) }
        let receipts = plans.flatMap(\.receipts)
        @Sendable func write(_ sql: any SQLDatabase, implicit: BorrowedRoomConnection? = nil) async throws {
            try await self.observeOwnerTransaction(sql: connection.sql, scalar: false, handles: handles.count)
            self.sendOperationMetrics?.recordOwnerCohortStarted(handleCount: plans.count, commandCount: inputs.count)
            try await SendSuccessMetadata.$current.withValue(plans.flatMap(\.metadata)) {
                try await RoomWriteDirectBatchPath.persistMessages(inputs: inputs, sql: sql,
                    operationReceipts: receipts, prevalidatedDirectMemberships: true,
                    implicitConnection: implicit, ownerScope: scope, metrics: self.sendOperationMetrics)
            }
        }
        let usesImplicit = (connection.borrowed as? any RoomSQLSessionDefaults)?.roomSQLSessionTimeouts == .default
        @Sendable func commit() async throws {
            guard connection.isUsable() else { throw RoomCallFailure.notAccepted(.unavailable) }
            guard ContinuousClock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
            if usesImplicit {
                let cycle = self.messageConnectionGate == nil ? connection : connection.independentQueryCycle()
                try await RoomSQLDeadline.withDeadline(deadline) { try await write(cycle.sql, implicit: cycle) }
            } else {
                try await withRoomActivationTransaction(database: self.database, deadline: deadline,
                    sendOperationMetrics: self.sendOperationMetrics, measureConnectionAcquire: false,
                    pinnedConnection: connection) { db in
                    guard let sql = db as? any SQLDatabase else { throw RoomWriteStoreError.corruptPersistenceState }
                    try await write(sql)
                }
            }
        }
        if let gate = self.messageConnectionGate {
            try await gate.withAccess(shared: usesImplicit && self.ownerTransactionObserver == nil) {
                do { try await commit() }
                catch {
                    let failure = error
                    // An independent protocol cycle already owns its ReadyForQuery.
                    if !usesImplicit {
                        do {
                            guard try await connection.physical.confirmReadyForQuery().get() == .idle else {
                                throw RoomTransactionOutcomeUnknown()
                            }
                        } catch { try? await connection.physical.close().get() }
                    }
                    throw failure
                }
            }
        } else { try await commit() }
        self.sendOperationMetrics?.recordOwnerCohortCommitted(acceptedCommandCount: inputs.count, replayedCommandCount: 0, roomCount: plans.count)
        return zip(handles, plans).map { handle, plan in
            let values = plan.values, commands = handle.commands, token = handle.token
            let outcomes = plan.appends.map { $0.commit.outcome }
            return ScheduledSendOutcome(result: .success(values), finalize: {
                [preparationMemory, roomAcceptance, committedMessageObserver] in
                preparationMemory.remember(commands: commands, results: values)
                roomAcceptance.committed(commands: commands, results: values, token: token)
                committedMessageObserver?.observeCommittedMessages(outcomes, activation: token)
            })
        }
    }

    private func executePlainRoomTurn(_ prepared: PreparedMessageSendBatch,
        capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
        now: @escaping @Sendable () -> Date
    ) async throws -> PlainRoomTurnExecution {
        do {
            try Task.checkCancellation()
            guard RoomSQLDeadline.current.map({ ContinuousClock.now < $0 }) ?? true else {
                throw RoomCallFailure.notAccepted(.deadlineExceeded)
            }
            sendOperationMetrics?.recordOwnerCohortStarted(handleCount: 1,
                commandCount: prepared.commands.count)
            let plan = try prepared.commandPlan ?? commandPlan(prepared)
            let committed: PlainRoomTurnCommit = try await withRoomActivationTransaction(database: database,
                deadline: RoomSQLDeadline.boundedTransactionDeadline(),
                sendOperationMetrics: sendOperationMetrics,
                measureConnectionAcquire: pinnedOwnerConnectionIsUsable == nil,
                pinnedConnection: pinnedOwnerConnection) { transaction in
                guard let sql = transaction as? any SQLDatabase else { throw MessageOperationValidationError.invalidReceipt }
                try await self.observeOwnerTransaction(sql: sql, scalar: false, handles: 1)
                // Command ordinals preserve this room's FIFO through the SQL vector write.
                let operations = prepared.commands
                let ordered = plan.ordered
                var inputs: [Int: DurableSendBatchReceiptInput] = [:]
                var scoped: [Int: PostgresRoomWriteStore] = [:]
                try await measureSendOperationStage(.ownerLocks, metrics: sendOperationMetrics) {
                    for ordinal in ordered {
                        let operation = operations[ordinal], handle = prepared
                        let command = operation
                        if let store = handle.preparations[plan.operationKeys[ordinal]] {
                            scoped[ordinal] = store
                            guard store.policyExecution != nil else {
                                throw ActorContractError.invalidConfiguration("message policy execution required")
                            }
                            inputs[ordinal] = .init(command: command)
                        } else {
                            inputs[ordinal] = .init(command: command)
                        }
                    }
                    var policyInputs: [(execution: RoomPolicyExecution, command: SendMessageCommand)] = []
                    for ordinal in ordered {
                        if let execution = scoped[ordinal]?.policyExecution {
                            guard execution.activation == prepared.token else {
                                throw RoomActorStateError.activationChanged
                            }
                            policyInputs.append((execution, operations[ordinal].command))
                        }
                    }
                    try await RoomPolicyExecution.validateActive(policyInputs)
                    // The accepted Actor turn retains execution authority until SQL settles.
                }
                let receiptSets = PostgresDurableSendBatchReceipts()
                let allInputs = ordered.map { inputs[$0]! }
                let resolvedAt = now(), milliseconds = try timestamp(resolvedAt)
                let successMetadata = try ordered.map { try SendSuccessMetadata.Entry(plan.successMetadata[$0], now: resolvedAt) }
                return try await SendSuccessMetadata.$current.withValue(successMetadata) {
                let combinesCurrentDirect = Set(try allInputs.map { try $0.key }).count == allInputs.count && ordered.allSatisfy { ordinal in
                    guard let snapshot = scoped[ordinal]?.policyExecution?.snapshot,
                          snapshot.policy != nil else { return false }
                    return true
                }
                var preparedRead: DurableOwnerPreparedRead?
                var writeRequests: [Int: RoomWriteRequest] = [:]
                let snapshot: DurableSendBatchReceiptSnapshot
                if combinesCurrentDirect {
                    let requests = try ordered.map { ordinal -> OrderedRoomWriteRequest in
                        let operation = operations[ordinal], key = try PostgresMessageSendResults.Key(operation.identity)
                        let request = RoomWriteRequest(command: operation.command, capacityProfile: capacityProfile,
                            identifiers: try identifiers.make(at: resolvedAt), now: resolvedAt)
                        writeRequests[ordinal] = request
                        return .init(originalIndex: ordinal, request: request, roomID: key.room, senderID: key.actor,
                            cacheKey: .init(roomID: key.room, senderID: key.actor), cachedDirectPolicy: nil,
                            preflightOrdinal: ordinal)
                    }
                    let policies = Dictionary(uniqueKeysWithValues: ordered.map { ($0, scoped[$0]!.policyExecution!.snapshot.policy!) })
                    let insertFirst = ordered.allSatisfy { prepared.acceptedDirect[plan.operationKeys[$0]] != nil }
                    let runtimeRead: DurableOwnerPreparedRead?
                    if insertFirst {
                        runtimeRead = try await measureSendOperationStage(.ownerRuntimeState, metrics: sendOperationMetrics) {
                            var runtimeRows: [Int: PlainDirectRoomLogBatchPreflightRow] = [:]
                            for ordinal in ordered {
                                let command = operations[ordinal]
                                guard let row = try roomAcceptance.preflight(command: command.command,
                                        token: prepared.token, policy: policies[ordinal]!,
                                        ordinal: ordinal, now: resolvedAt) else { return nil }
                                runtimeRows[ordinal] = row
                            }
                            return .init(receipts: .init(existing: [:], completions: [:]), rooms: runtimeRows)
                        }
                    } else { runtimeRead = nil }
                    let combined: DurableOwnerPreparedRead
                    if let runtimeRead { combined = runtimeRead }
                    else {
                        combined = try await measureSendOperationStage(.ownerPreflight, metrics: sendOperationMetrics) {
                            try await DurableOwnerPreparedRead.load(inputs: allInputs, ordered: requests,
                                policies: policies, insertFirst: insertFirst, sql: sql)
                        }
                    }
                    preparedRead = combined
                    snapshot = combined.receipts
                } else {
                    snapshot = try await measureSendOperationStage(.ownerReceiptRead, metrics: sendOperationMetrics) {
                        try await receiptSets.snapshot(allInputs, sql: sql)
                    }
                }
                let (existing, completions) = (snapshot.existing, snapshot.completions)
                var results: [Int: MessageSendOperationRecoveryResult] = [:]
                // A turn is indivisible: an unsupported item excludes the whole turn.
                var fresh: [RoomWriteDurableOwnerBatchPath.Item] = []
                var replay: [Int: MessageSendOperationRecoveryResult] = [:]
                var eligible = true
                for ordinal in operations.indices {
                    let input = inputs[ordinal]!, key = try input.key, command = input.command
                    if let receipt = existing[key] { replay[ordinal] = receipt; continue }
                    guard completions[key] == nil, let store = scoped[ordinal],
                          command.firstSubmissionDeadlineMilliseconds > milliseconds,
                          command.firstSubmissionDeadlineMilliseconds - milliseconds <= 86_400_000 else {
                        eligible = false; break
                    }
                    try store.validateAuthorizationCommand(command.command)
                    let identity = try command.identity, ids = try PostgresMessageSendResults.Key(identity)
                    if let routes = store.ownerRoutes {
                        guard let route = routes[ids.room], route.shardID == prepared.token.owner.shardID,
                              route.epoch == prepared.token.owner.epoch else { throw RoomOwnerFenceError.ownerChanged }
                    }
                    guard store.controlScopeRoomKinds?[ids.room] == nil || store.controlScopeRoomKinds?[ids.room] == "direct" else {
                        eligible = false; break
                    }
                    var policies: [DirectSendPolicyCache.Key: DirectSendControlPolicy]? = nil
                    if let policy = store.policyExecution?.snapshot.policy {
                        policies = [.init(roomID: ids.room, senderID: ids.actor): policy]
                    }
                    fresh.append(.init(index: ordinal,
                        request: try writeRequests[ordinal] ?? .init(command: command.command, capacityProfile: capacityProfile,
                            identifiers: identifiers.make(at: resolvedAt), now: resolvedAt),
                        roomID: ids.room, senderID: ids.actor, operationID: ids.operation,
                        policy: .init(controlPolicyScope: policies, controlScopeRoomKinds: store.controlScopeRoomKinds),
                        leasedPolicy: store.policyExecution?.snapshot.policy,
                        accepted: prepared.acceptedDirect[plan.operationKeys[ordinal]]))
                }
                guard eligible else {
                    return PlainRoomTurnCommit(results: nil, newlyAccepted: [], usesRuntimeState: false)
                }
                results.merge(replay) { _, newer in newer }
                let items = fresh
                let appended = try await RoomWriteDurableOwnerBatchPath(profileDatabase: writes.controlDatabase as? any SQLDatabase, strangerMessagePolicy: writes.strangerMessagePolicy)
                    .append(items, sql: sql, sendOperationMetrics: sendOperationMetrics,
                        preloadedRows: preparedRead?.rooms,
                        combinedWrite: combinesCurrentDirect ? .init(commands: operations,
                            resolvedAtMilliseconds: milliseconds) : nil)
                // A denied/unready command invalidates its entire turn,
                // including any previously reduced prefix. Isolation occurs
                // only after the actual enclosing transaction rolls back.
                guard appended.commits.count == items.count else {
                    throw AtomicRoomWriteBatchError(reason: .authorizationState)
                }
                let commits = appended.commits
                for commit in commits {
                    let command = inputs[commit.originalIndex]!.command
                    guard let accepted = commit.commit.outcome.acceptanceReceipt else { throw MessageOperationValidationError.invalidReceipt }
                    let receipt = try MessageSendOperationReceipt(identity: command.identity, fingerprint: command.fingerprint,
                        outcome: .accepted(.init(messageID: accepted.messageID, roomSequence: accepted.roomSequence)), resolvedAtMilliseconds: milliseconds)
                    results[commit.originalIndex] = .receipt(receipt)
                }
                // Validate the complete response while the enclosing transaction owns all staged writes.
                let values = try operations.indices.map { ordinal in
                    guard let result = results[ordinal] else { throw MessageOperationValidationError.invalidReceipt }
                    return result
                }
                let response = PlainRoomTurnCommit(results: values,
                    newlyAccepted: commits.map { $0.commit.outcome },
                    usesRuntimeState: operations.indices.allSatisfy { preparedRead?.rooms[$0]?.usesRuntimeState == true })
                return response
                }
            }
            guard let values = committed.results else { return .scalarFallback(.optimizationNotApplicable) }
            await afterCommit { [preparationMemory, roomAcceptance, sendOperationMetrics, committedMessageObserver] in
                let results = values.map { RoomMessagingResult.sendOperation($0) }
                preparationMemory.remember(commands: prepared.commands, results: results)
                roomAcceptance.committed(commands: prepared.commands, results: results, token: prepared.token)
                if !committed.usesRuntimeState { roomAcceptance.invalidateCursor(prepared.token) }
                sendOperationMetrics?.recordOwnerCohortCommitted(acceptedCommandCount: committed.newlyAccepted.count,
                    replayedCommandCount: values.count - committed.newlyAccepted.count)
                if !committed.newlyAccepted.isEmpty {
                    committedMessageObserver?.observeCommittedMessages(committed.newlyAccepted, activation: prepared.token)
                }
            }
            return .committed(values.map { .sendOperation($0) })
        } catch {
            // A failed/uncertain transaction cannot leave an authoritative local cursor.
            // Reload on the next execution; the scalar fallback resolves original IDs.
            roomAcceptance.invalidate(prepared.token)
            // Only proven pre-COMMIT failures may retry. COMMIT-unknown
            // failures propagate with the original stable message identities.
            let canRetryScalar: Bool
            switch error {
            case RoomActorStateError.outcomeUnknown: canRetryScalar = false
            case is AtomicRoomWriteBatchError, is RoomActorStateError,
                 is RoomOwnerFenceError,
                 is RoomWriteStoreError:
                canRetryScalar = true
            case RoomCallFailure.rolledBack: canRetryScalar = true
            default: canRetryScalar = durableOwnerConstraintFailure(error)
            }
            guard canRetryScalar, pinnedOwnerConnectionIsUsable?() != false else { throw error }
            sendOperationMetrics?.recordOwnerCohortIsolation()
            return .scalarFallback(.domainIsolation)
        }
    }

    private func executePreparedBody(_ prepared: PreparedMessageSendBatch,
                                     capacityProfile: CapacityProfile, identifiers: AcceptanceIDFactory,
                                     now: @escaping @Sendable () -> Date) async throws -> [RoomMessagingResult] {
        let commands = prepared.commands, token = prepared.token
        let authorizationPreparations = prepared.preparations
        let committed: ([MessageSendOperationRecoveryResult], [SendMessageOutcome?]) = try await withRoomScopedTransaction(database: database, sendOperationMetrics: sendOperationMetrics,
                measureConnectionAcquire: pinnedOwnerConnectionIsUsable == nil,
                pinnedConnection: pinnedOwnerConnection) { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw MessageOperationValidationError.invalidReceipt }
            try await self.observeOwnerTransaction(sql: sql, scalar: true, handles: 1)
            let keyed = try commands.map { command -> (MessageSendOperationCommand, OperationIdentity, OperationFingerprint) in
                (command, try command.identity, try command.fingerprint)
            }
            try await sql.raw("SAVEPOINT message_batch_body").run()
            var results: [MessageSendOperationRecoveryResult] = []
            var accepted: [SendMessageOutcome?] = []
            for (index, command) in commands.enumerated() {
                let identity = keyed[index].1, fingerprint = keyed[index].2
                let processed = try await self.processSubmission(command, identity: identity,
                    fingerprint: fingerprint, token: token, capacityProfile: capacityProfile,
                    transaction: transaction, sql: sql, makeIdentifiers: { date in try identifiers.make(at: date) },
                    now: now, savepoint: "message_domain_body_\(index)",
                    authorizationPreparation: authorizationPreparations[try PreparedSendKey(command)],
                    isOperationBatch: true)
                results.append(processed.0)
                accepted.append(processed.1)
            }
            try await sql.raw("RELEASE SAVEPOINT message_batch_body").run()
            return (results, accepted)
        }
        let newlyAccepted = committed.1.compactMap { $0 }
        await afterCommit { [committedMessageObserver] in
            if !newlyAccepted.isEmpty { committedMessageObserver?.observeCommittedMessages(newlyAccepted, activation: token) }
        }
        return committed.0.map(RoomMessagingResult.sendOperation)
    }

    private func processSubmission(
        _ command: MessageSendOperationCommand,
        identity: OperationIdentity,
        fingerprint: OperationFingerprint,
        token: RoomActivationToken,
        capacityProfile: CapacityProfile,
        transaction: any Database,
        sql: any SQLDatabase,
        makeIdentifiers: @Sendable (Date) throws -> AcceptanceIdentifiers,
        now: @Sendable () -> Date,
        savepoint: String,
        authorizationPreparation: PostgresRoomWriteStore? = nil,
        isOperationBatch: Bool = false
    ) async throws -> (MessageSendOperationRecoveryResult, SendMessageOutcome?) {
        let instant = now()
        return try await SendSuccessMetadata.$current.withValue([try .init(command, now: instant)]) {
            try await processSubmissionBody(command, identity: identity, fingerprint: fingerprint,
                token: token, capacityProfile: capacityProfile, transaction: transaction, sql: sql,
                makeIdentifiers: makeIdentifiers, now: { instant }, savepoint: savepoint,
                authorizationPreparation: authorizationPreparation, isOperationBatch: isOperationBatch)
        }
    }

    private func processSubmissionBody(
        _ command: MessageSendOperationCommand,
        identity: OperationIdentity,
        fingerprint: OperationFingerprint,
        token: RoomActivationToken,
        capacityProfile: CapacityProfile,
        transaction: any Database,
        sql: any SQLDatabase,
        makeIdentifiers: @Sendable (Date) throws -> AcceptanceIdentifiers,
        now: @Sendable () -> Date,
        savepoint: String,
        authorizationPreparation: PostgresRoomWriteStore? = nil,
        isOperationBatch: Bool = false
    ) async throws -> (MessageSendOperationRecoveryResult, SendMessageOutcome?) {
        let key = try PostgresMessageSendResults.Key(identity)
        if let result = try await PostgresMessageSendResults.read(key: key, fingerprint: fingerprint,
            domain: command.command.fingerprint, sql: sql) { return (result, nil) }
        let resolvedAt = now(), milliseconds = try timestamp(resolvedAt)
        if MessageSendSubmissionWindow.isPastRecoveryRetention(
            firstSubmissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds,
            nowMilliseconds: milliseconds
        ) {
            if let archived = try await PostgresMessageSendResults.readArchived(
                key: key,
                fingerprint: fingerprint,
                domain: command.command.fingerprint,
                submissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds,
                sql: sql
            ) {
                return (archived, nil)
            }
            return (.receipt(try makeReceipt(
                identity: identity,
                fingerprint: fingerprint,
                outcome: .rejected(.expiredUnsubmitted),
                now: resolvedAt
            )), nil)
        }
        guard MessageSendSubmissionWindow.isWithinFirstSubmissionHorizon(
            firstSubmissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds,
            nowMilliseconds: milliseconds
        ) else {
            return (try await PostgresMessageSendResults.reject(
                key: key,
                fingerprint: fingerprint,
                domain: command.command.fingerprint,
                reason: .expiredUnsubmitted,
                submissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds,
                now: resolvedAt,
                sql: sql
            ), nil)
        }
        try await sql.raw("SAVEPOINT \(unsafeRaw: savepoint)").run()
        let outcome: SendMessageOutcome
        do {
            switch authorizationPreparation {
            case .some(let preparedWrites):
                let scopedWrites = try preparedWrites.usingWorkloadDatabase(transaction).usingOperationTransaction()
                    .usingActivationScope(.init(tokens: [token], reliesOnRuntimeLifecycle: true))
                if isOperationBatch {
                    outcome = try await scopedWrites.acceptForOperationBatch(command: command.command,
                        capacityProfile: capacityProfile, identifiers: try makeIdentifiers(resolvedAt), now: resolvedAt)
                } else {
                    outcome = try await scopedWrites.accept(command: command.command,
                        capacityProfile: capacityProfile, identifiers: try makeIdentifiers(resolvedAt), now: resolvedAt)
                }
            case nil:
                // A missing preparation is expected only for a replay or an
                // expired command, both handled above.
                throw MessageOperationValidationError.invalidReceipt
            }
        } catch SendOperationResponseError.directPolicyDenied {
            // Keep the sender-only presentation hint and permanent rejection
            // in the same transaction. No message is accepted.
            try await sql.raw("RELEASE SAVEPOINT \(unsafeRaw: savepoint)").run()
            return (try await PostgresMessageSendResults.reject(key: key, fingerprint: fingerprint, domain: command.command.fingerprint, reason: .directPolicyDenied, submissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds, now: resolvedAt, sql: sql), nil)
        } catch RoomWriteStoreError.strangerMessageLimitReached {
            try await rollbackBody(sql, savepoint: savepoint)
            return (.deferred(try .init(identity: identity, fingerprint: fingerprint, reason: .rateLimited,
                retryAfterMilliseconds: await quotaRetryAfter(room: token.roomID, actor: identity.accountID,
                    now: resolvedAt, sql: sql))), nil)
        } catch RoomWriteStoreError.actorNotEligible, RoomWriteStoreError.actorMuted,
                RoomWriteStoreError.roomFrozen, MentionValidationError.notAuthorized {
            try await rollbackBody(sql, savepoint: savepoint)
            return (try await PostgresMessageSendResults.reject(key: key, fingerprint: fingerprint, domain: command.command.fingerprint, reason: .permissionDenied, submissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds, now: resolvedAt, sql: sql), nil)
        } catch RoomWriteStoreError.replyTargetNotFound, MentionValidationError.invalidTargetSet,
                MediaStoreError.mediaUnavailable, MediaStoreError.mediaExpired, MediaStoreError.invalidReferenceSet {
            // Roll back this command's body before persisting its permanent rejection.
            // Neighbouring sends and prior successes retain their own results.
            try await rollbackBody(sql, savepoint: savepoint)
            return (try await PostgresMessageSendResults.reject(key: key, fingerprint: fingerprint, domain: command.command.fingerprint, reason: .invalidContent, submissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds, now: resolvedAt, sql: sql), nil)
        } catch RoomWriteStoreError.roomNotFound {
            try await rollbackBody(sql, savepoint: savepoint)
            return (try await PostgresMessageSendResults.reject(key: key, fingerprint: fingerprint, domain: command.command.fingerprint, reason: .roomNotFound, submissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds, now: resolvedAt, sql: sql), nil)
        }
        if case .denied = outcome {
            try await rollbackBody(sql, savepoint: savepoint)
        } else {
            try await sql.raw("RELEASE SAVEPOINT \(unsafeRaw: savepoint)").run()
        }
        if let accepted = outcome.acceptanceReceipt {
            let newlyAccepted: SendMessageOutcome? = { if case .accepted = outcome { return outcome }; return nil }()
            return (.receipt(try makeReceipt(identity: identity, fingerprint: fingerprint, outcome: .accepted(.init(messageID: accepted.messageID, roomSequence: accepted.roomSequence)), now: resolvedAt)), newlyAccepted)
        }
        switch outcome {
        case .denied:
            return (try await PostgresMessageSendResults.reject(key: key, fingerprint: fingerprint, domain: command.command.fingerprint, reason: .directPolicyDenied, submissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds, now: resolvedAt, sql: sql), nil)
        case .idempotencyConflict: return (.fingerprintConflict, nil)
        case .rateLimited(let seconds):
            return (.deferred(try .init(identity: identity, fingerprint: fingerprint, reason: .rateLimited,
                retryAfterMilliseconds: UInt64(min(86_400, max(1, seconds))) * 1000)), nil)
        case .unavailable:
            return (.deferred(try .init(identity: identity, fingerprint: fingerprint,
                reason: .admissionUnavailable, retryAfterMilliseconds: nil)), nil)
        case .accepted, .idempotent: throw MessageOperationValidationError.invalidReceipt
        }
    }

    private func withPreparedExecution<T: Sendable>(
        operation: @Sendable (Self) async throws -> T) async throws -> T {
        var scoped = self
        scoped.executionPrepared = true
        return try await operation(scoped)
    }

    /// Queries read committed results independently of room activation.
    /// Explicit close atomically competes with a late acceptance for the same identity.
    public func recover(_ request: MessageSendOperationRecoveryRequest,
                        token: RoomActivationToken) async throws -> MessageSendOperationRecoveryResult {
        guard case .room(let room) = request.identity.scope, room == token.roomID else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        return try await Self.queryRecovery(request, database: database, now: clock)
    }

    public static func queryRecovery(_ request: MessageSendOperationRecoveryRequest,
                                     database: any Database,
                                     now: @Sendable () -> Date = Date.init) async throws -> MessageSendOperationRecoveryResult {
        #if VolatileSendBenchmark
        // A volatile ACK has no durable proof to look up. The normal client retry path
        // still runs; a genuinely unknown outcome must not be converted into success.
        _ = try PostgresMessageSendResults.Key(request.identity)
        guard request.action != .closeIfAbsent else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        return .unresolved
        #else
        let key = try PostgresMessageSendResults.Key(request.identity)
        guard request.hasMatchingDeadlineFingerprint else { return .fingerprintConflict }
        guard database is any SQLDatabase else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        let currentNow = now()
        let nowMilliseconds = try positiveMilliseconds(currentNow, invalid: MessageOperationValidationError.invalidReceipt)
        let isPastRetention = request.firstSubmissionDeadlineMilliseconds.map {
            MessageSendSubmissionWindow.isPastRecoveryRetention(
                firstSubmissionDeadlineMilliseconds: $0,
                nowMilliseconds: nowMilliseconds
            )
        } ?? false
        if request.action == .closeIfAbsent {
            return try await withRoomScopedTransaction(database: database) { transaction in
                guard let sql = transaction as? any SQLDatabase else { throw MessageOperationValidationError.invalidReceipt }
                if let active = try await PostgresMessageSendResults.read(
                    key: key,
                    fingerprint: request.fingerprint,
                    domain: request.domainFingerprint,
                    sql: sql
                ) {
                    return active
                }
                if isPastRetention, let deadline = request.firstSubmissionDeadlineMilliseconds {
                    if let archived = try await PostgresMessageSendResults.readArchived(
                        key: key,
                        fingerprint: request.fingerprint,
                        domain: request.domainFingerprint,
                        submissionDeadlineMilliseconds: deadline,
                        sql: sql
                    ) {
                        return archived
                    }
                    return .receipt(try .init(
                        identity: request.identity,
                        fingerprint: request.fingerprint,
                        outcome: .rejected(.expiredUnsubmitted),
                        resolvedAtMilliseconds: nowMilliseconds
                    ))
                }
                return try await PostgresMessageSendResults.reject(
                    key: key,
                    fingerprint: request.fingerprint,
                    domain: request.domainFingerprint,
                    reason: .closedUnsubmitted,
                    submissionDeadlineMilliseconds: request.firstSubmissionDeadlineMilliseconds,
                    now: currentNow,
                    sql: sql
                )
            }
        }
        return try await withOwnerBatchConnection(database: database,
            deadline: RoomSQLDeadline.boundedTransactionDeadline(), metrics: nil, interrupted: { _ in }) { borrowed, _ in
            guard let borrowedSQL = borrowed as? any SQLDatabase else {
                throw MessageOperationValidationError.invalidReceipt
            }
            if let active = try await PostgresMessageSendResults.read(
                key: key,
                fingerprint: request.fingerprint,
                domain: request.domainFingerprint,
                sql: borrowedSQL
            ) {
                return active
            }
            if isPastRetention, let deadline = request.firstSubmissionDeadlineMilliseconds {
                if let archived = try await PostgresMessageSendResults.readArchived(
                    key: key,
                    fingerprint: request.fingerprint,
                    domain: request.domainFingerprint,
                    submissionDeadlineMilliseconds: deadline,
                    sql: borrowedSQL
                ) {
                    return archived
                }
                return .receipt(try .init(
                    identity: request.identity,
                    fingerprint: request.fingerprint,
                    outcome: .rejected(.expiredUnsubmitted),
                    resolvedAtMilliseconds: nowMilliseconds
                ))
            }
            return .unresolved
        }
        #endif
    }
    private func makeReceipt(identity: OperationIdentity, fingerprint: OperationFingerprint,
        outcome: MessageSendOperationTerminalOutcome, now: Date) throws -> MessageSendOperationReceipt {
        // Acceptance is already durable in completion_insert. Permanent
        // rejections use PostgresMessageSendResults inside the transaction.
        try .init(identity: identity, fingerprint: fingerprint, outcome: outcome,
            resolvedAtMilliseconds: timestamp(now))
    }
    private func quotaRetryAfter(room:RoomID,actor:UserID,now:Date,sql:any SQLDatabase) async throws -> UInt64 {
        let seconds=writes.strangerQuotaWindowSeconds
        let row=try await sql.raw("""
            SELECT quota_window.window_started_at AS started_at
            FROM im.direct_room_pairs pair JOIN im.stranger_message_windows quota_window
              ON quota_window.sender_user_id=\(bind:try actor.requireUUID())
              AND quota_window.recipient_user_id=CASE WHEN pair.lower_user_id=\(bind:try actor.requireUUID()) THEN pair.higher_user_id ELSE pair.lower_user_id END
            WHERE pair.room_id=\(bind:try room.requireUUID())
            """).first(decoding:QuotaWindow.self)
        let remaining=row.map { $0.startedAt.addingTimeInterval(seconds).timeIntervalSince(now) } ?? seconds
        return UInt64(min(86_400_000,max(1000,ceil(remaining*1000))))
    }
    private func rollbackBody(_ sql:any SQLDatabase, savepoint:String) async throws {
        try await sql.raw("ROLLBACK TO SAVEPOINT \(unsafeRaw: savepoint)").run()
        try await sql.raw("RELEASE SAVEPOINT \(unsafeRaw: savepoint)").run()
    }
    private func timestamp(_ date: Date) throws -> UInt64 {
        try positiveMilliseconds(date, invalid: MessageOperationValidationError.invalidReceipt)
    }
}
private struct QuotaWindow:Decodable { let startedAt:Date;enum CodingKeys:String,CodingKey { case startedAt="started_at" } }

/// Store-minted read result, retained with the original room turn budget.
/// It has no execution authority and exposes no mutating or retargeting API.
package struct OwnerMessageSendPreparationInput: Sendable {
    fileprivate let owner: UUID
    package let request: MessageSendPreparationRequest
    fileprivate let pending: [MessageSendOperationCommand]
    fileprivate let preparationSnapshot: [PreparedSendKey: SendResultRow]
}

/// Opaque, immutable preparation owned by one operation-store instance.
/// It cannot be constructed or retargeted by callers. It conveys no authority
/// beyond the commands and exact runtime execution token.
public struct PreparedMessageSendBatch: Sendable {
    var canCombineRoomTurn: Bool {
        !commands.isEmpty && acceptedDirect.count == commands.count && preparationSnapshot.isEmpty
            && commands.allSatisfy { $0.command.media.isEmpty && $0.command.mentions.isEmpty
                && $0.command.replyTo == nil && $0.command.forwardedFrom == nil }
    }
    package var activationToken: RoomActivationToken { token }
    package var commandPayload: [MessageSendOperationCommand] { commands }
    package var originalDeadline: ContinuousClock.Instant { deadline }
    fileprivate let owner: UUID
    fileprivate let commands: [MessageSendOperationCommand]
    package let retainedByteBudget: Int
    fileprivate let token: RoomActivationToken
    fileprivate var preparations: [PreparedSendKey: PostgresRoomWriteStore]
    let deadline: ContinuousClock.Instant
    fileprivate let preparationSnapshot: [PreparedSendKey: SendResultRow]
    fileprivate var policyPreparations: [RoomPolicyPreparation] = []
    fileprivate var acceptedDirect: [PreparedSendKey: AcceptedDirectSend] = [:]
    fileprivate var commandPlan: PreparedRoomCommandPlan? = nil
}

fileprivate struct PreparedRoomCommandPlan: Sendable {
    let ordered: [Int]
    let operationKeys: [PreparedSendKey]
    let successMetadata: [SendSuccessMetadata.Prepared]
}

private enum PlainRoomTurnExecution: Sendable {
    case committed([RoomMessagingResult])
    case scalarFallback(SendOperationOwnerScalarFallbackReason)
}

private struct PlainRoomTurnCommit: Sendable {
    let results: [MessageSendOperationRecoveryResult]?
    let newlyAccepted: [SendMessageOutcome]
    let usesRuntimeState: Bool
}

// Physical transaction runner only returns raw class-23 errors after the
// pre-COMMIT transaction has actually rolled back. COMMIT uncertainty is
// wrapped as RoomTransactionOutcomeUnknown and never matches this predicate.
private func durableOwnerConstraintFailure(_ error: any Error) -> Bool {
    let state: String?
    if let error = error as? PSQLError { state = error.serverInfo?[.sqlState] }
    else if let error = error as? PostgresError, case .server(let message) = error { state = message.fields[.sqlState] }
    else { return false }
    return state?.hasPrefix("23") == true
}

/// The database idempotency key shared by policy preparation, replay and the result cache.
struct PreparedSendKey: Hashable, Sendable {
    let room: UUID
    let sender: UUID
    let message: UUID

    init(room: UUID, sender: UUID, message: UUID) {
        self.room = room
        self.sender = sender
        self.message = message
    }

    init(_ operation: MessageSendOperationCommand) throws {
        let command = operation.command
        guard let room = command.roomID.uuidValue, let sender = command.senderUserID.uuidValue,
              let message = command.clientMessageID.uuidValue else {
            throw RoomCallFailure.notAccepted(.invalidRequest)
        }
        self.room = room
        self.sender = sender
        self.message = message
    }
}

/// Only confirmed permanent outcomes enter this bounded cache. A miss follows
/// the durable execution path; absence in memory never authorizes a new insert.
private final class SendPreparationResultMemory: Sendable {
    private typealias Key = PreparedSendKey
    private final class Partition: Sendable {
        let rows = Mutex(BoundedInsertionCache<Key, SendResultRow>(capacity: 256))
    }
    // Fixed total capacity, independent of online users. Rooms do not await a
    // node-wide result Actor before SQL or after COMMIT. Fingerprinting and
    // response construction happen outside the short per-partition lock.
    private let partitions = (0..<32).map { _ in Partition() }
    private func partition(_ key: Key) -> Partition {
        partitions[key.room.hashValue & (partitions.count - 1)]
    }
    func snapshot(_ commands: [MessageSendOperationCommand]) -> [PreparedSendKey: SendResultRow] {
        let startedAt = ContinuousClock.now
        defer { SendPathTrace.current?.record("prepare_result_memory", from: startedAt) }
        var result: [PreparedSendKey: SendResultRow] = [:]
        for command in commands {
            guard let key = try? Key(command),
                  let row = partition(key).rows.withLock({ $0.value(for: key) }) else { continue }
            result[key] = row
        }
        return result
    }
    func remember(commands: [MessageSendOperationCommand], results: [RoomMessagingResult]) {
        let startedAt = ContinuousClock.now
        defer { SendPathTrace.current?.record("commit_result_memory", from: startedAt) }
        guard commands.count == results.count else { return }
        for (command, result) in zip(commands, results) {
            guard case .sendOperation(.receipt(let receipt)) = result,
                  let key = try? Key(command),
                  case .accepted(let accepted) = receipt.outcome,
                  let message = accepted.messageID.uuidValue,
                  let fingerprint = try? command.fingerprint,
                  let resolved = Int64(exactly: receipt.resolvedAtMilliseconds) else { continue }
            let row = SendResultRow(messageID: message, roomSequence: Int64(accepted.roomSequence),
                    domainFingerprint: command.command.fingerprint.digest, fingerprintVersion: 3,
                    operationFingerprint: fingerprint.digest, resolvedAt: resolved)
            partition(key).rows.withLock { $0.insert(row, for: key) }
        }
    }
}
