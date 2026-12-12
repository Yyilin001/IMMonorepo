import Foundation
import GRDB
import IMCore

public struct RoomRecoveryWork: Equatable, Sendable {
    public let scope: RoomRecoveryScope
    public let roomID: RoomID
    public let requestRevision: UUID
    public let targetHead: UInt64
    public let requiresState: Bool
    public let requiresSummary: Bool
    public let priority: Int
    public let enqueuedAt: Date
    let personalGeneration: UInt64?
    let membershipFence: RoomRecoveryMembershipFence?
    let stateFence: RoomSynchronizationState?
    let summaryOnly: Bool
}

struct RoomRecoveryMembershipFence: Equatable, Sendable {
    let revision: Int64
    let source: String
    let isMember: Bool
}

extension GRDBLocalSyncStore {
    /// The engine alternates priority batches with oldest-first batches. Both
    /// queries retain a stable room tie-breaker and exclude retry-delayed work.
    public func roomRecoveryWork(scope: RoomRecoveryScope, limit: Int, oldestFirst: Bool,
                                  now: Date) async throws -> [RoomRecoveryWork] {
        guard (1...100).contains(limit), now.timeIntervalSince1970.isFinite else {
            throw RoomRecoveryPersistenceError.invalidWork
        }
        return try await databasePool.read { db in
            _ = try Self.requireRoomRecoveryScope(scope, db: db)
            let personalGeneration = try Self.readCursor(db)?.generation
            let order = oldestFirst ? "w.last_served_order, w.enqueued_at, w.room_id" : "w.priority DESC, w.last_served_order, w.enqueued_at, w.room_id"
            return try Row.fetchAll(try db.cachedStatement(sql: """
                SELECT w.*, EXISTS(
                    SELECT 1 FROM room_profile_projections AS p
                    WHERE p.room_id = w.room_id AND p.capacity_class = 'large'
                      AND w.tail_target <= COALESCE((SELECT applied_room_sequence FROM group_event_cursors WHERE room_id=w.room_id), 0)
                ) AS summary_only
                FROM room_recovery_work AS w
                WHERE w.next_attempt_at <= ?
                ORDER BY \(order) LIMIT ?
                """),
                arguments: [now.timeIntervalSince1970, limit]).map { row in
                    try Self.validateRecoveryWorkValues(row)
                    guard let revision = UUID(uuidString: row["request_revision"]) else { throw RoomRecoveryPersistenceError.invalidWork }
                    let room = try RoomID(row["room_id"] as String)
                    return .init(scope: scope, roomID: room, requestRevision: revision,
                        targetHead: UInt64(try Self.recoveryInteger(row, "target_head")), requiresState: row["requires_state"], requiresSummary: row["requires_summary"],
                        priority: row["priority"], enqueuedAt: .init(timeIntervalSince1970: row["enqueued_at"]),
                        personalGeneration: personalGeneration,
                        membershipFence: try Self.readRecoveryMembershipFence(roomID: room, db: db),
                        stateFence: try Self.readRoomSynchronizationState(roomID: room, db: db),
                        summaryOnly: row["summary_only"])
                }
        }
    }

    public func roomSynchronizationState(roomID: RoomID, scope: RoomRecoveryScope) async throws -> RoomSynchronizationState? {
        try await databasePool.read { db in
            _ = try Self.requireRoomRecoveryScope(scope, db: db)
            guard let state = try Self.readRoomSynchronizationState(roomID: roomID, db: db),
                  try Self.roomRecoveryMembershipAllows(state, db: db) else { return nil }
            return state
        }
    }

    /// Persist the whole version vector. Updating the task uses its captured
    /// revision, so a notification received during this read remains pending.
    public func commitRoomRecoveryState(_ state: RoomSynchronizationState, work: RoomRecoveryWork,
                                          now: Date) async throws -> RoomStateDisposition {
        try await databasePool.write { db in try Self.commitRecoveryState(state, work: work, now: now, db: db) }
    }

    /// A bounded network result commits atomically. Hot SQL uses the connection
    /// statement cache to avoid recompiling visibility triggers for every room.
    /// Each room retains its own
    /// request revision, generation and authorization checks inside the write.
    func commitRoomRecoveryStates(_ states: [(state: RoomSynchronizationState, work: RoomRecoveryWork)],
                                  now: Date) async throws -> [RoomID: RoomStateDisposition] {
        guard (1...100).contains(states.count), Set(states.map { $0.work.roomID }).count == states.count else {
            throw RoomRecoveryPersistenceError.invalidWork
        }
        return try await databasePool.write { db in
            var dispositions: [RoomID: RoomStateDisposition] = [:]
            dispositions.reserveCapacity(states.count)
            for item in states {
                try Task.checkCancellation()
                dispositions[item.work.roomID] = try Self.commitRecoveryState(item.state, work: item.work, now: now, db: db)
            }
            return dispositions
        }
    }

