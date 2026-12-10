import Foundation
import Synchronization
import FluentKit
import SQLKit
import IMServerApplication
import IMServerContracts
import IMCore
import IMActorContracts

/// A room-side decision bound to the exact command and activation. Ordinary
/// persistence uses runtime state; conditional writes reject a stale cursor.
struct AcceptedDirectSend: Sendable {
    let command: SendMessageCommand
    let activation: RoomActivationToken
    let membershipRevision: Int64
    let context: DirectMessageAcceptanceContext
}

/// Short synchronous memory operations avoid an executor hop while a SQL loan
/// is held. Cold I/O is single-flight and always awaited outside the mutex.
final class DirectRoomSendAcceptanceMemory: Sendable {
    private struct Load: Sendable { let id: UUID; let task: Task<RoomSendInitialization, any Error> }
    private let memory = Mutex(Storage())

    #if VolatileSendBenchmark
    // Each benchmark process owns exactly one immutable fixture. Keep the latest simulated
    // committed cursor across activation churn, using the same owner fence as the SQL read.
    private struct FixtureRoom: Sendable { let shard: String; let epoch: Int64; let state: State }
    private static let fixture = (0..<64).map { _ in MutexBox() }
    private final class MutexBox: Sendable { let rooms = Mutex([UUID: FixtureRoom]()) }
    static func fixtureInitialization(_ token: RoomActivationToken) throws -> RoomSendInitialization? {
        guard let room = token.roomID.uuidValue,
              let saved = fixture[room.hashValue & 63].rooms.withLock({ $0[room] }) else { return nil }
        guard saved.shard == token.owner.shardID, saved.epoch == token.owner.epoch else {
            throw RoomOwnerFenceError.ownerChanged
        }
        return .init(token: token, kind: "direct", directState: saved.state)
    }
    private static func rememberFixture(_ token: RoomActivationToken, _ state: State) {
        guard let room = token.roomID.uuidValue else { return }
        fixture[room.hashValue & 63].rooms.withLock {
            if let current = $0[room], current.state.timelineSequence > state.timelineSequence { return }
            $0[room] = .init(shard: token.owner.shardID, epoch: token.owner.epoch, state: state)
        }
    }
    #endif

    func accept(command: SendMessageCommand, token: RoomActivationToken,
        policy: DirectSendControlPolicy, now: Date) throws -> AcceptedDirectSend? {
        try memory.withLock { try $0.accept(command: command, token: token, policy: policy, now: now) }
    }
    func needsInitialization(token: RoomActivationToken) -> Bool {
        memory.withLock { $0.needsInitialization(token: token) }
    }
    func install(_ initialization: RoomSendInitialization) {
        memory.withLock { $0.install(initialization) }
    }
    func preflight(command: SendMessageCommand, token: RoomActivationToken,
        policy: DirectSendControlPolicy, ordinal: Int, now: Date) throws -> PlainDirectRoomLogBatchPreflightRow? {
        try memory.withLock { try $0.preflight(command: command, token: token, policy: policy, ordinal: ordinal, now: now) }
    }
    func groupCursor(token: RoomActivationToken) -> GroupState? {
        memory.withLock { $0.groupCursor(token: token) }
    }
    func committed(commands: [MessageSendOperationCommand], results: [RoomMessagingResult], token: RoomActivationToken) {
        memory.withLock { $0.committed(commands: commands, results: results, token: token) }
    }
    func invalidateCursor(_ token: RoomActivationToken) { memory.withLock { $0.invalidateCursor(token) } }
    func invalidate(_ token: RoomActivationToken) { memory.withLock { $0.invalidate(token) } }

    func initializeIfNeeded(token: RoomActivationToken, database: any Database) async throws {
        try Task.checkCancellation()
        let load = memory.withLock { value -> Load? in
            guard value.needsInitialization(token: token) else { return nil }
            if let existing = value.loads[token] { return existing }
            let task = Task<RoomSendInitialization, any Error> {
                #if VolatileSendBenchmark
                if let held = try Self.fixtureInitialization(token) { return held }
                #endif
                return try await database.withConnection { connection in
                    connection.eventLoop.makeFutureWithTask {
                        guard let sql = connection as? any SQLDatabase else {
                            throw RoomWriteStoreError.corruptPersistenceState
                        }
                        return try await Self.readInitialization(sql: sql, token: token)
                    }
                }.get()
            }
            let load = Load(id: UUID(), task: task)
            value.loads[token] = load
            return load
        }
        guard let load else { return }
        do {
            let initialization = try await load.task.value
            memory.withLock { value in
                // Invalidation or restoration supersedes an in-flight cold load.
                guard value.loads[token]?.id == load.id else { return }
                value.loads[token] = nil
                if let state = initialization.directState {
                    value.states[token] = state
                    value.order.append(token, key: token)
                    if value.order.count > 8192, let evicted = value.order.removeFirst() {
                        value.states[evicted] = nil; value.groupStates[evicted] = nil; value.policies[evicted] = nil
                    }
                } else {
                    value.initializedGroups.insert(token)
                    if let groupState = initialization.groupState {
                        value.groupStates[token] = groupState
                        value.order.append(token, key: token)
                        if value.order.count > 8192, let evicted = value.order.removeFirst() {
                            value.states[evicted] = nil; value.groupStates[evicted] = nil; value.policies[evicted] = nil
                        }
                    }
                }
            }
        } catch {
            memory.withLock { value in
                if value.loads[token]?.id == load.id { value.loads[token] = nil }
            }
            throw error
        }
    }

