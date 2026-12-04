import IMV2ServerInfrastructure
import IMV2ServerApplication
import IMV2ServerContracts
import FluentKit
import Foundation
import Synchronization
import IMV2ActorContracts
import IMV2ActorRuntime
import IMV2Core

/// 每个配置的物理所有者对应一个值。连接池句柄、额度缓存和批处理器
/// 在多个激活间共享，不按房间分配。
public struct V2RoomServerOwnerResources: Sendable, V2SendOperationOwnerMetricsReading {
    let sendDatabase: any Database
    let database: any Database
    /// Restoration uses the physical owner's initialization pool. Business
    /// handlers retain the foreground database and its separate connection budget.
    let activationInitializationDatabase: any Database
    private(set) var writes: PostgresV2RoomWriteStore
    let mutations: PostgresV2MessageMutationOperationStore
    let identities: any V2MembershipIdentitySnapshotValidating
    let invitationSecretIssuer: V2GroupInviteSecretIssuer
    let invitationIdentities: any V2GroupInvitationIdentityReading
    let receipts: V2ActorRoomReceiptExecutor
    let receiptBatcher: V2HostRoomReceiptBatcher
    let queries: V2ActorRoomQueryExecutor
    let recovery: V2HostRoomRecoveryQueryBatcher
    let capacity: V2CapacityProfile
    let messageLimits: V2MessageCommandLimits
    let maximumEditBytes: Int
    let databaseWorkAdmission: V2DatabaseWorkAdmissionController?
    let committedMessageObserver: (any V2CommittedMessageBatchObserving)?
    public let sendOperationMetrics = V2SendOperationBatchMetrics()
    /// One fixed-cardinality recorder per physical owner, shared by its room
    /// activations and resource copies; no room or recipient IDs are retained.
    public let profileReadDiagnostics = V2ProfilePresentationReadDiagnostics()
    let durableSendSchedulingConfiguration: V2SendOperationSchedulingConfiguration
    fileprivate let durableOwner = V2RoomDurableOwnerHolder()
    fileprivate let subscriptionHost: V2RoomSubscriptionHost
    fileprivate let committedFacts: V2RoomCommittedFactsFeed
    fileprivate var policyAuthorizations: V2RoomPolicyAuthorizationService?

    /// Bind the required memory policy service before installing the owner factory.
    package func usingPolicyAuthorizations(_ service: V2RoomPolicyAuthorizationService) throws -> Self {
        guard durableOwner.current == nil else {
            throw V2ActorContractError.invalidConfiguration("policy authorization factory already bound")
        }
        var copy = self
        copy.policyAuthorizations = service
        copy.writes = writes.usingPolicyAuthorizations(service)
        return copy
    }

    public init(database: any Database, initializationDatabase: any Database,
                sendDatabase: any Database, writes: PostgresV2RoomWriteStore,
                membershipIdentities: any V2MembershipIdentitySnapshotValidating,
                invitationIdentities: any V2GroupInvitationIdentityReading,
                invitationSecretIssuer: V2GroupInviteSecretIssuer,
                receiptProjectionDelivery: any V2UserShardProjectionDelivering,
                capacityProfile: V2CapacityProfile, messageLimits: V2MessageCommandLimits,
                maximumEditBytes: Int, contentReviewMode: V2ContentReviewMode,
                queryBatchConfiguration: V2HostRoomRecoveryQueryBatcher.Configuration,
                receiptBatchConfiguration: V2RoomReceiptBatchConfiguration = .init(
                    maximumBatchSize: 64, maximumDelay: .milliseconds(2),
                    maximumInFlightBatches: 4, maximumPendingRequests: 256),
                databaseWorkAdmission: V2DatabaseWorkAdmissionController? = nil,
                committedMessageObserver: (any V2CommittedMessageBatchObserving)? = nil,
                maximumActiveRooms: Int = 8192,
                maximumRoomSubscriptionBindings: Int = 8192,
                durableSendSchedulingConfiguration: V2SendOperationSchedulingConfiguration = .init()) throws {
        guard maximumEditBytes > 0, maximumActiveRooms > 0, maximumRoomSubscriptionBindings > 0 else {
            throw V2ActorContractError.invalidConfiguration("room edit bytes")
        }
        let host = V2RoomSubscriptionHost(maximumRooms: maximumActiveRooms,
            maximumBindings: maximumRoomSubscriptionBindings)
        let facts = V2RoomCommittedFactsFeed(downstream: committedMessageObserver,
            notify: { host.signal(room: $0) }, maximumRooms: maximumActiveRooms)
        self.subscriptionHost = host; self.committedFacts = facts
        host.install(feed: facts)
        // Opt in only when writes and database share the physical owner.
        self.durableSendSchedulingConfiguration = durableSendSchedulingConfiguration
        self.database = database
        self.sendDatabase = sendDatabase
        self.activationInitializationDatabase = (initializationDatabase as? V2EventLoopBalancedDatabase)?
            .usingObservationSource(.lifecycle) ?? initializationDatabase
        self.mutations = .init(database:database,contentReviewMode:contentReviewMode,identities:membershipIdentities,committedMessageObserver:facts)
        self.writes = writes
        self.identities = membershipIdentities
        self.invitationSecretIssuer = invitationSecretIssuer
        self.invitationIdentities = invitationIdentities
        let receipts = V2ActorRoomReceiptExecutor(database: database, projectionDelivery: receiptProjectionDelivery)
        self.receipts = receipts
        self.receiptBatcher = .init(executor: receipts,
            configuration: receiptBatchConfiguration,
            databaseWorkAdmission: databaseWorkAdmission)
        let queries = V2ActorRoomQueryExecutor(database: database)
        self.queries = queries
        self.recovery = .init(executor: queries, configuration: queryBatchConfiguration,
            databaseWorkAdmission: databaseWorkAdmission,
            sqlContinuationMetrics: sendOperationMetrics)
        self.capacity = capacityProfile
        self.messageLimits = messageLimits
        self.maximumEditBytes = maximumEditBytes
        self.databaseWorkAdmission = databaseWorkAdmission
        self.committedMessageObserver = facts
    }

    public func recoveryBatchPressureSnapshot() -> V2RoomRecoveryBatchPressureSnapshot {
        recovery.pressureSnapshot()
    }

    public func shutdownRoomSubscriptionDelivery(deadline: ContinuousClock.Instant = .now + .seconds(5)) async {
        await subscriptionHost.close(deadline: deadline)
    }

    public func shutdownRoomReadQueries() async {
        await recovery.shutdown()
    }