    private static func commitRecoveryState(_ state: RoomSynchronizationState, work: RoomRecoveryWork,
                                           now: Date, db: Database) throws -> RoomStateDisposition {
        guard state.roomID == work.roomID, now.timeIntervalSince1970.isFinite else { throw RoomRecoveryPersistenceError.invalidWork }
        _ = try Self.requireRoomRecoveryWorkScope(work, db: db)
        try Self.requireProjectionWritesUnfenced(db: db)
        try Self.validateStoredRecoveryWork(roomID: work.roomID, db: db)
        guard try Self.roomRecoveryMembershipAllows(state, db: db) else { throw RoomRecoveryPersistenceError.staleMembership }
        let previous = try Self.readRoomSynchronizationState(roomID: state.roomID, db: db)
        let disposition = try previous.map { try state.disposition(replacing: $0) } ?? .advance
        guard disposition == .advance || disposition == .unchanged else {
            try db.cachedStatement(sql: "UPDATE room_recovery_work SET requires_state = 1 WHERE room_id = ? AND request_revision = ?").execute(
                arguments: [work.roomID.rawValue, work.requestRevision.uuidString])
            try Self.recordRoomRecoveryService(work, db: db)
            return disposition
        }
        // The state write itself can invalidate a cached summary and its
        // trigger renews the work revision. That transaction-local change
        // must not force a second identical authoritative state read.
        // A newer request committed while network I/O was in flight still
        // retains its fence and cannot be completed by this older response.
        let ownsRequest = try Bool.fetchOne(try db.cachedStatement(sql: "SELECT request_revision = ? FROM room_recovery_work WHERE room_id = ?"),
            arguments: [work.requestRevision.uuidString, work.roomID.rawValue]) == true
        try db.cachedStatement(sql: """
            INSERT INTO room_sync_states VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(room_id) DO UPDATE SET owner_epoch = excluded.owner_epoch,
                membership_revision = excluded.membership_revision, head = excluded.head,
                trimmed_through = excluded.trimmed_through, read_through = excluded.read_through,
                latest_own_sequence = excluded.latest_own_sequence, unread_count = excluded.unread_count, checked_at = excluded.checked_at
            """).execute(arguments: [state.roomID.rawValue, Int64(state.ownerEpoch), Int64(state.viewerMembershipRevision),
                Int64(state.head), Int64(state.trimmedThrough), Int64(state.readThrough), Int64(state.latestOwnMessageSequence),
                Int64(state.unreadCount), now.timeIntervalSince1970])
        try db.cachedStatement(sql: """
            UPDATE room_recovery_work SET target_head = MAX(target_head, ?),
                requires_state = CASE WHEN target_head <= ?
                    AND COALESCE(directory_membership_revision, 0) <= ?
                    AND COALESCE(directory_owner_epoch, 0) <= ? THEN 0 ELSE 1 END
            WHERE room_id = ? AND (request_revision = ? OR ?)
            """).execute(arguments: [Int64(state.head), Int64(state.head), Int64(state.viewerMembershipRevision),
                Int64(state.ownerEpoch), work.roomID.rawValue, work.requestRevision.uuidString, ownsRequest])
        return disposition
    }

    /// An explicit unavailable result may end this request, but not a newer
    /// request or a membership/state observation committed while it was in flight.
    public func commitRoomRecoveryUnavailable(_ work: RoomRecoveryWork) async throws -> Bool {
        try await databasePool.write { db in
            _ = try Self.requireRoomRecoveryWorkScope(work, db: db)
            try Self.requireProjectionWritesUnfenced(db: db)
            guard try Self.readRecoveryMembershipFence(roomID: work.roomID, db: db) == work.membershipFence,
                  try Self.readRoomSynchronizationState(roomID: work.roomID, db: db) == work.stateFence else { return false }
            try db.cachedStatement(sql: "DELETE FROM room_recovery_work WHERE room_id = ? AND request_revision = ?").execute(
                arguments: [work.roomID.rawValue, work.requestRevision.uuidString])
            guard db.changesCount == 1 else { return false }
            try db.cachedStatement(sql: "DELETE FROM room_sync_states WHERE room_id = ?").execute(arguments: [work.roomID.rawValue])
            try Self.markRoomEventUnauthorized(roomID: work.roomID, db: db)
            return true
        }
    }