    static func readInitialization(sql: any SQLDatabase, token: RoomActivationToken) async throws -> RoomSendInitialization {
        guard let room = token.roomID.uuidValue else { throw PolicyAuthorizationLifecycleError.invalidRequest }
        #if VolatileSendBenchmark
        if let held = try fixtureInitialization(token) { return held }
        try VolatileBenchmarkFixture.requireWarmup()
        #endif
        guard let row = try await sql.raw("""
            /* im_room_send_initialization */
            SELECT r.room_kind, r.membership_revision, r.frozen_at, r.room_sequence, r.timeline_sequence,
                   r.room_shard_id, r.owner_epoch, r.capacity_profile_id, r.capacity_class,
                   p.direct_policy_revision,
                   p.lower_user_id, p.higher_user_id,
                   p.lower_has_replied, p.higher_has_replied,
                   p.lower_profile_visible_to_higher, p.higher_profile_visible_to_lower,
                   p.lower_can_send, p.higher_can_send,
                   CASE WHEN r.room_kind='direct' THEN (SELECT count(*) FROM im.room_memberships m WHERE m.room_id=r.room_id
                      AND m.joined_revision<=r.membership_revision
                      AND (m.left_revision IS NULL OR m.left_revision>r.membership_revision)
                      AND m.user_id IN (p.lower_user_id,p.higher_user_id)) ELSE 0 END AS members,
                   CASE WHEN r.room_kind='direct' THEN (SELECT count(*) FROM im.room_memberships m WHERE m.room_id=r.room_id
                      AND m.joined_revision<=r.membership_revision
                      AND (m.left_revision IS NULL OR m.left_revision>r.membership_revision)) ELSE 0 END AS total_members,
                   (SELECT max(mute_until) FROM im.room_member_mutes m
                      WHERE m.room_id=r.room_id AND m.user_id=p.lower_user_id) AS lower_mute,
                   (SELECT max(mute_until) FROM im.room_member_mutes m
                      WHERE m.room_id=r.room_id AND m.user_id=p.higher_user_id) AS higher_mute
            FROM im.rooms r LEFT JOIN im.direct_room_pairs p ON p.room_id=r.room_id
            WHERE r.room_id=\(bind: room)
            """).first() else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        guard try row.decode(column: "room_shard_id", as: String.self) == token.owner.shardID,
              try row.decode(column: "owner_epoch", as: Int64.self) == token.owner.epoch else {
            throw RoomOwnerFenceError.ownerChanged
        }
        let kind = try row.decode(column: "room_kind", as: String.self)
        guard kind == "direct" || kind == "group" else { throw PolicyAuthorizationLifecycleError.invalidTarget }
        let state = kind == "direct" ? try row.decode(model: State.self) : nil
        let groupState = kind == "group" ? try row.decode(model: GroupState.self) : nil
        #if VolatileSendBenchmark
        if let state { rememberFixture(token, state) }
        #endif
        return .init(token: token, kind: kind, directState: state, groupState: groupState)
    }

    private struct Storage: Sendable {
        var initializedGroups: Set<RoomActivationToken> = []
        var states: [RoomActivationToken: State] = [:]
        var groupStates: [RoomActivationToken: GroupState] = [:]
        var loads: [RoomActivationToken: Load] = [:]
        var order = IndexedFIFO<RoomActivationToken, RoomActivationToken>()
        var policies: [RoomActivationToken: [UUID: DirectSendControlPolicy]] = [:]
        mutating func accept(command: SendMessageCommand, token: RoomActivationToken,
            policy: DirectSendControlPolicy, now: Date) throws -> AcceptedDirectSend? {
            if let previous = policies[token]?[policy.sender.userID], previous != policy {
                invalidate(token)
            }
            // Unanswered stranger quota and special accounts retain their durable
            // workflows. Established conversations reuse the recipient's reply fact.
            guard !policy.blocked, policy.sender.isActive, policy.recipient.isActive,
                  policy.sender.specialKind == nil, policy.recipient.specialKind == nil else { return nil }
            let state = states[token]
            guard let state else { return nil }
            policies[token, default: [:]][policy.sender.userID] = policy
            return try decision(command: command, token: token, policy: policy, state: state, now: now)
        }

