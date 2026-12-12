import IMServerInfrastructure
import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import Synchronization
import IMActorContracts
import IMActorRuntime
import IMCore

/// 每个配置的物理所有者对应一个值。连接池句柄、额度缓存和批处理器
/// 在多个激活间共享，不按房间分配。
public struct RoomServerOwnerResources: Sendable, SendOperationOwnerMetricsReading {
    let sendDatabase: any Database
    let database: any Database
    /// Restoration uses the physical owner's initialization pool. Business
    /// handlers retain the foreground database and its separate connection budget.
    let activationInitializationDatabase: any Database
    private(set) var writes: PostgresRoomWriteStore
    let mutations: PostgresMessageMutationOperationStore
    let identities: any MembershipIdentitySnapshotValidating
    let invitationSecretIssuer: GroupInviteSecretIssuer
    let invitationIdentities: any GroupInvitationIdentityReading
    let receipts: ActorRoomReceiptExecutor
    let receiptBatcher: HostRoomReceiptBatcher
    let queries: ActorRoomQueryExecutor
    let recovery: HostRoomRecoveryQueryBatcher
    let capacity: CapacityProfile
    let messageLimits: MessageCommandLimits
    let maximumEditBytes: Int
    let databaseWorkAdmission: DatabaseWorkAdmissionController?
    let committedMessageObserver: (any CommittedMessageBatchObserving)?
    public let sendOperationMetrics = SendOperationBatchMetrics()
    /// One fixed-cardinality recorder per physical owner, shared by its room
    /// activations and resource copies; no room or recipient IDs are retained.
    public let profileReadDiagnostics = ProfilePresentationReadDiagnostics()
    let durableSendSchedulingConfiguration: SendOperationSchedulingConfiguration
    fileprivate let durableOwner = RoomDurableOwnerHolder()
    fileprivate let subscriptionHost: RoomSubscriptionHost
    fileprivate let committedFacts: RoomCommittedFactsFeed
    fileprivate var policyAuthorizations: RoomPolicyAuthorizationService?

    /// Bind the required memory policy service before installing the owner factory.
    package func usingPolicyAuthorizations(_ service: RoomPolicyAuthorizationService) throws -> Self {
        guard durableOwner.current == nil else {
            throw ActorContractError.invalidConfiguration("policy authorization factory already bound")
        }
        var copy = self
        copy.policyAuthorizations = service
        copy.writes = writes.usingPolicyAuthorizations(service)
        return copy
    }