    public func sendOperationOwnerMetricsSnapshot() async -> V2SendOperationOwnerMetricsSnapshot {
        guard let context = durableOwner.current else { return .init() }
        return await context.batcher.sendOperationOwnerMetricsSnapshot()
    }

    /// Room lifecycle drains preparation; the dispatcher drains writes before SQL pools close.
    public func shutdownDurableSendOperations() async {
        if let context = durableOwner.current {
            await context.batcher.shutdown()
        }
        await policyAuthorizations?.shutdown()
    }
}

private struct V2RoomDurableOwnerContext: Sendable {
    let store: PostgresV2MessageSendOperationStore
    let batcher: V2DurableSendOperationOwnerBatcher
    let directPreparation: V2RoomSendPreparation
}

/// Value copies for logical shards retain this single physical-owner identity.
/// A factory binds its injected clock exactly once; a second factory cannot
/// silently reuse a store carrying a different clock or preparation witness.
private final class V2RoomDurableOwnerHolder: Sendable {
    let id = UUID()
    private let context = Mutex<V2RoomDurableOwnerContext?>(nil)
    var current: V2RoomDurableOwnerContext? { context.withLock { $0 } }

    func install(_ make: () throws -> V2RoomDurableOwnerContext) throws {
        try context.withLock {
            guard $0 == nil else {
                throw V2ActorContractError.invalidConfiguration("durable owner factory already bound")
            }
            $0 = try make()
        }
    }
}

/// Freeze each logical owner's configured value once. Activations retain this
/// reference instead of storing the large resource bundle in every room actor.
private final class V2RoomServerOwnerResourceReference: Sendable {
    let value: V2RoomServerOwnerResources
    init(_ value: V2RoomServerOwnerResources) { self.value = value }
}

/// Server 持有具体的领域处理器；Runtime 负责调度与生命周期，
/// Cluster 负责认证与传输。后两者都不导入 Server。
public struct V2RoomServerActivationFactory: Sendable {
    private let owners: [String: V2RoomServerOwnerResourceReference]
    private let deliverySessions = V2RoomDeliverySessionHost()
    private let safetyActorUserID: UserID?
    private let now: @Sendable () -> Date

    public func configureRoomSubscriptionDelivery(sendBatch: @escaping V2RoomSubscriptionDeliveryPump.SendBatch, sendPulse: @escaping V2RoomDeliverySessionHost.SendPulse, hostReady: @escaping @Sendable () async -> Bool, invalidations: AsyncStream<Void>, maximumCalls: Int) async throws {
        guard maximumCalls > 0 else { throw V2ActorContractError.invalidConfiguration("subscription calls") }
        await deliverySessions.configure(send: sendPulse, hostReady: hostReady, invalidations: invalidations)
        let sessions = deliverySessions
        var seen: Set<UUID> = []
        for reference in owners.values where seen.insert(reference.value.durableOwner.id).inserted {
            let resource = reference.value
            try await resource.subscriptionHost.configure(sendBatch: sessions.guardedSender(sendBatch), maximumCalls: maximumCalls)
        }
    }

    public func roomDeliveryPeerUnavailable(host: V2ActorHostIdentity, gateway: V2GatewayRealtimeIdentity) async {
        await deliverySessions.peerUnavailable(host: host, gateway: gateway)
    }

    public func shutdownRoomSubscriptionDelivery() async {
        let deadline = ContinuousClock.now + .seconds(5)
        await deliverySessions.close()
        var seen: Set<UUID> = []
        for reference in owners.values where seen.insert(reference.value.durableOwner.id).inserted {
            await reference.value.shutdownRoomSubscriptionDelivery(deadline: deadline)
        }
    }

    public init(owners: [String: V2RoomServerOwnerResources], safetyActorUserID: UserID?,
                now: @escaping @Sendable () -> Date = Date.init) throws {
        guard !owners.isEmpty else { throw V2ActorContractError.invalidConfiguration("room owner resources") }
        for key in owners.keys { _ = try V2RoomDataOwner(shardID: key, epoch: 0) }
        for aliases in Dictionary(grouping: owners.values, by: { $0.durableOwner.id }).values {
            let service = aliases.first!.policyAuthorizations
            guard aliases.allSatisfy({ $0.policyAuthorizations === service }) else {
                throw V2ActorContractError.invalidConfiguration("physical owner policy authorization aliases")
            }
        }
        guard owners.values.allSatisfy({ $0.policyAuthorizations != nil }) else {
            throw V2ActorContractError.invalidConfiguration("room policy authorization required")
        }
        var installed: Set<UUID> = []
        for resources in owners.values where installed.insert(resources.durableOwner.id).inserted {
            try resources.durableOwner.install {
                let limit = resources.durableSendSchedulingConfiguration.maximumPendingRequests
                    .multipliedReportingOverflow(by: resources.messageLimits.maxUTF8Bytes)
                guard !limit.overflow, limit.partialValue > 0 else {
                    throw V2ActorContractError.invalidConfiguration("durable owner pending bytes")
                }
                let store = PostgresV2MessageSendOperationStore(database: resources.sendDatabase,
                    writes: resources.writes, clock: now,
                    committedMessageObserver: resources.committedMessageObserver,
                    sendOperationMetrics: resources.sendOperationMetrics,
                    initializationDatabase: resources.activationInitializationDatabase)
                let batcher = try V2DurableSendOperationOwnerBatcher(store: store,
                    capacityProfile: resources.capacity, now: now,
                    configuration: resources.durableSendSchedulingConfiguration,
                    maximumRetainedBytes: limit.partialValue)
                guard let policies = resources.policyAuthorizations else {
                    throw V2ActorContractError.invalidConfiguration("room policy authorization required")
                }
                let directPreparation: V2RoomSendPreparation = { commands, token, deadline in
                    try await policies.prepareRoomTurn(store: store,
                        request: .init(commands: commands, token: token, deadline: deadline),
                        now: now)
                }
                return .init(store: store, batcher: batcher, directPreparation: directPreparation)
            }
        }
        self.owners = owners.mapValues(V2RoomServerOwnerResourceReference.init)
        self.safetyActorUserID = safetyActorUserID
        self.now = now
    }

    /// Recorders are aggregated at the Gateway. Physical lease aliases select
    /// one existing owner recorder, so each actual lifecycle SQL is counted once.
    public var sqlContinuationMetricsByOwner: [String: V2SendOperationBatchMetrics] {
        owners.mapValues { $0.value.sendOperationMetrics }
    }

