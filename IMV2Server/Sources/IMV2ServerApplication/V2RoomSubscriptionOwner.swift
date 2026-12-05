import Foundation
import IMV2Core
import IMV2ActorContracts
import IMV2ServerContracts

public enum V2RoomSubscriptionOwnerError: Error, Equatable, Sendable {
    case busy, closed, unauthorized, catchUpRequired, overloaded, invalidInput, stale, deadlineExceeded
}

/// Trusted room-owner composition authenticates the exact native activation
/// before entering this service. A database snapshot is a committed cut, never
/// proof that its activation is still live. Mutation admission is explicit: a
/// suspended database call does not permit another mutation to enter the room.
public actor V2RoomSubscriptionOwner {
    public struct Grant: Equatable, Sendable {
        public let fence: V2RoomSubscriptionFence
        public let memberRevision: UInt64
        /// This user's cut, which can be newer than the shared fence baseline.
        public let baselineSequence: UInt64
    }
    public struct DrainReport: Equatable, Sendable {
        public let consumedThrough: UInt64
        public let observedHighWatermark: UInt64
        public var hasMore: Bool { consumedThrough < observedHighWatermark }
    }
    private struct Gateway: Sendable {
        let subscriptionID: UUID
        let generation: UInt64
        var users: [UserID: UInt64]
        var resetPredecessor: V2RoomSubscriptionFence? = nil
    }
    private let source: any V2RoomSubscriptionSource
    private let roomID: RoomID
    private let owner: V2RoomDataOwner
    private let activation: V2RoomActivationToken
    private let relay: V2RoomSubscriptionRelay
    private let maximumTrackedUsers: Int
    private let maximumGateways: Int
    private let pageSize: Int
    private let maximumDrainPages: Int
    /// Must perform bounded synchronous enqueue/coalescing, never socket work.
    private let notifyChanged: @Sendable (V2GatewayRealtimeIdentity) -> Void
    private let notifyRetired: @Sendable (V2GatewayRealtimeIdentity) async -> Void
    private var appliedRoomControlVersion: Int64
    private var appliedMembershipRevision: UInt64
    private var trackedUserIDs: Set<UserID>
    // The Owner retains attachments until their exact fence detaches. The Relay
    // can revoke an attachment earlier, so each side tracks its own references.
    private var userReferences = V2RoomSubscriptionUserReferences()
    private var unreferencedUsers: Set<UserID>
    private var emptyGateways: Set<V2GatewayRealtimeIdentity> = []
    private var gateways: [V2GatewayRealtimeIdentity: Gateway] = [:]
    private var activatedFences: [V2GatewayRealtimeIdentity: V2RoomSubscriptionFence] = [:]
    private var deliveryBindings: [V2GatewayRealtimeIdentity: V2RoomSubscriptionDeliveryPump] = [:]
    private var nextInput: UInt64 = 1
    private var nextSubscriptionGeneration: UInt64 = 1
    private var permissionCommitPending = false
    private var permissionCommitWaiter: CheckedContinuation<Void, Never>?
    private var busy = false
    private var activePermissionOperations = 0
    private var activeDeadline: ContinuousClock.Instant?
    private var closed = false
    private var changed = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var closeFlight: Task<Void, Never>?

    private init(source: any V2RoomSubscriptionSource, snapshot: V2RoomSubscriptionSourceSnapshot,
                 relay: V2RoomSubscriptionRelay, activation: V2RoomActivationToken, maximumTrackedUsers: Int, maximumGateways: Int,
                 pageSize: Int, maximumDrainPages: Int,
                 notifyChanged: @escaping @Sendable (V2GatewayRealtimeIdentity) -> Void,
                 notifyRetired: @escaping @Sendable (V2GatewayRealtimeIdentity) async -> Void) {
        self.activation = activation; self.source = source; self.roomID = snapshot.roomID; self.owner = snapshot.owner; self.relay = relay
        self.appliedRoomControlVersion = snapshot.roomControlVersion
        self.appliedMembershipRevision = snapshot.membershipRevision
        self.trackedUserIDs = Set(snapshot.members.map(\.userID)); self.maximumTrackedUsers = maximumTrackedUsers
        self.unreferencedUsers = self.trackedUserIDs
        self.maximumGateways = maximumGateways; self.pageSize = pageSize; self.maximumDrainPages = maximumDrainPages
        self.notifyChanged = notifyChanged
        self.notifyRetired = notifyRetired
    }

    public static func restore(source: any V2RoomSubscriptionSource, roomID: RoomID, owner: V2RoomDataOwner, activation: V2RoomActivationToken, deadline: ContinuousClock.Instant,
                               trackedUserIDs: Set<UserID>, maximumTrackedUsers: Int = V2GroupCapacityPolicy.largeMaximumMembers,
                               maximumGateways: Int = 64, pageSize: Int = 64, maximumDrainPages: Int = 16,
                               observeAuthorization: @escaping V2RoomSubscriptionRelay.ObserveAuthorization = { _, _ in },
                               notifyRetired: @escaping @Sendable (V2GatewayRealtimeIdentity) async -> Void = { _ in },
                               notifyChanged: @escaping @Sendable (V2GatewayRealtimeIdentity) -> Void = { _ in }) async throws -> V2RoomSubscriptionOwner {
        guard activation.roomID == roomID, activation.owner == owner, maximumTrackedUsers > 0, maximumGateways > 0, trackedUserIDs.count <= maximumTrackedUsers,
              (1...64).contains(pageSize), maximumDrainPages > 0 else { throw V2RoomSubscriptionOwnerError.invalidInput }
        guard deadline > .now else { throw V2RoomSubscriptionOwnerError.deadlineExceeded }
        let snapshot = try await source.snapshot(roomID: roomID, owner: owner, trackedUserIDs: trackedUserIDs)
        guard deadline > .now, snapshot.roomID == roomID, snapshot.owner == owner,
              Set(snapshot.members.map(\.userID)) == trackedUserIDs else { throw V2RoomSubscriptionOwnerError.stale }
        let relay = try V2RoomSubscriptionRelay.restored(from: snapshot, activation: activation, maximumMembers: maximumTrackedUsers,
                                                       maximumGateways: maximumGateways, observeAuthorization: observeAuthorization)
        return .init(source: source, snapshot: snapshot, relay: relay, activation: activation, maximumTrackedUsers: maximumTrackedUsers,
                     maximumGateways: maximumGateways, pageSize: pageSize, maximumDrainPages: maximumDrainPages,
                     notifyChanged: notifyChanged, notifyRetired: notifyRetired)
    }

    package func consumedSequence() async -> UInt64 { await relay.committedSequence() }

    public func drain(token: V2RoomActivationToken, deadline: ContinuousClock.Instant) async throws -> DrainReport {
        try enter(token: token, deadline: deadline); defer { leave() }
        await prune()
        do { return try await advance(through: nil) }
        catch V2RoomSubscriptionSourceError.snapshotRequired {
            return try await reconcileMissingControl()
        }
        catch { await failClosedIfNeeded(error); throw error }
    }

    /// Committed facts are an acceleration of the same continuous event stream.
    /// Missing controls/sequence or unsupported bodies request durable repair;
    /// they never borrow a current membership snapshot for an older event.
    public func consumeCommittedMessages(_ batch: V2RoomCommittedFactsBatch, token: V2RoomActivationToken, deadline: ContinuousClock.Instant, messagePump: V2RoomSubscriptionDeliveryPump? = nil) async throws -> DrainReport {
        try enter(token: token, deadline: deadline); defer { leave() }
        guard batch.activation == activation else { throw V2RoomSubscriptionOwnerError.stale }
        let before = await relay.committedSequence()
        var cursor = before
        let head = max(batch.dirtyHighWatermark ?? cursor, batch.facts.map(\.roomSequence).max() ?? cursor)
        guard batch.facts.count <= 64 else { throw V2RoomSubscriptionOwnerError.overloaded }
        var prefix: [(header: V2CommittedRoomMessageHeader, body: Data?)] = []
        prefix.reserveCapacity(batch.facts.count)
        consumeFacts: for fact in batch.facts {
            guard fact.roomID == roomID else { throw V2RoomSubscriptionOwnerError.stale }
            if fact.roomSequence <= cursor { continue }
            guard fact.roomSequence == cursor + 1 else { break }
            let header: V2CommittedRoomMessageHeader
            let body: Data?
            switch fact {
            case .body(let message):
                V2BenchmarkDeliveryTrace.record("owner", roomID.rawValue, message.roomSequence)
                guard let metadata = V2CommittedRoomMessageHeader(message),
                      let encoded = V2DirectRoomLogPayloadCodec.encode(message) else { break consumeFacts }
                header = metadata
                body = encoded.count <= 262_144 ? encoded : nil
            case .header(let metadata):
                header = metadata
                body = nil
            }
            prefix.append((header, body))
            cursor = header.roomSequence
        }
        do {
            try checkDeadline()
            if !prefix.isEmpty {
                // A gap can leave later facts beyond a membership change.
                // Only advertise the prefix whose records the Relay validates.
                let records = prefix.map { item in
                    V2RoomSubscriptionSourceRecord(event: .init(roomID: roomID, highWatermark: cursor,
                        sourceEventID: item.header.sourceEventID, roomSequence: item.header.roomSequence,
                        projectionKind: "message", payload: item.body ?? Data(), recipientUserIDs: [],
                        groupMembershipRevision: item.header.membershipRevision,
                        acceptedMembershipRevision: item.header.membershipRevision),
                        hasOnlineBody: item.body != nil, membershipControl: nil, recipientPolicy: .currentAuthorized)
                }
                try await relay.ingest(.init(roomID: roomID, owner: owner, afterRoomSequence: before, highWatermark: cursor, records: records))
                // A contiguous committed-message page cannot contain a grant or
                // revoke. The relay has checked the revision and advanced exactly
                // through cursor in one turn. Wake the bound data lane once.
                if let messagePump, emptyGateways.isEmpty, !changed,
                   gateways.count == deliveryBindings.count,
                   deliveryBindings.values.allSatisfy({ $0 === messagePump }) {
                    await messagePump.signalCommittedMessages(deliveryBindings.keys.map { .init(roomID: roomID, gateway: $0) })
                } else {
                    changed = true
                }
            }
            return .init(consumedThrough: cursor, observedHighWatermark: head)
        } catch V2RoomSubscriptionSourceError.snapshotRequired {
            return try await reconcileMissingControl()
        } catch { await failClosedIfNeeded(error); throw error }
    }

    // Called inside the existing serialized Owner turn. A missing historical
    // permission control may not leave the old Gateway grant usable or infer
    // audience for the skipped body. Replace it with a complete trusted cut
    // and an ordered terminal invalidation; ordinary delivery waits for reset.
    private func reconcileMissingControl() async throws -> DrainReport {
        let cut = try await source.snapshot(roomID: roomID, owner: owner, trackedUserIDs: trackedUserIDs)
        guard cut.roomControlVersion > appliedRoomControlVersion else {
            // A persistence gap without a new authorization cut remains a
            // fatal log defect; a current member snapshot cannot repair it.
            await failClosedIfNeeded(V2RoomSubscriptionSourceError.snapshotRequired)
            throw V2RoomSubscriptionSourceError.snapshotRequired
        }
        if try await relay.reconcileControlCut(cut, requireTerminal: true) { activatedFences.removeAll(); changed = true }
        appliedRoomControlVersion = cut.roomControlVersion
        appliedMembershipRevision = cut.membershipRevision
        return .init(consumedThrough: await relay.committedSequence(), observedHighWatermark: cut.highWatermark)
    }

    public func subscribe(gateway identity: V2GatewayRealtimeIdentity, userID: UserID, token: V2RoomActivationToken, deadline: ContinuousClock.Instant) async throws -> Grant {
        try enter(token: token, deadline: deadline); defer { leave() }
        // Preserve the old terminal until its actual Gateway receipt. Once
        // drained, the needsBaseline branch below must admit a fresh fence.
        guard !(await relay.controlInvalidationPending(gateway: identity)) else {
            V2RoomSubscriptionOwnerFailureMetrics.shared.record(.subscribeTerminalPending)
            throw V2RoomSubscriptionOwnerError.catchUpRequired
        }
        await prune()
        guard !identity.nodeID.isEmpty, identity.nodeID.utf8.count <= 128,
              !identity.serviceID.isEmpty, identity.serviceID.utf8.count <= 128,
              trackedUserIDs.contains(userID) || trackedUserIDs.count < maximumTrackedUsers,
              gateways[identity] != nil || gateways.count < maximumGateways else {
            throw V2RoomSubscriptionOwnerError.overloaded
        }
        do {
            let cut = try await source.snapshot(roomID: roomID, owner: owner, trackedUserIDs: [userID])
            guard cut.roomID == roomID, cut.owner == owner else { throw V2RoomSubscriptionSourceError.wrongOwner }
            guard cut.roomControlVersion == appliedRoomControlVersion else {
                V2RoomSubscriptionOwnerFailureMetrics.shared.record(.subscribeControlCutMismatch)
                throw V2RoomSubscriptionOwnerError.catchUpRequired
            }
            guard cut.members.count == 1,
                  let member = cut.members.first, member.userID == userID else { throw V2RoomSubscriptionOwnerError.stale }
            let progress = try await advance(through: cut.highWatermark)
            guard progress.consumedThrough == cut.highWatermark else {
                V2RoomSubscriptionOwnerFailureMetrics.shared.record(.subscribeLogGap)
                throw V2RoomSubscriptionOwnerError.catchUpRequired
            }
            guard member.authorized else { throw V2RoomSubscriptionOwnerError.unauthorized }
            try await relay.seedAuthorizations(from: cut)
            if trackedUserIDs.insert(userID).inserted { unreferencedUsers.insert(userID) }
            let subscriptionID: UUID, generation: UInt64
            if let currentID = gateways[identity]?.subscriptionID, let currentGeneration = gateways[identity]?.generation {
                if let status = await relay.status(for: identity), status.needsBaseline {
                    subscriptionID = UUID()
                    generation = try allocateGeneration()
                    activatedFences.removeValue(forKey: identity)
                    try await control(.reset(gateway: identity, subscriptionID: subscriptionID, generation: generation))
                    let members = await relay.subscriptionMembers(for: identity)
                    replaceGateway(identity, with: Gateway(subscriptionID: subscriptionID, generation: generation,
                        users: Dictionary(uniqueKeysWithValues: members.map { ($0.userID, $0.memberRevision) }),
                        resetPredecessor: status.fence))
                    changed = true
                } else {
                    subscriptionID = currentID
                    generation = currentGeneration
                }
            } else {
                subscriptionID = UUID()
                generation = try allocateGeneration()
            }
            try await control(.subscribe(gateway: identity, userID: userID, memberRevision: member.memberRevision,
                subscriptionID: subscriptionID, generation: generation))
            if gateways[identity, default: Gateway(subscriptionID: subscriptionID, generation: generation, users: [:])]
                .users.updateValue(member.memberRevision, forKey: userID) == nil {
                userReferences.attach(userID)
                unreferencedUsers.remove(userID)
                emptyGateways.remove(identity)
            }
            changed = true
            let status = try requireStatus(await relay.status(for: identity))
            try checkDeadline()
            return .init(fence: status.fence, memberRevision: member.memberRevision, baselineSequence: cut.highWatermark)
        } catch { await failClosedIfNeeded(error); throw error }
    }

    public func unsubscribe(gateway identity: V2GatewayRealtimeIdentity, userID: UserID,
                            memberRevision: UInt64, expectedFence: V2RoomSubscriptionFence, token: V2RoomActivationToken, deadline: ContinuousClock.Instant) async throws {
        try enter(token: token, deadline: deadline); defer { leave() }
        await prune()
        guard gateways[identity]?.users[userID] == memberRevision,
              expectedFence.activation == activation, (await relay.status(for: identity))?.fence == expectedFence else {
            throw V2RoomSubscriptionOwnerError.stale
        }
        do {
            do { try await control(.unsubscribe(gateway: identity, userID: userID, memberRevision: memberRevision)) }
            catch V2RoomSubscriptionRelayError.stale {
                // A committed member control may already have revoked the
                // grant. The old local attachment still retires safely.
            }
            gateways[identity]?.users.removeValue(forKey: userID)
            if userReferences.detach(userID) { unreferencedUsers.insert(userID) }
            if gateways[identity]?.users.isEmpty == true { emptyGateways.insert(identity) }
            changed = true
            await prune()
        } catch { await failClosedIfNeeded(error); throw error }
    }

    public func reset(gateway identity: V2GatewayRealtimeIdentity, token: V2RoomActivationToken, deadline: ContinuousClock.Instant) async throws -> V2RoomSubscriptionFence {
        try enter(token: token, deadline: deadline); defer { leave() }
        return try await performReset(gateway: identity, userID: nil, expectedFence: nil).fence
    }
    public func resetGrant(gateway identity: V2GatewayRealtimeIdentity, userID: UserID, expectedFence: V2RoomSubscriptionFence, token: V2RoomActivationToken, deadline: ContinuousClock.Instant) async throws -> Grant {
        try enter(token: token, deadline: deadline); defer { leave() }
        return try await performReset(gateway: identity, userID: userID, expectedFence: expectedFence)
    }
    private func performReset(gateway identity: V2GatewayRealtimeIdentity, userID: UserID?, expectedFence: V2RoomSubscriptionFence?) async throws -> Grant {
        // Do not erase retained terminal responsibility by replacing a fence
        // before its actual Gateway receipt reaches this Owner.
        guard !(await relay.controlInvalidationPending(gateway: identity)) else { throw V2RoomSubscriptionOwnerError.catchUpRequired }
        await prune()
        guard let previous = gateways[identity],
              let requester = userID ?? previous.users.keys.sorted().first, previous.users[requester] != nil else {
            throw V2RoomSubscriptionOwnerError.stale
        }
        let current = try requireStatus(await relay.status(for: identity))
        var repeatingReset = false
        if let expectedFence {
            guard expectedFence.activation == activation else { throw V2RoomSubscriptionOwnerError.stale }
            if current.fence != expectedFence {
                guard previous.resetPredecessor == expectedFence, !current.needsBaseline else { throw V2RoomSubscriptionOwnerError.stale }
                repeatingReset = true
            }
        }
        do {
            let cut = try await source.snapshot(roomID: roomID, owner: owner, trackedUserIDs: trackedUserIDs)
            guard cut.roomControlVersion >= appliedRoomControlVersion else { throw V2RoomSubscriptionOwnerError.catchUpRequired }
            let progress: DrainReport
            do { progress = try await advance(through: cut.highWatermark) }
            catch V2RoomSubscriptionSourceError.snapshotRequired {
                _ = try await reconcileMissingControl()
                throw V2RoomSubscriptionOwnerError.catchUpRequired
            }
            guard progress.consumedThrough == cut.highWatermark else { throw V2RoomSubscriptionOwnerError.catchUpRequired }
            if cut.roomControlVersion > appliedRoomControlVersion {
                if try await relay.reconcileControlCut(cut, requireTerminal: cut.roomControlVersion > appliedRoomControlVersion && cut.membershipRevision == appliedMembershipRevision) { activatedFences.removeAll(); changed = true }
                appliedRoomControlVersion = cut.roomControlVersion
                appliedMembershipRevision = cut.membershipRevision
            }
            guard !(await relay.controlInvalidationPending(gateway: identity)) else { throw V2RoomSubscriptionOwnerError.catchUpRequired }
            try await relay.seedAuthorizations(from: cut)
            guard let member = cut.members.first(where: { $0.userID == requester }), member.authorized else { throw V2RoomSubscriptionOwnerError.unauthorized }
            let allowed = Dictionary(uniqueKeysWithValues: cut.members.filter { $0.authorized && previous.users[$0.userID] != nil }.map { ($0.userID, $0.memberRevision) })
            if !repeatingReset {
                var replacement = Gateway(subscriptionID: UUID(), generation: try allocateGeneration(), users: allowed)
                replacement.resetPredecessor = current.fence
                activatedFences.removeValue(forKey: identity)
                try await control(.reset(gateway: identity, subscriptionID: replacement.subscriptionID, generation: replacement.generation))
                replaceGateway(identity, with: replacement); changed = true
            }
            let status = try requireStatus(await relay.status(for: identity))
            try checkDeadline()
            return .init(fence: status.fence, memberRevision: member.memberRevision, baselineSequence: cut.highWatermark)
        } catch { await failClosedIfNeeded(error); throw error }
    }

    /// Second phase: the authenticated Gateway has installed the returned
    /// grant. Recheck DB authority and this user's exact current grant before
    /// exposing the private Relay to its transport admission/ACK pump.
    @discardableResult public func activate(to pump: V2RoomSubscriptionDeliveryPump,
                                           descriptor: V2GatewayRealtimeDescriptor, userID: UserID,
                                           fence: V2RoomSubscriptionFence, token: V2RoomActivationToken,
                                           deadline: ContinuousClock.Instant) async throws -> Bool {
        try enter(token: token, deadline: deadline); defer { leave() }
        try descriptor.validate()
        guard fence.activation == activation, let attached = gateways[descriptor.identity]?.users[userID],
              try requireStatus(await relay.status(for: descriptor.identity)).fence == fence else {
            throw V2RoomSubscriptionOwnerError.stale
        }
        do {
            let cut = try await source.snapshot(roomID: roomID, owner: owner, trackedUserIDs: [userID])
            let progress = try await advance(through: cut.highWatermark)
            guard progress.consumedThrough == cut.highWatermark else { throw V2RoomSubscriptionOwnerError.catchUpRequired }
            guard cut.roomControlVersion == appliedRoomControlVersion else { throw V2RoomSubscriptionOwnerError.catchUpRequired }
            guard let member = cut.members.first, cut.members.count == 1, member.userID == userID,
                  member.authorized, member.memberRevision == attached else { throw V2RoomSubscriptionOwnerError.unauthorized }
            try await relay.seedAuthorizations(from: cut)
            let status = try requireStatus(await relay.status(for: descriptor.identity))
            guard status.fence == fence, !status.needsBaseline else { throw V2RoomSubscriptionOwnerError.stale }
            try checkDeadline()
            // A second member of the same room/Gateway shares this delivery
            // binding. Rebinding an active prefix would reject valid admission
            // and reset pump state. Authorization was revalidated above.
            if activatedFences[descriptor.identity] == fence, deliveryBindings[descriptor.identity] === pump,
               await pump.retainsBinding(.init(roomID: roomID, gateway: descriptor.identity), relay: relay,
                    descriptor: descriptor, sourceShardID: owner.shardID) {
                try checkDeadline()
                return true
            }
            // A fresh grant replaces the previous installation, whose actual
            // RPC may still own a prefix. Retire it and join that call before
            // binding; its late receipt must not park the new authorization.
            if let previous = deliveryBindings.removeValue(forKey: descriptor.identity) {
                activatedFences.removeValue(forKey: descriptor.identity)
                await previous.unbindAndJoin(.init(roomID: roomID, gateway: descriptor.identity))
                try checkDeadline()
            }
            let bound = await pump.bind(.init(roomID: roomID, gateway: descriptor.identity), relay: relay,
                                        descriptor: descriptor, sourceShardID: owner.shardID)
            if bound {
                deliveryBindings[descriptor.identity] = pump
                activatedFences[descriptor.identity] = fence
            }
            return bound
        } catch { await failClosedIfNeeded(error); throw error }
    }

    /// Reserve the authorization cut before persistence starts. A suspended
    /// transaction cannot let a subscription read or log consumer overtake its
    /// committed result. Only the transaction-supplied cut updates memory.
    package func withPermissionMutation<Result: Sendable>(token: V2RoomActivationToken,
        deadline: ContinuousClock.Instant,
        mutation: @escaping @Sendable (Set<UserID>, Int64) async throws -> V2RoomPermissionMutationResult<Result>
    ) async throws -> Result {
        guard !closed, token == activation, !permissionCommitPending else { throw V2RoomSubscriptionOwnerError.stale }
        permissionCommitPending = true; activePermissionOperations += 1
        defer {
            permissionCommitPending = false; activePermissionOperations -= 1
            resumeCloseIfIdle()
        }
        if busy { await withCheckedContinuation { permissionCommitWaiter = $0 } }
        guard !closed, deadline > .now else { throw V2RoomSubscriptionOwnerError.closed }
        busy = true; activeDeadline = deadline
        defer { leave() }
        do {
            let committed = try await mutation(trackedUserIDs, appliedRoomControlVersion)
            if let effect = committed.effect {
                guard !closed, effect.activation == activation, effect.snapshot.roomID == roomID,
                      effect.snapshot.owner == owner, effect.snapshot.roomControlVersion >= appliedRoomControlVersion,
                      Set(effect.snapshot.members.map(\.userID)) == trackedUserIDs else {
                    throw V2RoomSubscriptionOwnerError.stale
                }
                if effect.snapshot.roomControlVersion > appliedRoomControlVersion {
                    let invalidated = try await relay.reconcileControlCut(effect.snapshot,
                        requireTerminal: effect.requiresReceiveReset && effect.snapshot.membershipRevision == appliedMembershipRevision)
                    appliedRoomControlVersion = effect.snapshot.roomControlVersion
                    appliedMembershipRevision = effect.snapshot.membershipRevision
                    if invalidated { activatedFences.removeAll(); changed = true }
                }
            }
            guard !closed else { throw V2RoomSubscriptionOwnerError.closed }
            return committed.result
        } catch {
            // The business dispatcher may already have committed. Stop this
            // activation's grants; restoration owns all uncertain outcomes.
            closed = true; activatedFences.removeAll(); changed = true
            await relay.invalidate()
            throw V2RoomCallFailure.outcomeUnknown
        }
    }

    /// Physical-host coalesced wake; bounded by this owner's gateway limit.
    public func signalDelivery() async {
        guard !closed else { return }
        // Last-user retirement can finish on a later pump ACK, without a new
        // room command or a SQL poll. Hot nonempty rooms need no prune hops.
        if !emptyGateways.isEmpty {
            if busy || permissionCommitPending { changed = true }
            else {
                busy = true
                await prune()
                leave()
            }
        }
        for (gateway, pump) in deliveryBindings { await pump.signal(.init(roomID: roomID, gateway: gateway)) }
    }

    package func hasGateway(_ gateway: V2GatewayRealtimeIdentity) -> Bool { gateways[gateway] != nil }

    public func close(deadline: ContinuousClock.Instant = .now + .seconds(5)) async throws {
        if let closeFlight { await closeFlight.value; return }
        closed = true
        let flight = Task { await finishClose(deadline: deadline) }
        closeFlight = flight
        await flight.value
    }

    private func finishClose(deadline: ContinuousClock.Instant) async {
        // Close admission immediately, then join the actual in-flight database
        // owner before invalidating its delivery responsibility.
        closed = true
        if busy || activePermissionOperations > 0 { await withCheckedContinuation { closeWaiters.append($0) } }
        let targets = Set(deliveryBindings.keys)
        var acknowledged = false
        // Once the shared receipt budget expires, invalidate outstanding grants
        // without issuing new terminal RPCs. Existing calls are still joined below.
        if deadline > .now {
            do {
                try await relay.prepareRetirement(gateways: targets)
                for (gateway, pump) in deliveryBindings { await pump.signal(.init(roomID: roomID, gateway: gateway)) }
                acknowledged = await relay.awaitRetirement(gateways: targets, deadline: deadline)
            } catch { }
        }
        // Unreachable or failed peers retain the shared-session fail-closed
        // path. Healthy retirement affects only this room's authorization.
        if !acknowledged { await relay.invalidate() }
        for gateway in gateways.keys { notifyChanged(gateway) }
        for (gateway, pump) in deliveryBindings { await pump.unbindAndJoin(.init(roomID: roomID, gateway: gateway)) }
        deliveryBindings.removeAll(); activatedFences.removeAll()
    }

    private func enter(token: V2RoomActivationToken, deadline: ContinuousClock.Instant) throws {
        guard token == activation else { throw V2RoomSubscriptionOwnerError.stale }
        guard deadline > .now else { throw V2RoomSubscriptionOwnerError.deadlineExceeded }
        guard !closed else { throw V2RoomSubscriptionOwnerError.closed }
        guard !busy, !permissionCommitPending else { throw V2RoomSubscriptionOwnerError.busy }
        busy = true; activeDeadline = deadline
    }
    private func leave() {
        if changed {
            // At most maximumGateways synchronous notifications per mutation.
            for gateway in gateways.keys { notifyChanged(gateway) }
            changed = false
        }
        busy = false; activeDeadline = nil
        let pending = permissionCommitWaiter; permissionCommitWaiter = nil; pending?.resume()
        resumeCloseIfIdle()
    }
    private func resumeCloseIfIdle() {
        guard !busy, activePermissionOperations == 0 else { return }
        let waiters = closeWaiters; closeWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    private func control(_ operation: V2RoomSubscriptionInput.Operation) async throws {
        try checkDeadline()
        guard nextInput < UInt64.max else { throw V2RoomSubscriptionOwnerError.overloaded }
        try await relay.offer(.init(ownerEpoch: owner.epoch, inputSequence: nextInput, operation: operation))
        nextInput += 1
    }
    private func requireStatus(_ status: V2RoomSubscriptionRelay.Status?) throws -> V2RoomSubscriptionRelay.Status {
        guard let status else { throw V2RoomSubscriptionOwnerError.stale }; return status
    }
    private func checkDeadline() throws {
        guard !closed else { throw V2RoomSubscriptionOwnerError.closed }
        guard let deadline = activeDeadline, deadline > .now else { throw V2RoomSubscriptionOwnerError.deadlineExceeded }
    }

    private func allocateGeneration() throws -> UInt64 {
        guard nextSubscriptionGeneration < UInt64.max else { throw V2RoomSubscriptionOwnerError.overloaded }
        let allocated = nextSubscriptionGeneration; nextSubscriptionGeneration += 1; return allocated
    }
    // A new baseline replaces only this gateway's attachment set.
    private func replaceGateway(_ identity: V2GatewayRealtimeIdentity, with replacement: Gateway) {
        let old = gateways.updateValue(replacement, forKey: identity)
        if let old {
            for user in old.users.keys where replacement.users[user] == nil {
                if userReferences.detach(user) { unreferencedUsers.insert(user) }
            }
        }
        for user in replacement.users.keys where old?.users[user] == nil {
            userReferences.attach(user)
            unreferencedUsers.remove(user)
        }
        if replacement.users.isEmpty { emptyGateways.insert(identity) }
        else { emptyGateways.remove(identity) }
    }

    private func prune() async {
        if !emptyGateways.isEmpty {
            let retired = await relay.retireEmptyGateways(emptyGateways)
            for gateway in retired {
                emptyGateways.remove(gateway)
                gateways.removeValue(forKey: gateway)
                activatedFences.removeValue(forKey: gateway)
                if let pump = deliveryBindings.removeValue(forKey: gateway) {
                    await pump.unbindAndJoin(.init(roomID: roomID, gateway: gateway))
                }
                await notifyRetired(gateway)
            }
        }
        guard !unreferencedUsers.isEmpty else { return }
        let forgotten = await relay.forgetAuthorizations(unreferencedUsers)
        // Iterate the changes, even when nearly every tracked user is retained.
        for user in forgotten {
            trackedUserIDs.remove(user)
            unreferencedUsers.remove(user)
        }
    }
    private func advance(through target: UInt64?) async throws -> DrainReport {
        var consumed = await relay.committedSequence(), observed = consumed
        if let target, target < consumed { throw V2RoomSubscriptionOwnerError.stale }
        for _ in 0..<maximumDrainPages {
            try checkDeadline()
            if let target, consumed == target { break }
            let page = try await source.read(roomID: roomID, owner: owner, afterRoomSequence: consumed,
                                             trackedUserIDs: trackedUserIDs, limit: pageSize)
            try checkDeadline()
            observed = page.highWatermark
            let records = target.map { cut in page.records.filter { $0.event.roomSequence <= cut } } ?? page.records
            let selected = V2RoomSubscriptionSourcePage(roomID: page.roomID, owner: page.owner,
                afterRoomSequence: page.afterRoomSequence, highWatermark: page.highWatermark, records: records)
            try await relay.ingest(selected)
            if !records.isEmpty { changed = true }
            let next = await relay.committedSequence()
            if next == consumed {
                guard observed == consumed || target == consumed else { throw V2RoomSubscriptionSourceError.snapshotRequired }
                break
            }
            consumed = next
            if consumed == observed { break }
        }
        return .init(consumedThrough: consumed, observedHighWatermark: observed)
    }
    private func failClosedIfNeeded(_ error: any Error) async {
        if error is V2RoomSubscriptionSourceError || error is V2RoomSubscriptionRelayError || error is V2RoomActorStateError {
            closed = true; await relay.invalidate(); changed = true
        }
    }
}
