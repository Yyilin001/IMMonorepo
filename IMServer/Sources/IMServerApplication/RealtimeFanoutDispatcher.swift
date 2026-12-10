import Foundation
import IMCore
import IMActorContracts
import IMServerContracts

/// Publication has independent durable/transient gates. The shard's delivery
/// gate is another object; a two-hop publish never waits for its own permits.
public actor RealtimeFanoutDispatcher {
    public enum Failure: Error { case closed, locationUnknown }
    private let transport: any RealtimeShardTransport
    private let metrics: ActorRealtimeMetrics?
    private var durable = 0
    private var transient = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var closed = false
    public init(transport: any RealtimeShardTransport, metrics: ActorRealtimeMetrics? = nil) {
        self.transport = transport; self.metrics = metrics
    }
    public func publish(topic: RealtimeTopic, payload: RealtimePayload) async throws {
        guard !closed else { throw Failure.closed }
        let persistent = topic.kind == .roomEvents || topic.kind == .userSync
        guard persistent ? durable < 8 : transient < 4 else { throw RealtimePublicationBackpressure.globalRPCs }
        if persistent { durable += 1 } else { transient += 1 }
        defer {
            if persistent { durable -= 1 } else { transient -= 1 }
            if durable + transient == 0 { let old = drainWaiters; drainWaiters.removeAll(); for waiter in old { waiter.resume() } }
        }
        let route = try await transport.resolve(partitionID: RealtimeTopicKey(topic).partitionID())
        try await send(topic: topic, payload: payload, route: route)
    }
    private func send(topic: RealtimeTopic, payload: RealtimePayload, route: RealtimeShardDescriptor) async throws {
        let reply: RealtimeShardPublishReply
        do { reply = try await transport.publish(route, request: .init(token: route.token, topic: topic, payload: payload)) }
        catch let error as RealtimeLocalAdmissionBackpressure {
            switch error {
            case .globalRPCs: throw RealtimePublicationBackpressure.globalRPCs
            case .peerRPCs: throw RealtimePublicationBackpressure.peerRPCs
            }
        }
        switch reply {
        case .noSubscribers: return
        case .accepted: metrics?.rpc(.accepted)
        case .acceptedAsWatermark: metrics?.rpc(.acceptedAsWatermark)
        case .overloaded: throw RealtimePublicationBackpressure.receiverQueue
        case .retiredEpoch, .retiredIncarnation: await transport.invalidate(route); throw Failure.locationUnknown
        case .notInstalled: throw Failure.locationUnknown
        }
    }
    public func shutdown() async {
        closed = true
        if durable + transient > 0 { await withCheckedContinuation { drainWaiters.append($0) } }
    }
}

/// Business-to-wire conversion preserves commit-time audiences and both member
/// fences; no subscriber list is ever used to invent content authorization.
public extension RealtimeRoomEvent {
    init(_ event: DirectRoomLiveEvent) {
        self.init(roomID: event.roomID, highWatermark: event.highWatermark, sourceEventID: event.sourceEventID,
            roomSequence: event.roomSequence, projectionKind: event.projectionKind, payload: event.payload,
            recipientUserIDs: event.recipientUserIDs, groupMembershipRevision: event.groupMembershipRevision,
            acceptedMembershipRevision: event.acceptedMembershipRevision, excludedConnectionID: event.excludedConnectionID)
    }
    var localEvent: DirectRoomLiveEvent {
        .init(roomID: roomID, highWatermark: highWatermark, sourceEventID: sourceEventID,
            roomSequence: roomSequence, projectionKind: projectionKind, payload: payload,
            recipientUserIDs: recipientUserIDs, groupMembershipRevision: groupMembershipRevision,
            acceptedMembershipRevision: acceptedMembershipRevision, excludedConnectionID: excludedConnectionID)
    }
}

public protocol LifecycleTypingPublishing: Sendable {
    func publishTyping(_ state: TypingState, sourceConnectionID: UUID) async
}