    public func runtimeFactory() -> V2RoomActivationFactory<V2RoomRequest, V2RoomResponse> {
        .init(recoveryBatch: { items in
            guard let first = items.first, let resources = owners[first.token.owner.shardID]?.value,
                  items.allSatisfy({ $0.token.owner == first.token.owner && $0.query.kind == .state }) else {
                return .rolledBack(.invalidRequest)
            }
            let deadline = items.map(\.deadline).min()!
            let turns = items.map {
                V2GrantedRoomReadTurn(token: $0.token, actorUserID: $0.query.actorUserID,
                    batchDeadline: deadline, callDeadline: $0.deadline)
            }
            do {
                let values = try await V2RoomSQLContinuationObservation.$metrics.withValue(resources.sendOperationMetrics) {
                    try await resources.recovery.states(turns)
                }
                let outputs = items.map { item -> V2RoomRecoveryBatchCallOutcome in
                    let key = V2RoomStateReadKey(roomID: item.query.roomID, viewerUserID: item.query.actorUserID)
                    guard let result = values[key] else {
                        return .init(token: item.token, query: item.query, outcome: .failure(.outcomeUnknown))
                    }
                    switch result {
                    case .success(let value):
                        return .init(token: item.token, query: item.query,
                            outcome: .result(.recovery(.state(.init(value)))))
                    case .failure(let error):
                        let classified: V2RoomTransactionCompletion<Void> = v2RoomDomainCompletion(error)
                        let failure: V2RoomCallFailure
                        switch classified {
                        case .rolledBack(let reason): failure = .rolledBack(reason)
                        default: failure = .outcomeUnknown
                        }
                        return .init(token: item.token, query: item.query, outcome: .failure(failure))
                    }
                }
                return .committed(outputs)
            } catch { return v2RoomDomainCompletion(error) }
        }, pureRoomLogPull: { token, request, deadline in
            guard case .roomLog(.pull(let query)) = request,
                  query.roomID == token.roomID, let resources = owners[token.owner.shardID]?.value else {
                return .rolledBack(.invalidRequest)
            }
            do {
                return try await V2RoomSQLDeadline.withDeadline(deadline) {
                    try await V2RoomSQLContinuationObservation.$metrics.withValue(resources.sendOperationMetrics) {
                        do {
                            return .committed(.roomLog(try await resources.recovery.pull(.init(
                                token: token, query: query, callDeadline: deadline))))
                        } catch let error as V2GroupEventLogError {
                            return .committed(.roomLog(.failure(.init(error))))
                        }
                    }
                }
            } catch { return v2RoomDomainCompletion(error) }
        }) { token in
            let instance = V2RoomServerActivation(token: token, resources: owners[token.owner.shardID],
                safetyActorUserID: safetyActorUserID, now: now, deliverySessions: deliverySessions)
            let recorder = owners[token.owner.shardID]?.value.sendOperationMetrics
            return .init(restore: { context in
                try await V2RoomSQLContinuationObservation.$metrics.withValue(recorder) {
                    try await instance.restore(context: context)
                }
            },
                invalidateReservation: { await instance.invalidate($0) },
                hasLiveSubscriptions: { await deliverySessions.hasLiveSubscription(for: token) },
                close: { await instance.close() })
        }
    }
}