        func needsInitialization(token: RoomActivationToken) -> Bool {
            states[token] == nil && !initializedGroups.contains(token)
        }

        mutating func install(_ initialization: RoomSendInitialization) {
            invalidate(initialization.token)
            if let state = initialization.directState {
                states[initialization.token] = state
                order.append(initialization.token, key: initialization.token)
            } else if initialization.kind == "group" {
                initializedGroups.insert(initialization.token)
                if let groupState = initialization.groupState {
                    groupStates[initialization.token] = groupState
                    order.append(initialization.token, key: initialization.token)
                }
            }
        }

        mutating func groupCursor(token: RoomActivationToken) -> GroupState? {
            guard let state = groupStates[token], state.cursorIsValid, state.frozenAt == nil else {
                return nil
            }
            return state
        }

        private func decision(command: SendMessageCommand, token: RoomActivationToken,
            policy: DirectSendControlPolicy, state: State, now: Date) throws -> AcceptedDirectSend? {
            guard !policy.blocked, policy.sender.isActive, policy.recipient.isActive,
                  policy.sender.specialKind == nil, policy.recipient.specialKind == nil else { return nil }
            guard state.members == 2, state.totalMembers == 2 else { throw RoomWriteStoreError.corruptPersistenceState }
            guard state.frozenAt == nil, let sender = command.senderUserID.uuidValue,
                  (sender == state.lower || sender == state.higher),
                  policy.recipient.userID == (sender == state.lower ? state.higher : state.lower) else { return nil }
            let lower = sender == state.lower
            guard policy.isFriend || (lower ? state.higherReplied : state.lowerReplied) else { return nil }
            guard (lower ? state.lowerMute : state.higherMute).map({ $0 > now }) != true else { return nil }
            return .init(command: command, activation: token, membershipRevision: state.membershipRevision,
                context: .init(recipientID: policy.recipient.userID, restriction: nil, requiresStrangerQuota: false,
                    senderProfileVisibleToRecipient: lower ? state.lowerVisible : state.higherVisible,
                    senderCanSend: lower ? state.lowerCanSend : state.higherCanSend,
                    senderHasReplied: lower ? state.lowerReplied : state.higherReplied, supportAccountID: nil))
        }

        /// Execution obtains the latest committed room state, not the snapshot
        /// captured by an earlier preparation. The room turn owns serialization.
        mutating func preflight(command: SendMessageCommand, token: RoomActivationToken,
            policy: DirectSendControlPolicy,
            ordinal: Int, now: Date) throws -> PlainDirectRoomLogBatchPreflightRow? {
            // This runs with the write connection held. Cold/revoked state must
            // fall back to the transaction's existing durable preflight, never
            // start another pool loan while occupying the message connection.
            if let previous = policies[token]?[policy.sender.userID], previous != policy {
                invalidate(token); return nil
            }
            guard let state = states[token], state.cursorIsValid else {
                invalidate(token); return nil
            }
            guard let decision = try decision(command: command, token: token, policy: policy, state: state, now: now) else { return nil }
            let room = RoomRow(kind: "direct", roomShardID: state.roomShardID,
                roomSequence: state.roomSequence, timelineSequence: state.timelineSequence,
                membershipRevision: state.membershipRevision, capacityProfileID: state.capacityProfileID,
                capacityClass: state.capacityClass, frozenAt: state.frozenAt)
            return .init(ordinal: ordinal, room: room,
                context: decision.context, policy: policy, directPolicyRevision: state.directPolicyRevision,
                recipientHasReplied: policy.sender.userID == state.lower ? state.higherReplied : state.lowerReplied)
        }