public struct ActorRealtimePublisher: LiveActivityInterestManaging, LiveActivityPublishing, LifecycleTypingPublishing, UserSyncWakePublishing, Sendable {
    public typealias TopicResolver = @Sendable (RealtimeTopicKind, String) async throws -> RealtimeTopic
    private let interests: RealtimeInterestCoordinator
    private let fanout: RealtimeFanoutDispatcher
    private let topic: TopicResolver
    private let sourceID: UUID
    private let typingSequence: RealtimeSequence
    public init(interests: RealtimeInterestCoordinator, fanout: RealtimeFanoutDispatcher,
                topic: @escaping TopicResolver) {
        self.interests = interests; self.fanout = fanout; self.topic = topic
        self.sourceID = UUID(); self.typingSequence = RealtimeSequence()
    }
    public func activatePresence(targetUserID: UserID) async throws {
        try await interests.activate(topic(.userPresence, targetUserID.rawValue))
    }
    public func deactivatePresence(targetUserID: UserID) async {
        if let topic = try? await topic(.userPresence, targetUserID.rawValue) { await interests.deactivate(topic) }
    }
    public func activateTyping(roomID: RoomID) async throws {
        try await interests.activate(topic(.roomTyping, roomID.rawValue))
    }
    public func deactivateTyping(roomID: RoomID) async {
        if let topic = try? await topic(.roomTyping, roomID.rawValue) { await interests.deactivate(topic) }
    }
    public func activateUser(userID: UserID) async throws { try await interests.activate(topic(.userSync, userID.rawValue)) }
    public func deactivateUser(userID: UserID) async { if let topic = try? await topic(.userSync, userID.rawValue) { await interests.deactivate(topic) } }
    public func publish(_ wake: UserSyncWake) async throws {
        let user = try UserID(wake.userID)
        try await fanout.publish(topic: topic(.userSync, user.rawValue), payload: .userSync(userID: user, highWatermark: wake.highWatermark))
    }
    public func publishPresence(targetUserID: UserID, isOnline: Bool, expiresAt: Date) async {
        try? await fanout.publish(topic: topic(.userPresence, targetUserID.rawValue), payload: .presence(userID: targetUserID))
    }
    public func publishTyping(_ state: TypingState) async { await publishTyping(state, sourceConnectionID: sourceID) }
    public func publishTyping(_ state: TypingState, sourceConnectionID: UUID) async {
        let now = Date()
        guard !state.isTyping || state.expiresAt > now else { return }
        let validUntil = state.isTyping ? state.expiresAt : now.addingTimeInterval(6)
        let sequence = await typingSequence.next()
        try? await fanout.publish(topic: topic(.roomTyping, state.roomID.rawValue), payload: .typing(roomID: state.roomID,
            userID: state.userID, isTyping: state.isTyping, expiresAt: validUntil, sourceConnectionID: sourceConnectionID, sequence: sequence))
    }
}
private actor RealtimeSequence {
    var value: UInt64 = 0
    func next() -> UInt64 { value += 1; return value }
}

/// Caller-only cluster wake publisher for stateless HTTP/edge nodes (such as IMAccountServerApp)
/// that commit personal `user_sync_log` mutations without hosting client TCP subscriptions.
public struct ClusterUserSyncWakePublisher: UserSyncWakePublishing, Sendable {
    private let fanout: RealtimeFanoutDispatcher
    private let topic: ActorRealtimePublisher.TopicResolver
    public init(fanout: RealtimeFanoutDispatcher, topic: @escaping ActorRealtimePublisher.TopicResolver) {
        self.fanout = fanout
        self.topic = topic
    }
    public func publish(_ wake: UserSyncWake) async throws {
        let user = try UserID(wake.userID)
        try await fanout.publish(
            topic: topic(.userSync, user.rawValue),
            payload: .userSync(userID: user, highWatermark: wake.highWatermark)
        )
    }
}