    private static func readRecoveryMembershipFence(roomID: RoomID, db: Database) throws -> RoomRecoveryMembershipFence? {
        guard let row = try Row.fetchOne(try db.cachedStatement(sql: "SELECT membership_revision, source_event_id, is_member FROM room_membership_states WHERE room_id = ?"),
            arguments: [roomID.rawValue]) else { return nil }
        return .init(revision: try recoveryInteger(row, "membership_revision"), source: row["source_event_id"], isMember: row["is_member"])
    }

    public func retryRoomRecoveryWork(_ work: RoomRecoveryWork, at date: Date) async throws {
        guard date.timeIntervalSince1970.isFinite else { throw RoomRecoveryPersistenceError.invalidWork }
        try await databasePool.write { db in
            _ = try Self.requireRoomRecoveryWorkScope(work, db: db)
            // Validate the matching request before overwriting its retry time.
            // A stale request still leaves a newer pending request untouched.
            if let row = try Row.fetchOne(try db.cachedStatement(sql: "SELECT * FROM room_recovery_work WHERE room_id = ? AND request_revision = ?"),
                arguments: [work.roomID.rawValue, work.requestRevision.uuidString]) {
                try Self.validateRecoveryWorkValues(row)
            }
            try db.cachedStatement(sql: "UPDATE room_recovery_work SET next_attempt_at = ? WHERE room_id = ? AND request_revision = ?").execute(
                arguments: [date.timeIntervalSince1970, work.roomID.rawValue, work.requestRevision.uuidString])
            if db.changesCount == 1 { try Self.recordRoomRecoveryService(work, db: db) }
        }
    }

    /// This helper is also used inside the room-page transaction. A summary or
    /// state response never advances the content cursor to satisfy completion.
    static func finishRoomRecoveryWork(_ work: RoomRecoveryWork, db: Database) throws -> Bool {
        _ = try requireRoomRecoveryWorkScope(work, db: db)
        guard let state = try readRoomSynchronizationState(roomID: work.roomID, db: db),
              try roomRecoveryMembershipAllows(state, db: db) else { return false }
        try validateStoredRecoveryWork(roomID: work.roomID, db: db)
        if let cursor = try Row.fetchOne(try db.cachedStatement(sql: "SELECT applied_room_sequence FROM group_event_cursors WHERE room_id = ?"), arguments: [work.roomID.rawValue]) {
            _ = try recoveryInteger(cursor, "applied_room_sequence")
        }
        try db.cachedStatement(sql: """
            DELETE FROM room_recovery_work WHERE room_id = ? AND request_revision = ? AND requires_state = 0 AND requires_summary = 0
                AND (
                    target_head <= COALESCE((SELECT applied_room_sequence FROM group_event_cursors WHERE room_id = ?), 0)
                    OR EXISTS (
                        SELECT 1 FROM room_profile_projections
                        WHERE room_id = ? AND capacity_class = 'large'
                          AND room_recovery_work.tail_target <= COALESCE((SELECT applied_room_sequence
                              FROM group_event_cursors WHERE room_id=room_recovery_work.room_id), 0)
                    )
                )
            """).execute(arguments: [work.roomID.rawValue, work.requestRevision.uuidString, work.roomID.rawValue, work.roomID.rawValue])
        return db.changesCount == 1
    }

    public func finishRoomRecoveryWork(_ work: RoomRecoveryWork) async throws -> Bool {
        try await databasePool.write { try Self.finishRoomRecoveryWork(work, db: $0) }
    }

    func finishRoomRecoveryWorks(_ work: [RoomRecoveryWork]) async throws -> Set<RoomID> {
        guard work.count <= 100, Set(work.map(\.roomID)).count == work.count else { throw RoomRecoveryPersistenceError.invalidWork }
        guard !work.isEmpty else { return [] }
        return try await databasePool.write { db in
            var finished = Set<RoomID>()
            for item in work {
                try Task.checkCancellation()
                if try Self.finishRoomRecoveryWork(item, db: db) { finished.insert(item.roomID) }
            }
            return finished
        }
    }

    /// Scheduling progress is independent of acknowledgment. A new target for
    /// the same room retains its turn history, even if it arrived during I/O.
    static func recordRoomRecoveryService(_ work: RoomRecoveryWork, db: Database) throws {
        let scan = try requireRoomRecoveryWorkScope(work, db: db)
        guard try Bool.fetchOne(try db.cachedStatement(sql: "SELECT EXISTS(SELECT 1 FROM room_recovery_work WHERE room_id = ?)"),
            arguments: [work.roomID.rawValue]) == true else { return }
        try validateStoredRecoveryWork(roomID: work.roomID, db: db)
        let sequence = try recoveryInteger(scan, "service_sequence")
        guard sequence < Int64.max else { throw RoomRecoveryPersistenceError.invalidWork }
        try db.cachedStatement(sql: "UPDATE room_recovery_scan SET service_sequence = ? WHERE singleton = 1").execute(arguments: [sequence + 1])
        try db.cachedStatement(sql: "UPDATE room_recovery_work SET last_served_order = ? WHERE room_id = ?").execute(
            arguments: [sequence + 1, work.roomID.rawValue])
    }