        mutating func committed(commands: [MessageSendOperationCommand], results: [RoomMessagingResult], token: RoomActivationToken) {
            if results.contains(where: {
                if case .sendOperation(.receipt(let receipt)) = $0 {
                    return receipt.outcome == .rejected(.directPolicyDenied)
                }
                return false
            }) {
                // A private restriction hint may have advanced the timeline
                // without advancing the public message sequence.
                invalidate(token); return
            }
            if var groupState = groupStates[token], commands.count == results.count {
                for result in results {
                    guard case .sendOperation(.receipt(let receipt)) = result,
                          case .accepted(let accepted) = receipt.outcome,
                          let sequence = Int64(exactly: accepted.roomSequence),
                          sequence > groupState.roomSequence else { continue }
                    let delta = sequence - groupState.roomSequence
                    guard groupState.timelineSequence <= Int64.max - delta else {
                        invalidate(token); return
                    }
                    groupState.roomSequence = sequence
                    groupState.timelineSequence += delta
                }
                groupStates[token] = groupState
                return
            }
            guard commands.count == results.count, var state = states[token] else { return }
            for (command, result) in zip(commands, results) {
                guard case .sendOperation(.receipt(let receipt)) = result, case .accepted(let accepted) = receipt.outcome else { continue }
                guard let sequence = Int64(exactly: accepted.roomSequence), sequence > state.roomSequence else { continue }
                let delta = sequence - state.roomSequence
                guard state.timelineSequence <= Int64.max - delta else {
                    invalidate(token); return
                }
                state.roomSequence = sequence
                state.timelineSequence += delta
                if command.command.senderUserID.uuidValue == state.lower {
                    if !state.lowerReplied { state.directPolicyRevision += 1 }
                    state.lowerReplied = true; state.lowerVisible = true; state.lowerCanSend = true
                } else if command.command.senderUserID.uuidValue == state.higher {
                    if !state.higherReplied { state.directPolicyRevision += 1 }
                    state.higherReplied = true; state.higherVisible = true; state.higherCanSend = true
                }
            }
            states[token] = state
            #if VolatileSendBenchmark
            DirectRoomSendAcceptanceMemory.rememberFixture(token, state)
            #endif
        }

        /// Writes outside the runtime-state append can change private timeline facts. Keep immutable
        /// membership/reply eligibility for preparation, but reload cursors before
        /// a later optimized write. These facts never authorize persistence alone.
        mutating func invalidateCursor(_ token: RoomActivationToken) {
            if var groupState = groupStates[token] {
                groupState.cursorIsValid = false
                groupStates[token] = groupState
            }
            guard var state = states[token] else { return }
            state.cursorIsValid = false; states[token] = state
        }

        mutating func invalidate(_ token: RoomActivationToken) {
            initializedGroups.remove(token)
            states.removeValue(forKey: token); groupStates.removeValue(forKey: token); loads.removeValue(forKey: token); policies.removeValue(forKey: token)
            order.remove(token)
        }

    }

    package struct GroupState: Decodable, Sendable {
        var cursorIsValid = true
        let membershipRevision: Int64
        let frozenAt: Date?
        var roomSequence: Int64
        var timelineSequence: Int64
        let roomShardID: String
        let capacityProfileID: String
        let capacityClass: GroupCapacityClass
        enum CodingKeys: String, CodingKey {
            case membershipRevision = "membership_revision", frozenAt = "frozen_at"
            case roomSequence = "room_sequence", timelineSequence = "timeline_sequence"
            case roomShardID = "room_shard_id", capacityProfileID = "capacity_profile_id", capacityClass = "capacity_class"
        }
    }

    struct State: Decodable, Sendable {
        var cursorIsValid = true
        let membershipRevision: Int64
        let frozenAt: Date?
        var roomSequence: Int64
        var timelineSequence: Int64
        let roomShardID: String
        let capacityProfileID: String
        let capacityClass: GroupCapacityClass
        var directPolicyRevision: Int64
        let lower: UUID
        let higher: UUID
        var lowerReplied: Bool
        var higherReplied: Bool
        var lowerVisible: Bool
        var higherVisible: Bool
        var lowerCanSend: Bool?
        var higherCanSend: Bool?
        let members: Int
        let totalMembers: Int
        let lowerMute: Date?
        let higherMute: Date?
        enum CodingKeys: String, CodingKey {
            case membershipRevision = "membership_revision", frozenAt = "frozen_at"
            case roomSequence = "room_sequence", timelineSequence = "timeline_sequence"
            case roomShardID = "room_shard_id", capacityProfileID = "capacity_profile_id", capacityClass = "capacity_class"
            case directPolicyRevision = "direct_policy_revision"
            case lower = "lower_user_id", higher = "higher_user_id"
            case lowerReplied = "lower_has_replied", higherReplied = "higher_has_replied"
            case lowerVisible = "lower_profile_visible_to_higher", higherVisible = "higher_profile_visible_to_lower"
            case lowerCanSend = "lower_can_send", higherCanSend = "higher_can_send"
            case members, totalMembers = "total_members", lowerMute = "lower_mute", higherMute = "higher_mute"
        }
    }
}