    public init(database: any Database, initializationDatabase: any Database,
                sendDatabase: any Database, writes: PostgresRoomWriteStore,
                membershipIdentities: any MembershipIdentitySnapshotValidating,
                invitationIdentities: any GroupInvitationIdentityReading,
                invitationSecretIssuer: GroupInviteSecretIssuer,
                receiptProjectionDelivery: any UserShardProjectionDelivering,
                capacityProfile: CapacityProfile, messageLimits: MessageCommandLimits,
                maximumEditBytes: Int, contentReviewMode: ContentReviewMode,
                queryBatchConfiguration: HostRoomRecoveryQueryBatcher.Configuration,
                receiptBatchConfiguration: RoomReceiptBatchConfiguration = .init(
                    maximumBatchSize: 64, maximumDelay: .milliseconds(2),
                    maximumInFlightBatches: 4, maximumPendingRequests: 256),
                databaseWorkAdmission: DatabaseWorkAdmissionController? = nil,
                committedMessageObserver: (any CommittedMessageBatchObserving)? = nil,
                maximumActiveRooms: Int = 8192,
                maximumRoomSubscriptionBindings: Int = 8192,
                durableSendSchedulingConfiguration: SendOperationSchedulingConfiguration = .init()) throws {
        guard maximumEditBytes > 0, maximumActiveRooms > 0, maximumRoomSubscriptionBindings > 0 else {
            throw ActorContractError.invalidConfiguration("room edit bytes")
        }
        let host = RoomSubscriptionHost(maximumRooms: maximumActiveRooms,
            maximumBindings: maximumRoomSubscriptionBindings)
        let facts = RoomCommittedFactsFeed(downstream: committedMessageObserver,
            notify: { host.signal(room: $0) }, maximumRooms: maximumActiveRooms)
        self.subscriptionHost = host; self.committedFacts = facts
        host.install(feed: facts)
        // Opt in only when writes and database share the physical owner.
        self.durableSendSchedulingConfiguration = durableSendSchedulingConfiguration
        self.database = database
        self.sendDatabase = sendDatabase
        self.activationInitializationDatabase = (initializationDatabase as? EventLoopBalancedDatabase)?
            .usingObservationSource(.lifecycle) ?? initializationDatabase
        self.mutations = .init(database:database,contentReviewMode:contentReviewMode,identities:membershipIdentities,committedMessageObserver:facts)
        self.writes = writes
        self.identities = membershipIdentities
        self.invitationSecretIssuer = invitationSecretIssuer
        self.invitationIdentities = invitationIdentities
        let receipts = ActorRoomReceiptExecutor(database: database, projectionDelivery: receiptProjectionDelivery)
        self.receipts = receipts
        self.receiptBatcher = .init(executor: receipts,
            configuration: receiptBatchConfiguration,
            databaseWorkAdmission: databaseWorkAdmission)
        let queries = ActorRoomQueryExecutor(database: database)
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

    public func recoveryBatchPressureSnapshot() -> RoomRecoveryBatchPressureSnapshot {
        recovery.pressureSnapshot()
    }

    public func shutdownRoomSubscriptionDelivery(deadline: ContinuousClock.Instant = .now + .seconds(5)) async {
        await subscriptionHost.close(deadline: deadline)
    }

    public func shutdownRoomReadQueries() async {
        await recovery.shutdown()
    }

    public func sendOperationOwnerMetricsSnapshot() async -> SendOperationOwnerMetricsSnapshot {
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

private struct RoomDurableOwnerContext: Sendable {
    let store: PostgresMessageSendOperationStore
    let batcher: DurableSendOperationOwnerBatcher
    let directPreparation: RoomSendPreparation
}

/// Value copies for logical shards retain this single physical-owner identity.
/// A factory binds its injected clock exactly once; a second factory cannot
/// silently reuse a store carrying a different clock or preparation witness.
private final class RoomDurableOwnerHolder: Sendable {
    private let context = Mutex<RoomDurableOwnerContext?>(nil)
    var current: RoomDurableOwnerContext? { context.withLock { $0 } }

    func install(_ make: () throws -> RoomDurableOwnerContext) throws {
        try context.withLock {
            guard $0 == nil else {
                throw ActorContractError.invalidConfiguration("durable owner factory already bound")
            }
            $0 = try make()
        }
    }
}

/// Activations share the configured resources without copying the bundle into each room.
private final class RoomServerOwnerResourceReference: Sendable {
    let value: RoomServerOwnerResources
    init(_ value: RoomServerOwnerResources) { self.value = value }
}

/// A delivery generation belongs to the Host/Gateway pair. All shard pumps
/// on this Host share that generation, its room references and its lifecycle.
package struct RoomServerActivationFactories: Sendable {
    package let byShard: [String: RoomServerActivationFactory]
    package let deliverySessions: RoomDeliverySessionHost

    package init(resources: [String: RoomServerOwnerResources], safetyActorUserID: UserID?) throws {
        let sessions = RoomDeliverySessionHost()
        var factories: [String: RoomServerActivationFactory] = [:]
        for (shardID, owner) in resources.sorted(by: { $0.key < $1.key }) {
            factories[shardID] = try RoomServerActivationFactory(shardID: shardID, resources: owner,
                safetyActorUserID: safetyActorUserID, deliverySessions: sessions)
        }
        byShard = factories
        deliverySessions = sessions
    }

    package func configureRoomSubscriptionDelivery(
        sendBatch: @escaping RoomSubscriptionDeliveryPump.SendBatch,
        sendPulse: @escaping RoomDeliverySessionHost.SendPulse,
        hostReady: @escaping @Sendable () async -> Bool,
        invalidations: AsyncStream<Void>, maximumCalls: Int
    ) async throws {
        guard maximumCalls > 0 else { throw ActorContractError.invalidConfiguration("subscription calls") }
        await deliverySessions.configure(send: sendPulse, hostReady: hostReady, invalidations: invalidations)
        let sender = deliverySessions.guardedSender(sendBatch)
        for factory in byShard.values {
            try await factory.owner.value.subscriptionHost.configure(sendBatch: sender, maximumCalls: maximumCalls)
        }
    }

    package func shutdownRoomSubscriptionDelivery() async {
        let deadline = ContinuousClock.now + .seconds(5)
        await deliverySessions.close()
        for factory in byShard.values {
            await factory.owner.value.shutdownRoomSubscriptionDelivery(deadline: deadline)
        }
    }
}

/// Server 持有具体的领域处理器；Runtime 负责调度与生命周期，
/// Cluster 负责认证与传输。后两者都不导入 Server。
public struct RoomServerActivationFactory: Sendable {
    package let shardID: String
    fileprivate let owner: RoomServerOwnerResourceReference
    package var database: any Database { owner.value.database }
    package let deliverySessions: RoomDeliverySessionHost
    private let safetyActorUserID: UserID?
    private let now: @Sendable () -> Date

    public init(shardID: String, resources: RoomServerOwnerResources, safetyActorUserID: UserID?,
                deliverySessions: RoomDeliverySessionHost = .init(),
                now: @escaping @Sendable () -> Date = Date.init) throws {
        _ = try RoomDataOwner(shardID: shardID, epoch: 0)
        guard let policies = resources.policyAuthorizations else {
            throw ActorContractError.invalidConfiguration("room policy authorization required")
        }
        try resources.durableOwner.install {
            let limit = resources.durableSendSchedulingConfiguration.maximumPendingRequests
                .multipliedReportingOverflow(by: resources.messageLimits.maxUTF8Bytes)
            guard !limit.overflow, limit.partialValue > 0 else {
                throw ActorContractError.invalidConfiguration("durable owner pending bytes")
            }
            let store = PostgresMessageSendOperationStore(database: resources.sendDatabase,
                writes: resources.writes, clock: now,
                committedMessageObserver: resources.committedMessageObserver,
                sendOperationMetrics: resources.sendOperationMetrics,
                initializationDatabase: resources.activationInitializationDatabase)
            let batcher = try DurableSendOperationOwnerBatcher(store: store,
                capacityProfile: resources.capacity, now: now,
                configuration: resources.durableSendSchedulingConfiguration,
                maximumRetainedBytes: limit.partialValue)
            let directPreparation: RoomSendPreparation = { commands, token, deadline in
                try await policies.prepareOwnerBatches(store: store,
                    requests: [.init(commands: commands, token: token, deadline: deadline)],
                    now: now)[0].get()
            }
            return .init(store: store, batcher: batcher, directPreparation: directPreparation)
        }
        self.deliverySessions = deliverySessions
        self.owner = RoomServerOwnerResourceReference(resources)
        self.shardID = shardID
        self.safetyActorUserID = safetyActorUserID
        self.now = now
    }

    public func runtimeFactory() -> RoomActivationFactory<RoomRequest, RoomResponse> {
        .init(recoveryBatch: { items in
            guard let first = items.first, first.token.owner.shardID == shardID,
                  items.allSatisfy({ $0.token.owner == first.token.owner && $0.query.kind == .state }) else {
                return .rolledBack(.invalidRequest)
            }
            let resources = owner.value
            let deadline = items.map(\.deadline).min()!
            let turns = items.map {
                GrantedRoomReadTurn(token: $0.token, actorUserID: $0.query.actorUserID,
                    batchDeadline: deadline, callDeadline: $0.deadline)
            }
            do {
                let values = try await RoomSQLContinuationObservation.$metrics.withValue(resources.sendOperationMetrics) {
                    try await resources.recovery.states(turns)
                }
                let outputs = items.map { item -> RoomRecoveryBatchCallOutcome in
                    let key = RoomStateReadKey(roomID: item.query.roomID, viewerUserID: item.query.actorUserID)
                    guard let result = values[key] else {
                        return .init(token: item.token, query: item.query, outcome: .failure(.outcomeUnknown))
                    }
                    switch result {
                    case .success(let value):
                        return .init(token: item.token, query: item.query,
                            outcome: .result(.recovery(.state(.init(value)))))
                    case .failure(let error):
                        let classified: RoomTransactionCompletion<Void> = roomDomainCompletion(error)
                        let failure: RoomCallFailure
                        switch classified {
                        case .rolledBack(let reason): failure = .rolledBack(reason)
                        default: failure = .outcomeUnknown
                        }
                        return .init(token: item.token, query: item.query, outcome: .failure(failure))
                    }
                }
                return .committed(outputs)
            } catch { return roomDomainCompletion(error) }
        }, pureRoomLogPull: { token, request, deadline in
            guard case .roomLog(.pull(let query)) = request,
                  query.roomID == token.roomID, token.owner.shardID == shardID else {
                return .rolledBack(.invalidRequest)
            }
            let resources = owner.value
            do {
                return try await RoomSQLDeadline.withDeadline(deadline) {
                    try await RoomSQLContinuationObservation.$metrics.withValue(resources.sendOperationMetrics) {
                        do {
                            return .committed(.roomLog(try await resources.recovery.pull(.init(
                                token: token, query: query, callDeadline: deadline))))
                        } catch let error as GroupEventLogError {
                            return .committed(.roomLog(.failure(.init(error))))
                        }
                    }
                }
            } catch { return roomDomainCompletion(error) }
        }) { token in
            let reference = token.owner.shardID == shardID ? owner : nil
            let instance = RoomServerActivation(token: token, resources: reference,
                safetyActorUserID: safetyActorUserID, now: now, deliverySessions: deliverySessions)
            let recorder = reference?.value.sendOperationMetrics
            return .init(restore: { context in
                try await RoomSQLContinuationObservation.$metrics.withValue(recorder) {
                    try await instance.restore(context: context)
                }
            }, execute: { turn in
                await RoomSQLContinuationObservation.$metrics.withValue(recorder) {
                    await instance.execute(turn)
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
private actor RoomServerActivation {
    private let token: RoomActivationToken
    private let ownerResources: RoomServerOwnerResourceReference?
    private let safetyActorUserID: UserID?
    private let now: @Sendable () -> Date
    private let deliverySessions: RoomDeliverySessionHost
    private var sessionGateways: Set<GatewayRealtimeIdentity> = []
    private var subscriptionOwner: RoomSubscriptionOwner?
    private var restoringSubscription = false
    private var subscriptionRestoreWaiters: [CheckedContinuation<Void, Never>] = []
    private var lifetime: RoomActivationLifetime?
    private var handlers: Handlers?
    private var closed = false

    init(token: RoomActivationToken, resources: RoomServerOwnerResourceReference?,
         safetyActorUserID: UserID?, now: @escaping @Sendable () -> Date, deliverySessions: RoomDeliverySessionHost) {
        self.token = token
        self.deliverySessions = deliverySessions
        self.ownerResources = resources
        self.safetyActorUserID = safetyActorUserID
        self.now = now
    }

    func restore(context: RoomActivationRestorationContext) async throws {
        guard context.token == token else { throw RoomCallFailure.notAccepted(.staleActivation) }
        try await context.validate()
        let deadline = context.deadline
        guard !closed, handlers == nil, let resources = ownerResources?.value else {
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        guard ContinuousClock.now < deadline else { throw RoomCallFailure.notAccepted(.deadlineExceeded) }
        self.lifetime = context.lifetime
        let created = try Handlers(token: token, lifetime: context.lifetime, resources: resources, now: now)
        let token = self.token
        let initialization = try await RoomSQLDeadline.withDeadline(deadline) {
            return try await restoreRoomSendInitialization(database: resources.activationInitializationDatabase,
                token: token)
        }
        guard !closed, ContinuousClock.now < deadline else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        try await context.validate()
        try await resources.policyAuthorizations?.installRoomInitialization(initialization)
        await resources.durableOwner.current?.store.installSendInitialization(initialization)
        guard !closed, ContinuousClock.now < deadline else {
            await resources.durableOwner.current?.store.invalidateSendState(token: token)
            await resources.policyAuthorizations?.retire(token: token)
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        do { try await context.validate() }
        catch {
            await resources.durableOwner.current?.store.invalidateSendState(token: token)
            await resources.policyAuthorizations?.retire(token: token)
            throw error
        }
        handlers = created
    }

    func execute(_ turn: RoomTurn<RoomRequest>) async -> RoomTransactionCompletion<[RoomResponse]> {
        SendPathTrace.current?.mark("turn_executor_enter")
        defer { SendPathTrace.current?.mark("turn_executor_return") }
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
        let isOperationSendTurn = turn.items.allSatisfy({
            if case .messaging(.sendOperation(_)) = $0.request { return true }; return false
        })
        guard turn.items.count == 1 || isProfileTurn || isOperationSendTurn else {
            return .rolledBack(.invalidRequest)
        }
        guard turn.items.allSatisfy({ ContinuousClock.now < $0.deadline }) else {
            return .rolledBack(.deadlineExceeded)
        }
        let callDeadline = turn.items.map(\.deadline).min()!
        let operationStartedAt: ContinuousClock.Instant? = isOperationSendTurn ? .now : nil
        var operationOutcome: SendOperationBatchMetrics.Outcome = .outcomeUnknown
        if isOperationSendTurn {
            resources.sendOperationMetrics.recordCompletedStage(.roomQueueWait, duration: turn.context.queueWaitDuration)
            resources.sendOperationMetrics.begin(commandCount: turn.items.count)
        }
        defer {
            if let operationStartedAt {
                resources.sendOperationMetrics.finish(commandCount: turn.items.count,
                    outcome: operationOutcome, duration: operationStartedAt.duration(to: .now))
            }
        }
        do {
            let completion: RoomTransactionCompletion<[RoomResponse]> = try await RoomSQLDeadline.withDeadline(callDeadline) {
                if isProfileTurn {
                    resources.profileReadDiagnostics.recordDuration(.roomOwnerQueue, duration: turn.context.queueWaitDuration)
                    let groups = turn.items.map { item -> [ActorProfileVisibilityBatchWire] in
                        switch item.request {
                        case .mediaAuthorization(.profileVisibilityBatch(let request)): [request]
                        case .mediaAuthorization(.profileVisibilityCohort(let request)): request.requests
                        default: []
                        }
                    }
                    let requests = groups.flatMap { $0 }
                    let results = try await resources.profileReadDiagnostics.measure(.roomOwnerRead) {
                        try await withAdmittedRoomDatabaseWork(resources.databaseWorkAdmission,
                            workClass: .interactiveRead, callerDeadline: callDeadline) {
                            try await resources.profileReadDiagnostics.measure(.roomOwnerExecution) {
                                try await handlers.media.executeProfileVisibilityBatch(requests)
                            }
                        }
                    }
                    guard results.count == requests.count else { return .outcomeUnknown }
                    var offset = 0
                    var responses: [RoomResponse] = []
                    for (item, group) in zip(turn.items, groups) {
                        let values = results[offset..<(offset + group.count)]
                        offset += group.count
                        if case .mediaAuthorization(.profileVisibilityCohort) = item.request {
                            let snapshots = values.compactMap { result -> ActorProfileVisibilityBatchSnapshotWire? in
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
                if isOperationSendTurn {
                    let commands = turn.items.compactMap { item -> MessageSendOperationCommand? in
                        if case .messaging(.sendOperation(let command)) = item.request { return command }
                        return nil
                    }
                    guard commands.count == turn.items.count else { return .rolledBack(.invalidRequest) }
                    // Preparation uses read/control connections. The ready room turn
                    // then waits only at the physical write-connection dispatcher.
                    let results = try await executePreparedRoomSendOperationBatch {
                        SendPathTrace.current?.mark("turn_prepare_closure_enter")
                        return try await handlers.messages.prepareSendOperationBatch(commands, deadline: callDeadline)
                    }
                    guard results.count == turn.items.count else { return .outcomeUnknown }
                    // Durable acceptance publishes exact-token facts itself.
                    // A second generic wake could arrive after their take and
                    // accidentally turn every normal body back into a SQL read.
                    return .committed(results.map(RoomResponse.messaging))
                }
                // Only mutations invalidate room-side acceptance state. Read,
                // receipt and subscription progress must retain the warm state.
                switch turn.items[0].request {
                case .administration, .maintenance, .forward, .messaging:
                    await resources.durableOwner.current?.store.invalidateSendState(token: token)
                default: break
                }
                let item = turn.items[0]
                let executeCommand: @Sendable (RoomPermissionCommit?) async throws -> RoomResponse = { permissionCommit in
                    if let workClass = item.request.hostDatabaseWorkClass {
                        return try await withAdmittedRoomDatabaseWork(resources.databaseWorkAdmission,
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
                let response: RoomResponse
                if let receiveReset = item.request.permissionMutationReceiveReset, let subscriptionOwner {
                    guard let lifetime else { return .outcomeUnknown }
                    do {
                        response = try await subscriptionOwner.withPermissionMutation(token: token, deadline: item.deadline) { users, version in
                            let commit = try RoomPermissionCommit(database: resources.database, token: self.token,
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
            if case .committed = completion { operationOutcome = .committed }
            if case .rolledBack = completion { operationOutcome = .rolledBack }
            return completion
        } catch {
            let completion: RoomTransactionCompletion<[RoomResponse]> = roomDomainCompletion(error)
            if case .rolledBack = completion { operationOutcome = .rolledBack }
            return completion
        }
    }

    private func dispatch(_ request: RoomRequest, handlers: Handlers,
                          resources: RoomServerOwnerResources,
                          batchDeadline: ContinuousClock.Instant,
                          callDeadline: ContinuousClock.Instant, activationValidUntil: ContinuousClock.Instant?,
                          permissionCommit: RoomPermissionCommit? = nil) async throws -> RoomResponse {
        switch request {
        case .roomSubscription(let command):
            try command.validate()
            guard command.roomID == token.roomID else { return .roomSubscription(.failure(.invalidRequest)) }
            var unavailableStage = RoomSubscriptionOwnerFailureMetrics.Reason.restoreUnavailable
            do {
                guard let activationValidUntil, activationValidUntil > .now else {
                    throw RoomCallFailure.notAccepted(.authorityLost)
                }
                let owner = try await subscriptions(resources: resources, deadline: callDeadline)
                switch command {
                case .subscribe(let value):
                    unavailableStage = .retainDeliverySessionUnavailable
                    let session = try await deliverySessions.retain(activation: token, gateway: value.gatewayDescriptor)
                    sessionGateways.insert(value.gatewayDescriptor.identity)
                    unavailableStage = .subscribeUnavailable
                    let grant: RoomSubscriptionOwner.Grant
                    do { grant = try await owner.subscribe(gateway: value.gatewayDescriptor.identity, userID: value.actorUserID, token: token, deadline: callDeadline) }
                    catch { await releaseUnreferencedSession(value.gatewayDescriptor.identity); throw error }
                    return .roomSubscription(.granted(.init(fence: grant.fence, memberRevision: grant.memberRevision, userBaselineSequence: grant.baselineSequence, deliverySession: session)))
                case .reset(let value):
                    unavailableStage = .retainDeliverySessionUnavailable
                    let session = try await deliverySessions.retain(activation: token, gateway: value.gatewayDescriptor,
                        replacing: value.replacingDeliverySession)
                    sessionGateways.insert(value.gatewayDescriptor.identity)
                    unavailableStage = .resetUnavailable
                    let grant: RoomSubscriptionOwner.Grant
                    do { grant = try await owner.resetGrant(gateway: value.gatewayDescriptor.identity, userID: value.actorUserID, expectedFence: value.expectedFence, token: token, deadline: callDeadline) }
                    catch { await releaseUnreferencedSession(value.gatewayDescriptor.identity); throw error }
                    return .roomSubscription(.granted(.init(fence: grant.fence, memberRevision: grant.memberRevision, userBaselineSequence: grant.baselineSequence, deliverySession: session)))
                case .activate(let value):
                    guard let pump = await resources.subscriptionHost.currentPump() else { return .roomSubscription(.failure(.unavailable)) }
                    let bound = try await owner.activate(to: pump, descriptor: value.gatewayDescriptor, userID: value.actorUserID, fence: value.fence, token: token, deadline: callDeadline)
                    if !bound { RoomSubscriptionOwnerFailureMetrics.shared.record(.pumpBindRefused) }
                    return .roomSubscription(bound ? .activated : .failure(.overloaded))
                case .unsubscribe(let value):
                    try await owner.unsubscribe(gateway: value.gatewayDescriptor.identity, userID: value.actorUserID, memberRevision: value.memberRevision, expectedFence: value.expectedFence, token: token, deadline: callDeadline)
                    return .roomSubscription(.unsubscribed)
                }
            } catch {
                if let ownerError = error as? RoomSubscriptionOwnerError {
                    switch ownerError {
                    case .busy: RoomSubscriptionOwnerFailureMetrics.shared.record(.busy)
                    case .catchUpRequired: RoomSubscriptionOwnerFailureMetrics.shared.record(.catchUpRequired)
                    case .overloaded: RoomSubscriptionOwnerFailureMetrics.shared.record(.overloaded)
                    default: break
                    }
                }

                let failure = try roomSubscriptionFailure(for: error)
                if failure == .unavailable {
                    switch command {
                    case .subscribe, .reset: RoomSubscriptionOwnerFailureMetrics.shared.record(unavailableStage)
                    case .activate, .unsubscribe: break
                    }
                }
                return .roomSubscription(.failure(failure))
            }
        case .forward(let command):
            do { return .forward(try await handlers.forwarding.execute(command)) }
            catch ForwardExportError.ownerChanged, ForwardInboxError.ownerChanged {
                throw RoomActorStateError.activationChanged
            } catch {
                if let failure = ActorForwardFailureWire(domainError: error) { return .forward(.failure(failure)) }
                throw error
            }
        case .mediaAuthorization(let query):
            do { return .mediaAuthorization(try await handlers.media.execute(query)) }
            catch MediaStoreError.downloadNotAuthorized { return .mediaAuthorization(.notVisible) }
        case .maintenance(let command):
            return .maintenance(try await handlers.maintenance.execute(command, token: token))
        case .messaging(let command):
            return .messaging(try await handlers.messages.execute(command))
        case .administration(let command):
            do {
                let administration: any RoomAdministrationExecuting
                if let permissionCommit {
                    administration = try RoomAdministrationDomainExecutor(database: resources.database,
                        invitationSecretIssuer: resources.invitationSecretIssuer, invitationIdentities: resources.invitationIdentities,
                        token: token, capacityProfile: resources.capacity, membershipIdentities: resources.identities,
                        permissionCommit: permissionCommit, now: now)
                } else { administration = handlers.administration }
                if case .trustedSafety(let value) = command {
                    guard let safetyActorUserID else { throw RoomCallFailure.notAccepted(.invalidRequest) }
                    return .administration(try await administration.executeTrustedSafety(value,
                        authority: .init(safetyActorUserID: safetyActorUserID)))
                }
                return .administration(try await administration.executeUser(command))
            } catch {
                if let failure = ActorAdministrationFailureWire(domainError: error) {
                    return .administration(.failure(failure))
                }
                throw error
            }
        case .administrationQuery(let query):
            do { return .administration(try await handlers.administration.execute(query)) }
            catch {
                if let failure = ActorAdministrationFailureWire(domainError: error) {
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
            catch let failure as GroupEventLogError { return .roomLog(.failure(.init(failure))) }
        case .directory(let query):
            return .directory(try await handlers.queries.directory(query))
        case .recovery(let query):
            let granted = GrantedRoomReadTurn(token: token, actorUserID: query.actorUserID,
                batchDeadline: batchDeadline, callDeadline: callDeadline)
            switch query.kind {
            case .state: return .recovery(.state(.init(try await resources.recovery.state(granted))))
            case .latestVisible: return .recovery(.latestVisible(.init(try await resources.recovery.latestVisible(granted))))
            }
        case .specialAccountAudit(let command):
            return .specialAccountAudit(try await handlers.audit.execute(command))
        case .invitationQuery(let query):
            do { return .invitation(try await handlers.invitations.execute(query)) }
            catch let failure as GroupInvitationServiceError { return .invitation(.failure(.init(domain: failure))) }
            catch let failure as GroupInvitationValidationError { return .invitation(.failure(.init(validationError: failure))) }
        }
    }

    private func subscriptions(resources: RoomServerOwnerResources, deadline: ContinuousClock.Instant) async throws -> RoomSubscriptionOwner {
        if let subscriptionOwner { return subscriptionOwner }
        guard !closed, !restoringSubscription else { throw RoomSubscriptionOwnerError.busy }
        guard await resources.subscriptionHost.currentPump() != nil else { throw RoomSubscriptionOwnerError.closed }
        restoringSubscription = true; defer {
            restoringSubscription = false
            let waiters = subscriptionRestoreWaiters; subscriptionRestoreWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        guard let lifetime else { throw RoomCallFailure.notAccepted(.notReady) }
        let source = try PostgresRoomSubscriptionSource(database: resources.database, activation: token, lifetime: lifetime, databaseWorkAdmission: resources.databaseWorkAdmission)
        let host = resources.subscriptionHost
        let roomID = token.roomID
        let sessions = deliverySessions
        let created = try await RoomSubscriptionOwner.restore(source: source, roomID: token.roomID, owner: token.owner,
            activation: token, deadline: deadline, trackedUserIDs: [],
            observeAuthorization: { progress, gateway in
                sessions.observeAuthorization(progress, gateway: gateway)
                if progress.isUnreferenced { host.signal(gateway: .init(roomID: roomID, gateway: gateway)) }
            },
            notifyRetired: { [weak self] gateway in await self?.releaseUnreferencedSession(gateway) },
            notifyChanged: { host.signal(gateway: .init(roomID: roomID, gateway: $0)) })
        guard !closed else { try await created.close(); throw RoomSubscriptionOwnerError.closed }
        try await host.register(created, token: token, lifetime: lifetime)
        subscriptionOwner = created
        return created
    }

    private func releaseUnreferencedSession(_ gateway: GatewayRealtimeIdentity) async {
        // A reentrant subscribe may have installed a new attachment while an
        // old pump call was settling. Its live reference must remain retained.
        if let subscriptionOwner, await subscriptionOwner.hasGateway(gateway) { return }
        guard sessionGateways.remove(gateway) != nil else { return }
        await deliverySessions.release(activation: token, gateway: gateway)
    }

    func invalidate(_ reservation: RoomReservation) async {
        guard reservation.token == token, !closed else { return }
        await ownerResources?.value.writes.invalidateActorHints(token: token)
        await ownerResources?.value.durableOwner.current?.store.invalidateSendState(token: token)
    }

    func close() async {
        guard !closed else { return }
        closed = true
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
        let messages: any RoomMessagingExecuting
        let administration: any RoomAdministrationExecuting
        let audit: RoomSpecialAccountAuditExecutor
        let invitations: RoomInvitationDomainExecutor
        let maintenance: ActorRoomMaintenanceExecutor
        let forwarding: RoomForwardDomainExecutor
        let media: any RoomMediaAuthorizationExecuting
        let queries: any RoomQueryExecuting
        let receipts: any RoomReceiptQueryExecuting

        init(token: RoomActivationToken, lifetime: RoomActivationLifetime, resources: RoomServerOwnerResources,
             now: @escaping @Sendable () -> Date) throws {
            forwarding = try .init(database: resources.database, token: token, write: resources.writes,
                capacityProfile: resources.capacity, limits: resources.messageLimits, now: now)
            media = try RoomMediaAuthorizationDomainExecutor(database: resources.database, token: token, lifetime: lifetime)
            queries = BoundRoomQueries(token: token, executor: resources.queries)
            receipts = BoundRoomReceiptQueries(token: token, executor: resources.receipts)
            maintenance = .init(database: resources.database, now: now)
            guard let durable = resources.durableOwner.current else {
                throw RoomCallFailure.notAccepted(.notReady)
            }
            messages = try RoomMessagingExecutor(token: token,
                capacityProfile: resources.capacity, limits: resources.messageLimits,
                maximumEditBytes: resources.maximumEditBytes, now: now,
                mutations: resources.mutations, sendOperations: durable.store,
                sendOperationOwnerBatcher: durable.batcher,
                directSendPreparation: durable.directPreparation)
            administration = try RoomAdministrationDomainExecutor(database: resources.database, invitationSecretIssuer: resources.invitationSecretIssuer, invitationIdentities: resources.invitationIdentities, token: token,
                capacityProfile: resources.capacity, membershipIdentities: resources.identities, now: now)
            audit = try .init(token: token, store: .init(database: resources.database), now: now)
            invitations = try .init(database: resources.database, token: token,
                identities: resources.invitationIdentities, capacityProfile: resources.capacity, now: now)
        }
    }
}

private extension RoomRequest {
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
    var hostDatabaseWorkClass: DatabaseWorkClass? {
        switch self {
        case .receipt, .recovery, .roomSubscription: return nil
        case .administrationQuery, .receiptQuery, .roomLog, .directory,
             .invitationQuery, .mediaAuthorization: return .interactiveRead
        case .forward, .maintenance, .messaging, .administration,
             .specialAccountAudit: return .foregroundWrite
        }
    }
}

extension RoomMessagingExecutor: RoomMessagingExecuting {}
extension RoomAdministrationDomainExecutor: RoomAdministrationExecuting {}
extension RoomMediaAuthorizationDomainExecutor: RoomMediaAuthorizationExecuting {}

private struct BoundRoomQueries: RoomQueryExecuting {
    let token: RoomActivationToken
    let executor: ActorRoomQueryExecutor

    func log(_ query: RoomLogQuery) async throws -> RoomLogQueryResult {
        try await executor.log(query, token: token)
    }

    func directory(_ query: RoomDirectoryQuery) async throws -> RoomDirectoryResult {
        try await executor.directory(query, token: token)
    }
}

private struct BoundRoomReceiptQueries: RoomReceiptQueryExecuting {
    let token: RoomActivationToken
    let executor: ActorRoomReceiptExecutor

    func query(_ query: RoomReceiptQuery) async throws -> RoomReceiptResult {
        try await executor.query(query, token: token)
    }
}

/// One bounded drain worker and transport pump per physical owner. Commit
/// notifications coalesce synchronously; transactions never await network work.
package actor RoomSubscriptionHost {
    private struct Entry: Sendable { let token: RoomActivationToken; let owner: RoomSubscriptionOwner }
    private struct Pending: Sendable {
        var registeredRooms: Set<RoomID> = []
        var rooms: Set<RoomID> = []
        var deliveryRooms: Set<RoomID> = []
        var closed = false
    }
    private nonisolated let pending = Mutex(Pending())
    private nonisolated let factsFeed = Mutex<RoomCommittedFactsFeed?>(nil)
    private nonisolated let wakes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var entries: [RoomID: Entry] = [:]
    private var pump: RoomSubscriptionDeliveryPump?
    private var worker: Task<Void, Never>?
    private var closed = false
    private let maximumRooms: Int
    private let maximumBindings: Int

    nonisolated func install(feed: RoomCommittedFactsFeed) {
        factsFeed.withLock { precondition($0 == nil); $0 = feed }
    }

    package init(maximumRooms: Int = 8192, maximumBindings: Int = 8192) {
        precondition(maximumRooms > 0 && maximumBindings > 0)
        self.maximumRooms = maximumRooms; self.maximumBindings = maximumBindings
    }

    func configure(sendBatch: @escaping RoomSubscriptionDeliveryPump.SendBatch, maximumCalls: Int) async throws {
        guard !closed, pump == nil else { throw RoomSubscriptionOwnerError.invalidInput }
        let created = RoomSubscriptionDeliveryPump(maximumEntries: maximumBindings,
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
    func currentPump() -> RoomSubscriptionDeliveryPump? { closed ? nil : pump }
    func register(_ owner: RoomSubscriptionOwner, token: RoomActivationToken, lifetime: RoomActivationLifetime) async throws {
        guard lifetime.token == token else { throw RoomCallFailure.notAccepted(.staleActivation) }
        guard !closed, pump != nil, entries[token.roomID] == nil, entries.count < maximumRooms else {
            throw RoomSubscriptionOwnerError.overloaded
        }
        entries[token.roomID] = .init(token: token, owner: owner)
        pending.withLock { $0.registeredRooms.insert(token.roomID) }
        if let feed = factsFeed.withLock({ $0 }), !feed.register(activation: token) {
            entries.removeValue(forKey: token.roomID)
            pending.withLock { $0.registeredRooms.remove(token.roomID) }
            throw RoomSubscriptionOwnerError.overloaded
        }
    }
    func unregister(token: RoomActivationToken) {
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

    nonisolated func signal(gateway: RoomSubscriptionDeliveryPump.Key) {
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
            let messagePump = pump
            let deadline = ContinuousClock.now + .seconds(10)
            let report = try await RoomSQLDeadline.withDeadline(deadline) {
                if let batch {
                    let fast = try await entry.owner.consumeCommittedMessages(batch, token: entry.token, deadline: deadline, messagePump: messagePump)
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
        } catch is RoomSubscriptionSourceError {
            // Sequence/persistence loss closes the Owner; only a new
            // trusted activation may restore this stream.
        } catch is RoomSubscriptionRelayError {
        } catch is RoomActorStateError {
        } catch RoomSubscriptionOwnerError.closed {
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
package func roomSubscriptionFailure(for error: any Error) throws -> RoomSubscriptionFailure {
    if let value = error as? RoomSubscriptionOwnerError {
        switch value {
        case .closed: throw RoomActorStateError.activationChanged
        case .unauthorized: return .unauthorized
        case .busy, .overloaded, .catchUpRequired: return .overloaded
        case .invalidInput: return .invalidRequest
        case .stale: return .stale
        case .deadlineExceeded: return .unavailable
        }
    }
    if let value = error as? RoomSubscriptionSourceError {
        switch value {
        case .invalidInput: return .invalidRequest
        case .wrongOwner, .roomNotFound, .snapshotRequired, .corruptPersistence:
            throw RoomActorStateError.activationChanged
        }
    }
    if error is RoomSubscriptionRelayError { throw RoomActorStateError.activationChanged }
    if let value = error as? RoomActorStateError { throw value }
    if error is ActorContractError { return .invalidRequest }
    if let value = error as? RoomCallFailure {
        switch value {
        case .notAccepted(.overloaded), .rolledBack(.overloaded): return .overloaded
        case .notAccepted(.staleActivation), .rolledBack(.staleActivation),
             .notAccepted(.authorityLost), .rolledBack(.authorityLost):
            throw RoomActorStateError.activationChanged
        default: return .unavailable
        }
    }
    return .unavailable
}