/// 此处不将成员关系、策略、内容或游标快照当作永久权限依据。
/// 恢复会重建处理器并校验持久化房间；
/// 每项操作都在自身激活围栏下读取当前事实。
private actor V2RoomServerActivation {
    private let token: V2RoomActivationToken
    private let ownerResources: V2RoomServerOwnerResourceReference?
    private let safetyActorUserID: UserID?
    private let now: @Sendable () -> Date
    private let deliverySessions: V2RoomDeliverySessionHost
    private var sessionGateways: Set<V2GatewayRealtimeIdentity> = []
    private var subscriptionOwner: V2RoomSubscriptionOwner?
    private var restoringSubscription = false
    private var subscriptionRestoreWaiters: [CheckedContinuation<Void, Never>] = []
    private var lifetime: V2RoomActivationLifetime?
    private var handlers: Handlers?
    private nonisolated let didClose = Atomic<Bool>(false)
    private nonisolated var closed: Bool { didClose.load(ordering: .acquiring) }

    init(token: V2RoomActivationToken, resources: V2RoomServerOwnerResourceReference?,
         safetyActorUserID: UserID?, now: @escaping @Sendable () -> Date, deliverySessions: V2RoomDeliverySessionHost) {
        self.token = token
        self.deliverySessions = deliverySessions
        self.ownerResources = resources
        self.safetyActorUserID = safetyActorUserID
        self.now = now
    }

    func restore(context: V2RoomActivationRestorationContext) async throws -> V2RoomTurnLane<V2RoomRequest,V2RoomResponse>.Execute {
        guard context.token == token else { throw V2RoomCallFailure.notAccepted(.staleActivation) }
        try await context.validate()
        let deadline = context.deadline
        guard !closed, handlers == nil, let resources = ownerResources?.value else {
            throw V2RoomCallFailure.notAccepted(.unavailable)
        }
        guard ContinuousClock.now < deadline else { throw V2RoomCallFailure.notAccepted(.deadlineExceeded) }
        self.lifetime = context.lifetime
        let created = try Handlers(token: token, lifetime: context.lifetime, resources: resources, now: now)
        let token = self.token
        let initialization = try await V2RoomSQLDeadline.withDeadline(deadline) {
            return try await v2RestoreRoomSendInitialization(database: resources.activationInitializationDatabase,
                token: token)
        }
        guard !closed, ContinuousClock.now < deadline else {
            throw V2RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        try await context.validate()
        try await resources.policyAuthorizations?.installRoomInitialization(initialization)
        await resources.durableOwner.current?.store.installSendInitialization(initialization)
        guard !closed, ContinuousClock.now < deadline else {
            await resources.durableOwner.current?.store.invalidateSendState(token: token)
            await resources.policyAuthorizations?.retire(token: token)
            throw V2RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        do { try await context.validate() }
        catch {
            await resources.durableOwner.current?.store.invalidateSendState(token: token)
            await resources.policyAuthorizations?.retire(token: token)
            throw error
        }
        handlers = created
        let messages = created.messages, metrics = resources.sendOperationMetrics
        // The host installs this capability in exactly one lane after restoration
        // and rechecks the authority before each turn. Sends need no mutable
        // subscription state; control and mutations remain on the activation actor.
        return { [self] turn in
            await V2RoomSQLContinuationObservation.$metrics.withValue(metrics) {
                if let first = turn.items.first, case .messaging(.sendOperation) = first.request {
                    guard !closed else { return .rolledBack(.notReady) }
                    return await Self.executeSends(turn, token: token, messages: messages, metrics: metrics)
                }
                return await executeControl(turn)
            }
        }
    }

    private nonisolated static func executeSends(_ turn: V2RoomTurn<V2RoomRequest>, token: V2RoomActivationToken,
        messages: any V2RoomMessagingExecuting, metrics: V2SendOperationBatchMetrics
    ) async -> V2RoomTransactionCompletion<[V2RoomResponse]> {
        V2SendPathTrace.current?.mark("turn_executor_enter")
        defer { V2SendPathTrace.current?.mark("turn_executor_return") }
        guard turn.context.token == token, let first = turn.items.first else { return .rolledBack(.invalidRequest) }
        var prior: UInt64?, deadline = first.deadline
        var commands: [V2MessageSendOperationCommand] = []
        commands.reserveCapacity(turn.items.count)
        for item in turn.items {
            guard case .messaging(.sendOperation(let command)) = item.request, command.command.roomID == token.roomID,
                  prior.map({ $0 < item.ordinal }) ?? true else { return .rolledBack(.invalidRequest) }
            prior = item.ordinal
            deadline = min(deadline, item.deadline)
            commands.append(command)
        }
        guard ContinuousClock.now < deadline else { return .rolledBack(.deadlineExceeded) }
        let started = ContinuousClock.now, callDeadline = deadline, batch = commands
        metrics.recordCompletedStage(.roomQueueWait, duration: turn.context.queueWaitDuration)
        metrics.begin(commandCount: batch.count)
        var outcome = V2SendOperationBatchMetrics.Outcome.outcomeUnknown
        defer { metrics.finish(commandCount: batch.count, outcome: outcome, duration: started.duration(to: .now)) }
        do {
            let results = try await V2RoomSQLDeadline.withDeadline(callDeadline) {
                try await v2ExecutePreparedRoomSendOperationBatch {
                    V2SendPathTrace.current?.mark("turn_prepare_closure_enter")
                    return try await messages.prepareSendOperationBatch(batch, deadline: callDeadline)
                }
            }
            guard results.count == batch.count else { return .outcomeUnknown }
            outcome = .committed
            return .committed(results.map(V2RoomResponse.messaging))
        } catch {
            let completion: V2RoomTransactionCompletion<[V2RoomResponse]> = v2RoomDomainCompletion(error)
            if case .rolledBack = completion { outcome = .rolledBack }
            return completion
        }
    }

    private func executeControl(_ turn: V2RoomTurn<V2RoomRequest>) async -> V2RoomTransactionCompletion<[V2RoomResponse]> {
        V2SendPathTrace.current?.mark("turn_executor_enter")
        defer { V2SendPathTrace.current?.mark("turn_executor_return") }
        guard !closed, let handlers, let resources = ownerResources?.value else { return .rolledBack(.notReady) }
        guard turn.context.token == token, !turn.items.isEmpty,
              turn.items.allSatisfy({ $0.request.roomID == token.roomID }),
              zip(turn.items, turn.items.dropFirst()).allSatisfy({ pair in pair.0.ordinal < pair.1.ordinal }) else {
            return .rolledBack(.invalidRequest)
        }
        // Single-viewer and service-authorized cohort envelopes share only
        // contiguous profile turns. Total target work and bytes remain bounded.
        let profileCounts = turn.items.compactMap { $0.request.profileVisibilityTargetCount }
        let isProfileTurn = profileCounts.count == turn.items.count
            && profileCounts.reduce(0, +) <= 100
        guard turn.items.count == 1 || isProfileTurn else {
            return .rolledBack(.invalidRequest)
        }
        guard turn.items.allSatisfy({ ContinuousClock.now < $0.deadline }) else {
            return .rolledBack(.deadlineExceeded)
        }
        let callDeadline = turn.items.map(\.deadline).min()!
        do {
            let completion: V2RoomTransactionCompletion<[V2RoomResponse]> = try await V2RoomSQLDeadline.withDeadline(callDeadline) {
                if isProfileTurn {
                    resources.profileReadDiagnostics.recordDuration(.roomOwnerQueue, duration: turn.context.queueWaitDuration)
                    let groups = turn.items.map { item -> [V2ActorProfileVisibilityBatchWire] in
                        switch item.request {
                        case .mediaAuthorization(.profileVisibilityBatch(let request)): [request]
                        case .mediaAuthorization(.profileVisibilityCohort(let request)): request.requests
                        default: []
                        }
                    }
                    let requests = groups.flatMap { $0 }
                    let results = try await resources.profileReadDiagnostics.measure(.roomOwnerRead) {
                        try await v2WithAdmittedRoomDatabaseWork(resources.databaseWorkAdmission,
                            workClass: .interactiveRead, callerDeadline: callDeadline) {
                            try await resources.profileReadDiagnostics.measure(.roomOwnerExecution) {
                                try await handlers.media.executeProfileVisibilityBatch(requests)
                            }
                        }
                    }
                    guard results.count == requests.count else { return .outcomeUnknown }
                    var offset = 0
                    var responses: [V2RoomResponse] = []
                    for (item, group) in zip(turn.items, groups) {
                        let values = results[offset..<(offset + group.count)]
                        offset += group.count
                        if case .mediaAuthorization(.profileVisibilityCohort) = item.request {
                            let snapshots = values.compactMap { result -> V2ActorProfileVisibilityBatchSnapshotWire? in
                                if case .profilesVisible(let value) = result { return value }; return nil
                            }
                            guard snapshots.count == group.count else { return .outcomeUnknown }
                            responses.append(.mediaAuthorization(.profilesVisibleCohort(snapshots)))
                        } else {
                            guard group.count == 1, let value = values.first else { return .outcomeUnknown }
                            responses.append(.mediaAuthorization(value))
                        }
                    }
                    return .committed(responses)
                }
                // Only mutations invalidate room-side acceptance state. Read,
                // receipt and subscription progress must retain the warm state.
                switch turn.items[0].request {
                case .administration, .maintenance, .forward, .messaging:
                    await resources.durableOwner.current?.store.invalidateSendState(token: token)
                default: break
                }
                let item = turn.items[0]
                let executeCommand: @Sendable (V2RoomPermissionCommit?) async throws -> V2RoomResponse = { permissionCommit in
                    if let workClass = item.request.hostDatabaseWorkClass {
                        return try await v2WithAdmittedRoomDatabaseWork(resources.databaseWorkAdmission,
                            workClass: workClass, callerDeadline: item.deadline) {
                            try await self.dispatch(item.request, handlers: handlers, resources: resources,
                                batchDeadline: turn.context.batchDeadline, callDeadline: item.deadline,
                                activationValidUntil: turn.context.activationValidUntil, permissionCommit: permissionCommit)
                        }
                    }
                    return try await self.dispatch(item.request, handlers: handlers, resources: resources,
                        batchDeadline: turn.context.batchDeadline, callDeadline: item.deadline,
                        activationValidUntil: turn.context.activationValidUntil, permissionCommit: permissionCommit)
                }
                let response: V2RoomResponse
                if let receiveReset = item.request.permissionMutationReceiveReset, let subscriptionOwner {
                    guard let lifetime else { return .outcomeUnknown }
                    do {
                        response = try await subscriptionOwner.withPermissionMutation(token: token, deadline: item.deadline) { users, version in
                            let commit = try V2RoomPermissionCommit(database: resources.database, token: self.token,
                                lifetime: lifetime, trackedUserIDs: users, baseVersion: version, requiresReceiveReset: receiveReset)
                            let response = try await executeCommand(commit)
                            return .init(result: response, effect: commit.effect())
                        }
                    } catch {
                        try? await subscriptionOwner.close()
                        for gateway in sessionGateways {
                            await deliverySessions.controlFailed(host: token.host, gateway: gateway)
                        }
                        return .outcomeUnknown
                    }
                } else { response = try await executeCommand(nil) }
                if item.request.needsSubscriptionReadSignal { resources.subscriptionHost.signal(room: token.roomID) }
                return .committed([response])
            }
            return completion
        } catch { return v2RoomDomainCompletion(error) }
    }

    private func dispatch(_ request: V2RoomRequest, handlers: Handlers,
                          resources: V2RoomServerOwnerResources,
                          batchDeadline: ContinuousClock.Instant,
                          callDeadline: ContinuousClock.Instant, activationValidUntil: ContinuousClock.Instant?,
                          permissionCommit: V2RoomPermissionCommit? = nil) async throws -> V2RoomResponse {
        switch request {
        case .roomSubscription(let command):
            try command.validate()
            guard command.roomID == token.roomID else { return .roomSubscription(.failure(.invalidRequest)) }
            var unavailableStage = V2RoomSubscriptionOwnerFailureMetrics.Reason.restoreUnavailable
            do {
                guard let activationValidUntil, activationValidUntil > .now else {
                    throw V2RoomCallFailure.notAccepted(.authorityLost)
                }
                let owner = try await subscriptions(resources: resources, deadline: callDeadline)
                switch command {
                case .subscribe(let value):
                    unavailableStage = .retainDeliverySessionUnavailable
                    let session = try await deliverySessions.retain(activation: token, gateway: value.gatewayDescriptor)
                    sessionGateways.insert(value.gatewayDescriptor.identity)
                    unavailableStage = .subscribeUnavailable
                    let grant: V2RoomSubscriptionOwner.Grant
                    do { grant = try await owner.subscribe(gateway: value.gatewayDescriptor.identity, userID: value.actorUserID, token: token, deadline: callDeadline) }
                    catch { await releaseUnreferencedSession(value.gatewayDescriptor.identity); throw error }
                    return .roomSubscription(.granted(.init(fence: grant.fence, memberRevision: grant.memberRevision, userBaselineSequence: grant.baselineSequence, deliverySession: session)))
                case .reset(let value):
                    unavailableStage = .retainDeliverySessionUnavailable
                    let session = try await deliverySessions.retain(activation: token, gateway: value.gatewayDescriptor,
                        replacing: value.replacingDeliverySession)
                    sessionGateways.insert(value.gatewayDescriptor.identity)
                    unavailableStage = .resetUnavailable
                    let grant: V2RoomSubscriptionOwner.Grant
                    do { grant = try await owner.resetGrant(gateway: value.gatewayDescriptor.identity, userID: value.actorUserID, expectedFence: value.expectedFence, token: token, deadline: callDeadline) }
                    catch { await releaseUnreferencedSession(value.gatewayDescriptor.identity); throw error }
                    return .roomSubscription(.granted(.init(fence: grant.fence, memberRevision: grant.memberRevision, userBaselineSequence: grant.baselineSequence, deliverySession: session)))
                case .activate(let value):
                    guard let pump = await resources.subscriptionHost.currentPump() else { return .roomSubscription(.failure(.unavailable)) }
                    let bound = try await owner.activate(to: pump, descriptor: value.gatewayDescriptor, userID: value.actorUserID, fence: value.fence, token: token, deadline: callDeadline)
                    if !bound { V2RoomSubscriptionOwnerFailureMetrics.shared.record(.pumpBindRefused) }
                    return .roomSubscription(bound ? .activated : .failure(.overloaded))
                case .unsubscribe(let value):
                    try await owner.unsubscribe(gateway: value.gatewayDescriptor.identity, userID: value.actorUserID, memberRevision: value.memberRevision, expectedFence: value.expectedFence, token: token, deadline: callDeadline)
                    return .roomSubscription(.unsubscribed)
                }
            } catch {
                if let ownerError = error as? V2RoomSubscriptionOwnerError {
                    switch ownerError {
                    case .busy: V2RoomSubscriptionOwnerFailureMetrics.shared.record(.busy)
                    case .catchUpRequired: V2RoomSubscriptionOwnerFailureMetrics.shared.record(.catchUpRequired)
                    case .overloaded: V2RoomSubscriptionOwnerFailureMetrics.shared.record(.overloaded)
                    default: break
                    }
                }

                let failure = try v2RoomSubscriptionFailure(for: error)
                if failure == .unavailable {
                    switch command {
                    case .subscribe, .reset: V2RoomSubscriptionOwnerFailureMetrics.shared.record(unavailableStage)
                    case .activate, .unsubscribe: break
                    }
                }
                return .roomSubscription(.failure(failure))
            }
        case .forward(let command):
            do { return .forward(try await handlers.forwarding.execute(command)) }
            catch V2ForwardExportError.ownerChanged, V2ForwardInboxError.ownerChanged {
                throw V2RoomActorStateError.activationChanged
            } catch {
                if let failure = V2ActorForwardFailureWire(domainError: error) { return .forward(.failure(failure)) }
                throw error
            }
        case .mediaAuthorization(let query):
            do { return .mediaAuthorization(try await handlers.media.execute(query)) }
            catch V2MediaStoreError.downloadNotAuthorized { return .mediaAuthorization(.notVisible) }
        case .maintenance(let command):
            return .maintenance(try await handlers.maintenance.execute(command, token: token))
        case .messaging(let command):
            return .messaging(try await handlers.messages.execute(command))
        case .administration(let command):
            do {
                let administration: any V2RoomAdministrationExecuting
                if let permissionCommit {
                    administration = try V2RoomAdministrationDomainExecutor(database: resources.database,
                        invitationSecretIssuer: resources.invitationSecretIssuer, invitationIdentities: resources.invitationIdentities,
                        token: token, capacityProfile: resources.capacity, membershipIdentities: resources.identities,
                        permissionCommit: permissionCommit, now: now)
                } else { administration = handlers.administration }
                if case .trustedSafety(let value) = command {
                    guard let safetyActorUserID else { throw V2RoomCallFailure.notAccepted(.invalidRequest) }
                    return .administration(try await administration.executeTrustedSafety(value,
                        authority: .init(safetyActorUserID: safetyActorUserID)))
                }
                return .administration(try await administration.executeUser(command))
            } catch {
                if let failure = V2ActorAdministrationFailureWire(domainError: error) {
                    return .administration(.failure(failure))
                }
                throw error
            }
        case .administrationQuery(let query):
            do { return .administration(try await handlers.administration.execute(query)) }
            catch {
                if let failure = V2ActorAdministrationFailureWire(domainError: error) {
                    return .administration(.failure(failure))
                }
                throw error
            }
        case .receipt(let command):
            return .receipt(try await resources.receiptBatcher.record(.init(command: command, token: token,
                batchDeadline: batchDeadline, callDeadline: callDeadline, ingressAt: now())))
        case .receiptQuery(let query):
            return .receipt(try await handlers.receipts.query(query))
        case .roomLog(let query):
            do { return .roomLog(try await handlers.queries.log(query)) }
            catch let failure as V2GroupEventLogError { return .roomLog(.failure(.init(failure))) }
        case .directory(let query):
            return .directory(try await handlers.queries.directory(query))
        case .recovery(let query):
            let granted = V2GrantedRoomReadTurn(token: token, actorUserID: query.actorUserID,
                batchDeadline: batchDeadline, callDeadline: callDeadline)
            switch query.kind {
            case .state: return .recovery(.state(.init(try await resources.recovery.state(granted))))
            case .latestVisible: return .recovery(.latestVisible(.init(try await resources.recovery.latestVisible(granted))))
            }
        case .specialAccountAudit(let command):
            return .specialAccountAudit(try await handlers.audit.execute(command))
        case .invitationQuery(let query):
            do { return .invitation(try await handlers.invitations.execute(query)) }
            catch let failure as V2GroupInvitationServiceError { return .invitation(.failure(.init(domain: failure))) }
            catch let failure as V2GroupInvitationValidationError { return .invitation(.failure(.init(validationError: failure))) }
        }
    }

    private func subscriptions(resources: V2RoomServerOwnerResources, deadline: ContinuousClock.Instant) async throws -> V2RoomSubscriptionOwner {
        if let subscriptionOwner { return subscriptionOwner }
        guard !closed, !restoringSubscription else { throw V2RoomSubscriptionOwnerError.busy }
        guard await resources.subscriptionHost.currentPump() != nil else { throw V2RoomSubscriptionOwnerError.closed }
        restoringSubscription = true; defer {
            restoringSubscription = false
            let waiters = subscriptionRestoreWaiters; subscriptionRestoreWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        guard let lifetime else { throw V2RoomCallFailure.notAccepted(.notReady) }
        let source = try PostgresV2RoomSubscriptionSource(database: resources.database, activation: token, lifetime: lifetime, databaseWorkAdmission: resources.databaseWorkAdmission)
        let host = resources.subscriptionHost
        let roomID = token.roomID
        let sessions = deliverySessions
        let created = try await V2RoomSubscriptionOwner.restore(source: source, roomID: token.roomID, owner: token.owner,
            activation: token, deadline: deadline, trackedUserIDs: [],
            observeAuthorization: { progress, gateway in
                sessions.observeAuthorization(progress, gateway: gateway)
                if progress.isUnreferenced { host.signal(gateway: .init(roomID: roomID, gateway: gateway)) }
            },
            notifyRetired: { [weak self] gateway in await self?.releaseUnreferencedSession(gateway) },
            notifyChanged: { host.signal(gateway: .init(roomID: roomID, gateway: $0)) })
        guard !closed else { try await created.close(); throw V2RoomSubscriptionOwnerError.closed }
        try await host.register(created, token: token, lifetime: lifetime)
        subscriptionOwner = created
        return created
    }

    private func releaseUnreferencedSession(_ gateway: V2GatewayRealtimeIdentity) async {
        // A reentrant subscribe may have installed a new attachment while an
        // old pump call was settling. Its live reference must remain retained.
        if let subscriptionOwner, await subscriptionOwner.hasGateway(gateway) { return }
        guard sessionGateways.remove(gateway) != nil else { return }
        await deliverySessions.release(activation: token, gateway: gateway)
    }

    func invalidate(_ reservation: V2RoomReservation) async {
        guard reservation.token == token, !closed else { return }
        await ownerResources?.value.writes.invalidateActorHints(token: token)
        await ownerResources?.value.durableOwner.current?.store.invalidateSendState(token: token)
    }

    func close() async {
        guard !closed else { return }
        didClose.store(true, ordering: .releasing)
        if restoringSubscription { await withCheckedContinuation { subscriptionRestoreWaiters.append($0) } }
        if let subscriptionOwner { try? await subscriptionOwner.close() }
        // Keep session responsibility until the room terminal is acknowledged
        // or its failure has invalidated the old shared generation.
        for gateway in sessionGateways { await deliverySessions.release(activation: token, gateway: gateway) }
        sessionGateways.removeAll()
        await ownerResources?.value.subscriptionHost.unregister(token: token)
        subscriptionOwner = nil
        handlers = nil
        lifetime = nil
        await ownerResources?.value.durableOwner.current?.store.invalidateSendState(token: token)
        await ownerResources?.value.writes.closeActorState(token: token)
        await ownerResources?.value.policyAuthorizations?.retire(token: token)
    }

    private struct Handlers: Sendable {
        let messages: any V2RoomMessagingExecuting
        let administration: any V2RoomAdministrationExecuting
        let audit: V2RoomSpecialAccountAuditExecutor
        let invitations: V2RoomInvitationDomainExecutor
        let maintenance: V2ActorRoomMaintenanceExecutor
        let forwarding: V2RoomForwardDomainExecutor
        let media: any V2RoomMediaAuthorizationExecuting
        let queries: any V2RoomQueryExecuting
        let receipts: any V2RoomReceiptQueryExecuting

        init(token: V2RoomActivationToken, lifetime: V2RoomActivationLifetime, resources: V2RoomServerOwnerResources,
             now: @escaping @Sendable () -> Date) throws {
            forwarding = try .init(database: resources.database, token: token, write: resources.writes,
                capacityProfile: resources.capacity, limits: resources.messageLimits, now: now)
            media = try V2RoomMediaAuthorizationDomainExecutor(database: resources.database, token: token, lifetime: lifetime)
            queries = V2BoundRoomQueries(token: token, executor: resources.queries)
            receipts = V2BoundRoomReceiptQueries(token: token, executor: resources.receipts)
            maintenance = .init(database: resources.database, now: now)
            guard let durable = resources.durableOwner.current else {
                throw V2RoomCallFailure.notAccepted(.notReady)
            }
            messages = try V2RoomMessagingExecutor(token: token,
                capacityProfile: resources.capacity, limits: resources.messageLimits,
                maximumEditBytes: resources.maximumEditBytes, now: now,
                mutations: resources.mutations, sendOperations: durable.store,
                sendOperationOwnerBatcher: durable.batcher,
                directSendPreparation: durable.directPreparation)
            administration = try V2RoomAdministrationDomainExecutor(database: resources.database, invitationSecretIssuer: resources.invitationSecretIssuer, invitationIdentities: resources.invitationIdentities, token: token,
                capacityProfile: resources.capacity, membershipIdentities: resources.identities, now: now)
            audit = try .init(token: token, store: .init(database: resources.database), now: now)
            invitations = try .init(database: resources.database, token: token,
                identities: resources.invitationIdentities, capacityProfile: resources.capacity, now: now)
        }
    }
}

private extension V2RoomRequest {
    /// nil means no room-permission mutation. The Bool distinguishes a
    /// receiver cut from send-only changes such as mute, role policy or freeze.
    var permissionMutationReceiveReset: Bool? {
        guard case .administration(let command) = self else { return nil }
        switch command {
        case .membershipSubmit: return true
        case .memberAdministrationSubmit(let value):
            switch value.intent.action { case .remove: return true; case .mute: return false }
        case .groupCapabilitySubmit(let value):
            switch value.intent.action {
            case .rolePermissions: return false
            case .memberRole, .transferOwnership, .dissolve: return true
            case .pin, .announcement: return nil
            }
        case .groupInvitationSubmit(let value):
            if case .decide(_, let decision, _) = value.command.intent.action, decision == .approve { return true }
            return nil
        case .trustedSafety(let value):
            switch value.action { case .freezeRoom, .unfreezeRoom: return false; default: return nil }
        default: return nil
        }
    }
    var needsSubscriptionReadSignal: Bool {
        switch self {
        case .messaging, .administration, .maintenance, .forward, .specialAccountAudit: return true
        case .roomSubscription, .receipt, .recovery, .administrationQuery, .receiptQuery,
             .roomLog, .directory, .invitationQuery, .mediaAuthorization: return false
        }
    }
    var hostDatabaseWorkClass: V2DatabaseWorkClass? {
        switch self {
        case .receipt, .recovery, .roomSubscription: return nil
        case .administrationQuery, .receiptQuery, .roomLog, .directory,
             .invitationQuery, .mediaAuthorization: return .interactiveRead
        case .forward, .maintenance, .messaging, .administration,
             .specialAccountAudit: return .foregroundWrite
        }
    }
}

extension V2RoomMessagingExecutor: V2RoomMessagingExecuting {}
extension V2RoomAdministrationDomainExecutor: V2RoomAdministrationExecuting {}
extension V2RoomMediaAuthorizationDomainExecutor: V2RoomMediaAuthorizationExecuting {}

private struct V2BoundRoomQueries: V2RoomQueryExecuting {
    let token: V2RoomActivationToken
    let executor: V2ActorRoomQueryExecutor

    func log(_ query: V2RoomLogQuery) async throws -> V2RoomLogQueryResult {
        try await executor.log(query, token: token)
    }

    func directory(_ query: V2RoomDirectoryQuery) async throws -> V2RoomDirectoryResult {
        try await executor.directory(query, token: token)
    }
}

private struct V2BoundRoomReceiptQueries: V2RoomReceiptQueryExecuting {
    let token: V2RoomActivationToken
    let executor: V2ActorRoomReceiptExecutor

    func query(_ query: V2RoomReceiptQuery) async throws -> V2RoomReceiptResult {
        try await executor.query(query, token: token)
    }
}

/// One bounded drain worker and transport pump per physical owner. Commit
/// notifications coalesce synchronously; transactions never await network work.
package actor V2RoomSubscriptionHost {
    private struct Entry: Sendable { let token: V2RoomActivationToken; let owner: V2RoomSubscriptionOwner }
    private struct Pending: Sendable {
        var registeredRooms: Set<RoomID> = []
        var rooms: Set<RoomID> = []
        var deliveryRooms: Set<RoomID> = []
        var closed = false
    }
    private nonisolated let pending = Mutex(Pending())
    private nonisolated let factsFeed = Mutex<V2RoomCommittedFactsFeed?>(nil)
    private nonisolated let wakes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var entries: [RoomID: Entry] = [:]
    private var pump: V2RoomSubscriptionDeliveryPump?
    private var worker: Task<Void, Never>?
    private var closed = false
    private let maximumRooms: Int
    private let maximumBindings: Int

    nonisolated func install(feed: V2RoomCommittedFactsFeed) {
        factsFeed.withLock { precondition($0 == nil); $0 = feed }
    }

    package init(maximumRooms: Int = 8192, maximumBindings: Int = 8192) {
        precondition(maximumRooms > 0 && maximumBindings > 0)
        self.maximumRooms = maximumRooms; self.maximumBindings = maximumBindings
    }

    func configure(sendBatch: @escaping V2RoomSubscriptionDeliveryPump.SendBatch, maximumCalls: Int) async throws {
        guard !closed, pump == nil else { throw V2RoomSubscriptionOwnerError.invalidInput }
        let created = V2RoomSubscriptionDeliveryPump(maximumEntries: maximumBindings,
            maximumCalls: maximumCalls, sendBatch: sendBatch)
        pump = created
        await created.start()
        worker = Task { [weak self, stream = wakes.stream] in
            for await _ in stream {
                guard !Task.isCancelled, let self else { return }
                await self.consume()
            }
        }
    }
    func currentPump() -> V2RoomSubscriptionDeliveryPump? { closed ? nil : pump }
    func register(_ owner: V2RoomSubscriptionOwner, token: V2RoomActivationToken, lifetime: V2RoomActivationLifetime) async throws {
        guard lifetime.token == token else { throw V2RoomCallFailure.notAccepted(.staleActivation) }
        guard !closed, pump != nil, entries[token.roomID] == nil, entries.count < maximumRooms else {
            throw V2RoomSubscriptionOwnerError.overloaded
        }
        entries[token.roomID] = .init(token: token, owner: owner)
        pending.withLock { $0.registeredRooms.insert(token.roomID) }
        if let feed = factsFeed.withLock({ $0 }), !feed.register(activation: token) {
            entries.removeValue(forKey: token.roomID)
            pending.withLock { $0.registeredRooms.remove(token.roomID) }
            throw V2RoomSubscriptionOwnerError.overloaded
        }
    }
    func unregister(token: V2RoomActivationToken) {
        guard entries[token.roomID]?.token == token else { return }
        entries.removeValue(forKey: token.roomID)
        factsFeed.withLock { $0 }?.unregister(activation: token)
        pending.withLock { value in
            value.rooms.remove(token.roomID); value.registeredRooms.remove(token.roomID)
            value.deliveryRooms.remove(token.roomID)
        }
    }
    nonisolated func signal(room: RoomID) {
        schedule(room: room, delivery: false)
    }

    nonisolated func signal(gateway: V2RoomSubscriptionDeliveryPump.Key) {
        schedule(room: gateway.roomID, delivery: true)
    }

    private nonisolated func schedule(room: RoomID, delivery: Bool) {
        let needsWake = pending.withLock { value in
            guard !value.closed, value.registeredRooms.contains(room) else { return false }
            let wasEmpty = value.rooms.isEmpty && value.deliveryRooms.isEmpty
            if delivery { value.deliveryRooms.insert(room) }
            else { value.rooms.insert(room) }
            return wasEmpty
        }
        if needsWake { wakes.continuation.yield(()) }
    }

    private func consume() async {
        guard !closed else { return }
        // Transfer only pending work. Holding Pending across awaits would share
        // registeredRooms and copy the whole registration set on the next insert.
        let work = pending.withLock { value in
            let work = (rooms: value.rooms, deliveryRooms: value.deliveryRooms)
            value.rooms = []; value.deliveryRooms = []
            return work
        }
        for room in work.deliveryRooms { if let entry = entries[room] { await entry.owner.signalDelivery() } }
        guard !work.rooms.isEmpty else { return }
        if work.rooms.count == 1, let room = work.rooms.first {
            await consume(room: room)
            return
        }
        // The host owns the snapshot and joins a fixed number of drain tasks.
        // Each room appears once, and an independent room can progress during
        // another room's SQL repair or retry delay.
        let rooms = Array(work.rooms)
        let nextRoomIndex = Mutex(0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(4, rooms.count) {
                group.addTask {
                    while !Task.isCancelled {
                        let index = nextRoomIndex.withLock { next in
                            defer { next += 1 }
                            return next
                        }
                        guard index < rooms.count else { return }
                        await self.consume(room: rooms[index])
                    }
                }
            }
        }
    }

    private func consume(room: RoomID) async {
        guard !closed, !Task.isCancelled, let entry = entries[room] else { return }
        let feed = factsFeed.withLock { $0 }
        do {
            let batch = feed?.take(activation: entry.token)
            let deadline = ContinuousClock.now + .seconds(10)
            let report = try await V2RoomSQLDeadline.withDeadline(deadline) {
                if let batch {
                    let fast = try await entry.owner.consumeCommittedMessages(batch, token: entry.token, deadline: deadline)
                    if !fast.hasMore { return fast }
                }
                return try await entry.owner.drain(token: entry.token, deadline: deadline)
            }
            // A commit that arrived during the await remains in the bounded feed.
            feed?.acknowledge(activation: entry.token, consumedThrough: report.consumedThrough)
            guard !closed, entries[room]?.token == entry.token else { return }
            if pending.withLock({ $0.deliveryRooms.remove(room) != nil }) {
                await entry.owner.signalDelivery()
            }
            if report.hasMore { signal(room: room) }
        } catch is V2RoomSubscriptionSourceError {
            // Sequence/persistence loss closes the Owner; only a new
            // trusted activation may restore this stream.
        } catch is V2RoomSubscriptionRelayError {
        } catch is V2RoomActorStateError {
        } catch V2RoomSubscriptionOwnerError.closed {
        } catch {
            // Retry one coalesced room with its existing cursor. Other rooms
            // can use the remaining drain slots while this room backs off.
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return }
            if !closed, entries[room]?.token == entry.token { signal(room: room) }
        }
    }

    func close(deadline: ContinuousClock.Instant = .now + .seconds(5)) async {
        guard !closed else { return }; closed = true
        pending.withLock { $0.closed = true; $0.rooms.removeAll(); $0.deliveryRooms.removeAll(); $0.registeredRooms.removeAll() }
        wakes.continuation.finish()
        worker?.cancel()
        if let worker { await worker.value }; worker = nil
        // The batch owns one terminal-ACK budget. Restarting a five-second
        // wait for each disconnected room makes shutdown grow with room count.
        // Expiry still invalidates authorization and joins actual owned calls.
        for entry in entries.values { try? await entry.owner.close(deadline: deadline) }
        entries.removeAll()
        let feed = factsFeed.withLock { value in let feed = value; value = nil; return feed }
        feed?.finish()
        if let pump { await pump.close() }; pump = nil
    }
}

/// Read-only subscription commands never reinterpret transient DB admission or
/// transport failure as loss of the room activation. Irrecoverable local
/// authority loss crosses the existing Runtime staleActivation retirement path.
package func v2RoomSubscriptionFailure(for error: any Error) throws -> V2RoomSubscriptionFailure {
    if let value = error as? V2RoomSubscriptionOwnerError {
        switch value {
        case .closed: throw V2RoomActorStateError.activationChanged
        case .unauthorized: return .unauthorized
        case .busy, .overloaded, .catchUpRequired: return .overloaded
        case .invalidInput: return .invalidRequest
        case .stale: return .stale
        case .deadlineExceeded: return .unavailable
        }
    }
    if let value = error as? V2RoomSubscriptionSourceError {
        switch value {
        case .invalidInput: return .invalidRequest
        case .wrongOwner, .roomNotFound, .snapshotRequired, .corruptPersistence:
            throw V2RoomActorStateError.activationChanged
        }
    }
    if error is V2RoomSubscriptionRelayError { throw V2RoomActorStateError.activationChanged }
    if let value = error as? V2RoomActorStateError { throw value }
    if error is V2ActorContractError { return .invalidRequest }
    if let value = error as? V2RoomCallFailure {
        switch value {
        case .notAccepted(.overloaded), .rolledBack(.overloaded): return .overloaded
        case .notAccepted(.staleActivation), .rolledBack(.staleActivation),
             .notAccepted(.authorityLost), .rolledBack(.authorityLost):
            throw V2RoomActorStateError.activationChanged
        default: return .unavailable
        }
    }
    return .unavailable
}