    /// Every result belongs to the personal-stream generation that issued it.
    /// Keep this check in the same transaction as the resulting mutation.
    static func requireRoomRecoveryWorkScope(_ work: RoomRecoveryWork, db: Database) throws -> Row {
        let scan = try requireRoomRecoveryScope(work.scope, db: db)
        guard try readCursor(db)?.generation == work.personalGeneration else {
            throw RoomRecoveryPersistenceError.staleScope
        }
        return scan
    }

    static func requireRoomRecoveryPageAuthorization(_ work: RoomRecoveryWork, db: Database) throws {
        _ = try requireRoomRecoveryWorkScope(work, db: db)
        // Body responses belong to the authorization observed before their
        // request. A newly joined membership or owner must not authorize an
        // older response. Head/read progress may advance within that identity.
        guard let captured = work.stateFence,
              let state = try readRoomSynchronizationState(roomID: work.roomID, db: db),
              captured.ownerEpoch == state.ownerEpoch,
              captured.viewerMembershipRevision == state.viewerMembershipRevision,
              try readRecoveryMembershipFence(roomID: work.roomID, db: db) == work.membershipFence,
              try roomRecoveryMembershipAllows(state, db: db) else { throw RoomRecoveryPersistenceError.staleMembership }
    }

    private static func roomRecoveryMembershipAllows(_ state: RoomSynchronizationState, db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(try db.cachedStatement(sql: "SELECT membership_revision, is_member FROM room_membership_states WHERE room_id = ?"),
            arguments: [state.roomID.rawValue]) else { return true }
        let revision = try recoveryInteger(row, "membership_revision")
        return revision < Int64(state.viewerMembershipRevision)
            || (revision == Int64(state.viewerMembershipRevision) && (row["is_member"] as Bool))
    }

    // SQLite affinity and CHECK(value >= 0) do not guarantee integer storage.
    // Reject malformed persisted values before converting or incrementing them.
    static func validateRecoveryWorkValues(_ row: Row) throws {
        for column in ["enqueued_at", "next_attempt_at"] {
            _ = try recoveryTimestamp(row, column)
        }
        _ = try recoveryInteger(row, "target_head")
        _ = try recoveryInteger(row, "tail_target")
        _ = try recoveryInteger(row, "last_served_order")
        guard try recoveryInteger(row, "priority") <= 2 else { throw RoomRecoveryPersistenceError.invalidWork }
        for column in ["directory_membership_revision", "directory_owner_epoch"] {
            let value: DatabaseValue = row[column]
            if value.isNull { continue }
            _ = try recoveryInteger(row, column)
        }
    }

    static func validateStoredRecoveryWork(roomID: RoomID, db: Database) throws {
        if let row = try Row.fetchOne(try db.cachedStatement(sql: "SELECT * FROM room_recovery_work WHERE room_id = ?"), arguments: [roomID.rawValue]) {
            try validateRecoveryWorkValues(row)
        }
    }

    static func recoveryTimestamp(_ row: Row, _ column: String) throws -> Double {
        let value: DatabaseValue = row[column]
        switch value.storage {
        case .int64(let seconds): return Double(seconds)
        case .double(let seconds) where seconds.isFinite: return seconds
        default: throw RoomRecoveryPersistenceError.invalidWork
        }
    }

    static func recoveryInteger(_ row: Row, _ column: String) throws -> Int64 {
        let value: DatabaseValue = row[column]
        guard case .int64(let integer) = value.storage, integer >= 0 else {
            throw RoomRecoveryPersistenceError.invalidWork
        }
        return integer
    }

    private static func readRoomSynchronizationState(roomID: RoomID, db: Database) throws -> RoomSynchronizationState? {
        guard let row = try Row.fetchOne(try db.cachedStatement(sql: "SELECT * FROM room_sync_states WHERE room_id = ?"), arguments: [roomID.rawValue]) else { return nil }
        return try .init(roomID: roomID, ownerEpoch: UInt64(try recoveryInteger(row, "owner_epoch")),
            viewerMembershipRevision: UInt64(try recoveryInteger(row, "membership_revision")), head: UInt64(try recoveryInteger(row, "head")),
            trimmedThrough: UInt64(try recoveryInteger(row, "trimmed_through")), readThrough: UInt64(try recoveryInteger(row, "read_through")),
            latestOwnMessageSequence: UInt64(try recoveryInteger(row, "latest_own_sequence")),
            unreadCount: UInt64(try recoveryInteger(row, "unread_count")))
    }
}
