import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

extension GRDBLocalSyncStore {
    public func groupEventCursor(roomID: RoomID) throws -> UInt64 {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT applied_room_sequence FROM group_event_cursors WHERE room_id = ?",
                arguments: [roomID.rawValue]
            ) else { return 0 }
            return try Self.storageUnsigned(row, column: "applied_room_sequence")
        }
    }

    /// Only the room-page apply transaction's durable cursor is progress evidence.
    /// Projection maxima and directory/latest-visible heads cannot replace it.
    /// An unresolved trimmed-history gap is deliberately not advertised as C.
    public func roomProgressAppliedSequence(roomID: RoomID) throws -> UInt64? {
        try databasePool.read { db in
            if try Bool.fetchOne(db, sql: "SELECT activation_prepared FROM snapshot_import LIMIT 1") == true { return nil }
            guard let row = try Row.fetchOne(db, sql: """
                SELECT cursor.applied_room_sequence
                FROM group_event_cursors AS cursor
                WHERE cursor.room_id = ? AND cursor.history_incomplete = 0
                  AND NOT EXISTS (SELECT 1 FROM room_membership_states WHERE room_id = cursor.room_id AND is_member = 0)
                  AND NOT EXISTS (SELECT 1 FROM room_profile_projections WHERE room_id = cursor.room_id AND is_group_event_authorized = 0)
                  AND NOT EXISTS (SELECT 1 FROM room_event_authorizations WHERE room_id = cursor.room_id AND is_authorized = 0)
                """, arguments: [roomID.rawValue]) else { return nil }
            return try Self.storageUnsigned(row, column: "applied_room_sequence")
        }
    }

    /// 该房间在服务端被裁剪掉的历史下界。
    ///
    /// - Parameter roomID: 目标房间。
    /// - Returns: 已裁剪的历史下界；零表示从未裁剪。
    /// - Throws: 本地读取失败时抛出。
    public func roomLogTrimmedThroughSequence(roomID: RoomID) throws -> UInt64 {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT log_trimmed_through_room_sequence FROM group_event_cursors WHERE room_id = ?",
                arguments: [roomID.rawValue]
            ) else { return 0 }
            return try Self.storageUnsigned(row, column: "log_trimmed_through_room_sequence")
        }
    }

    /// 本地是否已确认该房间缺失历史。
    ///
    /// 标记在"本页之前本地序号低于服务端裁剪下界"的那一刻置位并永久保留：那段历史已经
    /// 被服务端删除，不可能再补齐，界面必须显式告知用户，而不是假装历史完整。
    ///
    /// - Parameter roomID: 目标房间。
    /// - Returns: 缺失历史时为 `true`。
    /// - Throws: 本地读取失败时抛出。
    public func roomLogHistoryIsIncomplete(roomID: RoomID) throws -> Bool {
        try databasePool.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT history_incomplete FROM group_event_cursors WHERE room_id = ?",
                arguments: [roomID.rawValue]
            ) ?? false
        }
    }

    public func knownRoomLogRoomIDs(after roomID: RoomID?, limit: Int) throws -> [RoomID] {
        try roomLogRoomIDs(after: roomID, limit: limit)
    }

    private func roomLogRoomIDs(after roomID: RoomID?, limit: Int) throws -> [RoomID] {
        precondition(limit > 0 && limit <= 10_001)
        return try databasePool.read { db in
            let rawRoomIDs = try String.fetchAll(
                db,
                sql: """
                    WITH room_log_rooms AS (
                        SELECT room_id
                        FROM room_profile_projections
                        WHERE is_group_event_authorized = 1
                        UNION
                        SELECT direct.room_id
                        FROM (
                            SELECT room_id FROM direct_room_profile_projections
                            UNION
                            SELECT room_id FROM direct_room_identities
                        ) AS direct
                        LEFT JOIN room_event_authorizations AS authorization
                          ON authorization.room_id = direct.room_id
                        WHERE COALESCE(authorization.is_authorized, 1) = 1
                    )
                    SELECT room_id
                    FROM room_log_rooms
                    WHERE (? IS NULL OR room_id > ?)
                    ORDER BY room_id ASC
                    LIMIT ?
                    """,
                arguments: [roomID?.rawValue, roomID?.rawValue, limit]
            )
            return try rawRoomIDs.map(RoomID.init)
        }
    }

    /// Local presentation needs positive retained room authority and no explicit
    /// membership/room denial. Cached titles, messages or identities alone do not override a denial.
    public func roomAllowsLocalRead(roomID: RoomID) throws -> Bool {
        try databasePool.read { try Self.roomAllowsLocalRead(roomID: roomID, db: $0) }
    }

    static func roomAllowsLocalRead(roomID: RoomID, db: Database) throws -> Bool {
        if try Bool.fetchOne(db, sql: "SELECT is_member = 0 FROM room_membership_states WHERE room_id = ?", arguments: [roomID.rawValue]) == true { return false }
        if try Bool.fetchOne(db, sql: "SELECT is_authorized = 0 FROM room_event_authorizations WHERE room_id = ?", arguments: [roomID.rawValue]) == true { return false }
        if let authorized = try Bool.fetchOne(db, sql: "SELECT is_group_event_authorized FROM room_profile_projections WHERE room_id = ?", arguments: [roomID.rawValue]) { return authorized }
        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM direct_room_identities WHERE room_id = ? UNION ALL SELECT 1 FROM direct_room_profile_projections WHERE room_id = ?)", arguments: [roomID.rawValue, roomID.rawValue]) == true
    }

    public func isKnownRoomLogRoom(roomID: RoomID) throws -> Bool {
        try databasePool.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                    SELECT EXISTS (
                        SELECT 1 FROM room_profile_projections
                        WHERE room_id = ? AND is_group_event_authorized = 1
                        UNION ALL
                        SELECT 1
                        FROM (
                            SELECT room_id FROM direct_room_profile_projections
                            UNION
                            SELECT room_id FROM direct_room_identities
                        ) AS direct
                        LEFT JOIN room_event_authorizations AS authorization
                          ON authorization.room_id = direct.room_id
                        WHERE direct.room_id = ? AND COALESCE(authorization.is_authorized, 1) = 1
                    )
                    """,
                arguments: [roomID.rawValue, roomID.rawValue]
            ) ?? false
        }
    }

    public func groupEventAccess(roomID: RoomID) throws -> ClientGroupEventAccess? {
        try databasePool.read { try Self.groupEventAccess(roomID: roomID, db: $0) }
    }

    static func groupEventAccess(roomID: RoomID, db: Database) throws -> ClientGroupEventAccess? {
        if let row = try Row.fetchOne(
            db,
            sql: "SELECT is_group_event_authorized FROM room_profile_projections WHERE room_id = ?",
            arguments: [roomID.rawValue]
        ) {
            return .init(
                isAuthorized: row["is_group_event_authorized"] as Bool
            )
        }
        if try Bool.fetchOne(db, sql: "SELECT is_member = 0 FROM room_membership_states WHERE room_id = ?", arguments: [roomID.rawValue]) == true {
            return .init(isAuthorized: false)
        }
        let directKnown = try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS (SELECT 1 FROM direct_room_profile_projections WHERE room_id = ? UNION ALL SELECT 1 FROM direct_room_identities WHERE room_id = ?)",
            arguments: [roomID.rawValue, roomID.rawValue]
        ) ?? false
        guard directKnown else { return nil }
        let authorized = try Bool.fetchOne(
            db,
            sql: "SELECT COALESCE((SELECT is_authorized FROM room_event_authorizations WHERE room_id = ?), 1)",
            arguments: [roomID.rawValue]
        ) ?? true
        return .init(isAuthorized: authorized)
    }

    public func roomAppliedRoomSequence(roomID: RoomID) throws -> UInt64 {
        try roomReadProgress(roomID: roomID).applied
    }

    /// The read decision must see the message frontier and metadata frontier in one snapshot.
    public func roomReadProgress(roomID: RoomID) throws -> (applied: UInt64, latestMessage: UInt64?) {
        try databasePool.read { db in
            // Sparse invalid-value indexes check every source without scanning valid history.
            // Both validation and indexed maxima share this statement's read snapshot.
            guard let row = try Row.fetchOne(db, sql: """
                SELECT CASE WHEN EXISTS (
                    SELECT room_id FROM group_event_cursors WHERE room_id = ? AND (typeof(applied_room_sequence) <> 'integer' OR applied_room_sequence < 0)
                    UNION ALL
                    SELECT room_id FROM group_events WHERE room_id = ? AND (typeof(room_sequence) <> 'integer' OR room_sequence < 1)
                    UNION ALL
                    SELECT room_id FROM message_projections WHERE room_id = ? AND (typeof(room_sequence) <> 'integer' OR room_sequence < 1)
                    UNION ALL
                    SELECT room_id FROM group_pinned_messages WHERE room_id = ? AND room_sequence IS NOT NULL AND (typeof(room_sequence) <> 'integer' OR room_sequence < 1)
                    UNION ALL
                    SELECT room_id FROM group_announcements WHERE room_id = ? AND room_sequence IS NOT NULL AND (typeof(room_sequence) <> 'integer' OR room_sequence < 1)
                    UNION ALL
                    SELECT room_id FROM group_role_policies WHERE room_id = ? AND room_sequence IS NOT NULL AND (typeof(room_sequence) <> 'integer' OR room_sequence < 1)
                    UNION ALL
                    SELECT room_id FROM group_member_roles WHERE room_id = ? AND (typeof(room_sequence) <> 'integer' OR room_sequence < 1)
                    UNION ALL
                    SELECT room_id FROM group_avatar_invalidations WHERE room_id = ? AND (typeof(room_sequence) <> 'integer' OR room_sequence < 1)
                    UNION ALL
                    SELECT room_id FROM group_nickname_invalidations WHERE room_id = ? AND (typeof(room_sequence) <> 'integer' OR room_sequence < 1)
                ) THEN NULL ELSE (
                    SELECT COALESCE(MAX(value), 0) FROM (
                        SELECT applied_room_sequence AS value FROM group_event_cursors WHERE room_id = ?
                        UNION ALL
                        SELECT MAX(room_sequence) AS value FROM group_events WHERE room_id = ?
                        UNION ALL
                        SELECT MAX(room_sequence) AS value FROM message_projections WHERE room_id = ?
                        UNION ALL
                        SELECT MAX(room_sequence) AS value FROM group_pinned_messages WHERE room_id = ?
                        UNION ALL
                        SELECT MAX(room_sequence) AS value FROM group_announcements WHERE room_id = ?
                        UNION ALL
                        SELECT MAX(room_sequence) AS value FROM group_role_policies WHERE room_id = ?
                        UNION ALL
                        SELECT MAX(room_sequence) AS value FROM group_member_roles WHERE room_id = ?
                        UNION ALL
                        SELECT MAX(room_sequence) AS value FROM group_avatar_invalidations WHERE room_id = ?
                        UNION ALL
                        SELECT MAX(room_sequence) AS value FROM group_nickname_invalidations WHERE room_id = ?
                    )
                ) END AS value
                """, arguments: StatementArguments(Array(repeating: roomID.rawValue, count: 18))) else {
                throw ClientSyncError.storageRangeExceeded
            }
            let latest = try Int64.fetchOne(db, sql: "SELECT MAX(room_sequence) FROM message_projections WHERE room_id=?",
                                          arguments: [roomID.rawValue])
            return (try Self.storageUnsigned(row, column: "value"), latest.flatMap(UInt64.init(exactly:)))
        }
    }

    public func markRoomEventUnauthorized(roomID: RoomID) throws {
        try databasePool.write { try Self.markRoomEventUnauthorized(roomID: roomID, db: $0) }
    }

    static func markRoomEventUnauthorized(roomID: RoomID, db: Database) throws {
        try Self.requireProjectionWritesUnfenced(db: db)
        try db.execute(sql: "DELETE FROM role_policy_recovery_requests WHERE room_id = ?", arguments: [roomID.rawValue])
        try db.execute(sql: "DELETE FROM group_role_policy_baselines WHERE room_id = ?", arguments: [roomID.rawValue])
        try db.execute(
            sql: "UPDATE room_profile_projections SET is_group_event_authorized = 0 WHERE room_id = ?",
            arguments: [roomID.rawValue]
        )
        try db.execute(
            sql: """
                INSERT INTO room_event_authorizations (room_id, is_authorized)
                SELECT ?, 0
                WHERE EXISTS (
                    SELECT 1 FROM direct_room_profile_projections WHERE room_id = ?
                    UNION ALL
                    SELECT 1 FROM direct_room_identities WHERE room_id = ?
                )
                ON CONFLICT(room_id) DO UPDATE SET is_authorized = excluded.is_authorized
                """,
            arguments: [roomID.rawValue, roomID.rawValue, roomID.rawValue]
        )
    }

    public func applyGroupEventPage(_ page: ClientGroupEventPage) throws -> UInt64 {
        try applyGroupEventPageReportingChanges(page).appliedThrough
    }

    public func applyGroupEventPageReportingChanges(_ page: ClientGroupEventPage) throws -> GroupEventPageCommit {
        try applyGroupEventPageReportingChanges(page, recoveryWork: nil)
    }

    /// Capture work again after committing state, before issuing the body request.
    public func applyRoomRecoveryPage(_ page: ClientGroupEventPage, work: RoomRecoveryWork) throws -> GroupEventPageCommit {
        guard page.roomID == work.roomID else { throw RoomRecoveryPersistenceError.invalidWork }
        return try applyGroupEventPageReportingChanges(page, recoveryWork: work)
    }

    /// All pages retain independent room order and authorization fences. Progress
    /// callbacks run only after this complete SQLite transaction has committed.
    func applyRoomRecoveryPages(_ items: [(page: ClientGroupEventPage, work: RoomRecoveryWork)]) async throws -> [RoomID: GroupEventPageCommit] {
        guard (1...16).contains(items.count), Set(items.map { $0.page.roomID }).count == items.count,
              items.allSatisfy({ $0.page.roomID == $0.work.roomID }) else { throw RoomRecoveryPersistenceError.invalidWork }
        return try await databasePool.write { db in
            var result: [RoomID: GroupEventPageCommit] = [:]
            for item in items {
                try Task.checkCancellation()
                result[item.page.roomID] = try Self.applyGroupEventPage(item.page, recoveryWork: item.work, db: db)
            }
            return result
        }
    }

    private func applyGroupEventPageReportingChanges(_ page: ClientGroupEventPage, recoveryWork: RoomRecoveryWork?) throws -> GroupEventPageCommit {
        try databasePool.write { db in try Self.applyGroupEventPage(page, recoveryWork: recoveryWork, db: db) }
    }

    private static func applyGroupEventPage(_ page: ClientGroupEventPage, recoveryWork: RoomRecoveryWork?, db: Database) throws -> GroupEventPageCommit {
        try Self.requireProjectionWritesUnfenced(db: db)
        if let recoveryWork { try Self.requireRoomRecoveryPageAuthorization(recoveryWork, db: db) }
        let cursorRow = try Row.fetchOne(try db.cachedStatement(sql: "SELECT applied_room_sequence, log_trimmed_through_room_sequence FROM group_event_cursors WHERE room_id = ?"),
            arguments: [page.roomID.rawValue]
        )
        let cursor = try cursorRow.map { try Self.storageUnsigned($0, column: "applied_room_sequence") } ?? 0
        if let cursorRow { _ = try Self.storageUnsigned(cursorRow, column: "log_trimmed_through_room_sequence") }
        guard page.nextRoomSequence >= cursor,
              zip(page.events, page.events.dropFirst()).allSatisfy({ $0.roomSequence < $1.roomSequence }),
              (page.events.last?.roomSequence ?? cursor) <= page.nextRoomSequence,
              !page.hasMore || page.nextRoomSequence > cursor
        else { throw ClientSyncError.invalidRecordOrdering }
        var insertedEvents = 0
        for event in page.events {
            if let existing = try Row.fetchOne(try db.cachedStatement(sql: "SELECT source_event_id, projection_kind, payload FROM group_events WHERE room_id = ? AND room_sequence = ?"),
                arguments: [page.roomID.rawValue, try Self.storageInteger(event.roomSequence)]
            ) {
                let sourceEventID: String = existing["source_event_id"]
                let projectionKind: String = existing["projection_kind"]
                let payload: Data = existing["payload"]
                guard sourceEventID == event.sourceEventID.rawValue, projectionKind == event.projectionKind, payload == event.payload else {
                    throw ClientSyncError.invalidRecordOrdering
                }
                continue
            }
            if event.roomSequence <= cursor {
                throw ClientSyncError.invalidRecordOrdering
            }
            let record = try ClientSyncRecord(sequence: event.roomSequence, sourceEventID: event.sourceEventID, projectionKind: event.projectionKind, payload: event.payload)
            try Self.applyRoomEventProjection(record, roomID: page.roomID, db: db)
            try db.cachedStatement(sql: "INSERT INTO group_events (room_id, room_sequence, source_event_id, projection_kind, payload) VALUES (?, ?, ?, ?, ?)").execute(
                arguments: [page.roomID.rawValue, try Self.storageInteger(event.roomSequence), event.sourceEventID.rawValue, event.projectionKind, event.payload]
            )
            insertedEvents += 1
        }
        var applied = page.nextRoomSequence
        if page.nextRoomSequence > 0 {
            try Self.subtractCoveredRangeFromGaps(
                roomID: page.roomID,
                coveredStart: 1,
                coveredEnd: page.nextRoomSequence,
                db: db
            )
            if let tail = try Row.fetchOne(db, sql: "SELECT * FROM room_event_tail_cursors WHERE room_id=?",
                                           arguments: [page.roomID.rawValue]),
               try Self.readRoomEventGaps(roomID: page.roomID, db: db).isEmpty {
                applied = max(applied, try Self.storageUnsigned(tail, column: "tail_applied_room_sequence"))
                try Self.retainTailCatchUp(roomID: page.roomID, through: applied,
                    target: Self.storageUnsigned(tail, column: "observed_head"), db: db)
                try db.execute(sql: "DELETE FROM room_event_tail_cursors WHERE room_id=?", arguments: [page.roomID.rawValue])
            }
        }
        // 缺口判定使用本事务开头验证过的游标：本页之前本地只应用到 cursor，
        // 服务端已裁剪至 trimmed；若它超过旧游标，两者之间就是永久缺口。
        let trimmedThrough = try Self.storageInteger(page.logTrimmedThroughRoomSequence)
        let hasGap = page.logTrimmedThroughRoomSequence > cursor
        try db.cachedStatement(sql: """
                INSERT INTO group_event_cursors
                    (room_id, applied_room_sequence, log_trimmed_through_room_sequence, history_incomplete)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(room_id) DO UPDATE SET
                    applied_room_sequence = excluded.applied_room_sequence,
                    -- 下界只增不减：服务端裁剪过的历史不会因为一次旧响应而"变完整"。
                    log_trimmed_through_room_sequence = MAX(
                        group_event_cursors.log_trimmed_through_room_sequence,
                        excluded.log_trimmed_through_room_sequence
                    ),
                    -- 缺口是永久的：标记一旦置位就保持置位。
                    history_incomplete = MAX(
                        group_event_cursors.history_incomplete,
                        excluded.history_incomplete
                    )
                """).execute(
            arguments: [
                page.roomID.rawValue,
                try Self.storageInteger(applied),
                trimmedThrough,
                hasGap ? 1 : 0
            ]
        )
        if let recoveryWork {
            if try !Self.finishRoomRecoveryWork(recoveryWork, db: db) {
                try Self.recordRoomRecoveryService(recoveryWork, db: db)
            }
        }
        return try .init(appliedThrough: applied, insertedEventCount: insertedEvents)
    }

    static func isRevokedRoomRecord(_ record: ClientSyncRecord, isRoomEvent: Bool, db: Database) throws -> Bool {
        guard record.projectionKind != "room", record.projectionKind != "membership" else { return false }
        let room: RoomID
        if isRoomEvent {
            guard let wire = try? ClientWirePayloadDecoder.decodeRoomPayload(record.payload),
                  let parsed = try? wire.requireRoomID() else { return false }
            room = parsed
        } else {
            guard let wire = try? ClientWirePayloadDecoder.decodePersonalPayload(record.payload),
                  let roomUUID = try? wire.scopeRoomUUID() else { return false }
            room = RoomID(uuid: roomUUID)
        }
        return try Bool.fetchOne(db, sql: "SELECT is_member = 0 FROM room_membership_states WHERE room_id = ?", arguments: [room.rawValue]) == true
    }

    static func applyRoomEventProjection(_ record: ClientSyncRecord, roomID: RoomID, db: Database) throws {
        guard ["message", "moderation", "room", "membership", "group_capability"].contains(record.projectionKind) else {
            throw ClientProjectionError.invalidMessagePayload
        }
        let wire = try ClientWirePayloadDecoder.decodeRoomPayload(record.payload)
        guard wire.projectionKind == record.projectionKind,
              (try? wire.requireRoomID()) == roomID
        else { throw ClientProjectionError.invalidMessagePayload }
        if try isRevokedRoomRecord(record, isRoomEvent: true, db: db) { return }
        switch record.projectionKind {
        case "message": try applyMessage(record, expectedRoomID: roomID, expectedRoomSequence: record.sequence, db: db)
        case "moderation": try applyModeration(record, expectedRoomID: roomID, db: db)
        case "room", "membership": try applyMembershipAwareRoomProjection(record, expectedRoomID: roomID, expectedRoomSequence: record.sequence, isRoomEvent: true, db: db)
        case "group_capability": try applyGroupCapability(record, expectedRoomSequence: record.sequence, expectedRoomID: roomID, db: db)
        default: throw ClientProjectionError.invalidMessagePayload
        }
    }

    /// 记录一次可重试的基线读取意图，但不修改消息、游标或发件箱。
    ///
    /// - Parameter roomID: 目标房间。
    /// - Returns: 本次恢复请求。
    /// - Throws: 数据库写入失败时抛出。
    public func requestRolePolicyBaseline(roomID: RoomID) throws -> RolePolicyRecoveryRequest {
        try databasePool.write { db in
            try Self.requireRolePolicyRecoveryReady(db: db)
            return try Self.enqueueRolePolicyRecovery(roomID: roomID, db: db)
        }
    }

    /// 供恢复运行器使用的有界发现。
    ///
    /// 已排队且仍然有效的请求会被排除，使后续分页能够覆盖其他房间。
    ///
    /// - Parameter limit: 本次最多补建的房间数。
    /// - Returns: 本次补建的请求数量。
    /// - Throws: 数据库读写失败时抛出。
    public func enqueueMissingRolePolicyBaselines(limit: Int = 32) throws -> Int {
        guard (1 ... 100).contains(limit) else { throw RolePolicyRecoveryError.invalidLimit }
        return try databasePool.write { db in
            try Self.requireRolePolicyRecoveryReady(db: db)
            guard try Self.boundRolePolicyRecoveryAccount(db: db) != nil else { throw RolePolicyRecoveryError.accountUnavailable }
            try db.execute(sql: """
                DELETE FROM role_policy_recovery_requests WHERE room_id IN (
                    SELECT request.room_id FROM role_policy_recovery_requests AS request
                    LEFT JOIN room_profile_projections AS room ON room.room_id = request.room_id AND room.is_group_event_authorized = 1
                    WHERE room.room_id IS NULL ORDER BY request.room_id LIMIT ?
                )
                """, arguments: [limit])
            let rooms = try String.fetchAll(db, sql: """
                SELECT room.room_id FROM room_profile_projections AS room
                LEFT JOIN group_role_policy_baselines AS baseline ON baseline.room_id = room.room_id
                LEFT JOIN role_policy_recovery_requests AS request ON request.room_id = room.room_id
                JOIN local_installation AS account ON account.singleton = 1
                WHERE room.is_group_event_authorized = 1
                  AND ((baseline.room_id IS NULL AND request.room_id IS NULL) OR request.membership_revision <> room.membership_revision
                       OR request.membership_source_event_id <> room.source_event_id
                       OR request.generation <> COALESCE((SELECT generation FROM sync_cursor WHERE singleton = 1), 1)
                       OR request.installation_binding <> account.binding OR request.user_id <> account.user_id)
                ORDER BY room.room_id LIMIT ?
                """, arguments: [limit])
            for room in rooms { _ = try Self.enqueueRolePolicyRecovery(roomID: .init(room), db: db) }
            return rooms.count
        }
    }

    public func pendingRolePolicyBaselineRequests(limit: Int = 32) throws -> [RolePolicyRecoveryRequest] {
        guard (1 ... 100).contains(limit) else { throw RolePolicyRecoveryError.invalidLimit }
        return try databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM role_policy_recovery_requests ORDER BY room_id LIMIT ?", arguments: [limit]).map(Self.decodeRolePolicyRecoveryRequest)
        }
    }

    public func dueRolePolicyBaselineRequests(at date: Date, limit: Int = 32) throws -> [RolePolicyRecoveryRequest] {
        guard (1 ... 100).contains(limit), date.timeIntervalSince1970.isFinite else { throw RolePolicyRecoveryError.invalidLimit }
        return try databasePool.read { db in
            try Self.requireRolePolicyRecoveryReady(db: db)
            return try Row.fetchAll(db, sql: "SELECT * FROM role_policy_recovery_requests WHERE state = 'pending' AND next_attempt_at <= ? ORDER BY next_attempt_at, room_id LIMIT ?", arguments: [date.timeIntervalSince1970, limit]).map(Self.decodeRolePolicyRecoveryRequest)
        }
    }

    public func resumeRolePolicyBaseline(roomID: RoomID) throws -> RolePolicyRecoveryRequest {
        try databasePool.write { db in
            try Self.requireRolePolicyRecoveryReady(db: db)
            try db.execute(sql: "DELETE FROM role_policy_recovery_requests WHERE room_id = ?", arguments: [roomID.rawValue])
            return try Self.enqueueRolePolicyRecovery(roomID: roomID, db: db)
        }
    }

    @discardableResult
    public func recordRolePolicyRecoveryFailure(_ disposition: RolePolicyRecoveryDisposition, for request: RolePolicyRecoveryRequest) throws -> Bool {
        try Task.checkCancellation()
        return try databasePool.write { db in
            try Self.requireRolePolicyRecoveryReady(db: db)
            guard try Self.matchesRolePolicyRecoveryRequest(request, db: db) else { return false }
            switch disposition {
            case .unauthorized:
                try db.execute(sql: "UPDATE room_profile_projections SET is_group_event_authorized = 0 WHERE room_id = ?", arguments: [request.roomID.rawValue])
                try db.execute(sql: "DELETE FROM group_role_policy_baselines WHERE room_id = ?", arguments: [request.roomID.rawValue])
                try db.execute(sql: "DELETE FROM role_policy_recovery_requests WHERE room_id = ?", arguments: [request.roomID.rawValue])
            case .pause:
                try db.execute(sql: "UPDATE role_policy_recovery_requests SET state = 'paused', attempt_count = MIN(attempt_count + 1, 2147483647) WHERE room_id = ?", arguments: [request.roomID.rawValue])
            case .retry(let date):
                guard date.timeIntervalSince1970.isFinite else { throw RolePolicyRecoveryError.invalidBaseline }
                try db.execute(sql: "UPDATE role_policy_recovery_requests SET next_attempt_at = ?, attempt_count = MIN(attempt_count + 1, 2147483647) WHERE room_id = ?", arguments: [date.timeIntervalSince1970, request.roomID.rawValue])
            }
            return true
        }
    }

    /// 保存基线读取结果。
    ///
    /// 返回 `false` 表示该请求已被取代或其本地栅栏已变化；此时不会改变任何状态，
    /// 恢复运行器可以重新发现一个新的请求。
    ///
    /// - Parameter baseline: 服务端返回的策略基线。
    /// - Parameter expected: 期望的当前请求。
    /// - Returns: 保存生效时为 `true`。
    /// - Throws: 数据库写入失败时抛出。
    @discardableResult
    public func completeRolePolicyBaseline(_ baseline: GroupRolePolicyBaseline, for request: RolePolicyRecoveryRequest) throws -> Bool {
        try Task.checkCancellation()
        return try databasePool.write { db in
            try Self.requireRolePolicyRecoveryReady(db: db)
            guard try Self.matchesRolePolicyRecoveryRequest(request, db: db) else { return false }
            guard baseline.roomID == request.roomID, baseline.membershipRevision >= UInt64(request.membershipRevision) else { throw RolePolicyRecoveryError.invalidBaseline }
            if let current = try Row.fetchOne(db, sql: "SELECT revision FROM group_permission_revisions WHERE room_id = ?", arguments: [request.roomID.rawValue]) {
                _ = try Self.rolePolicyInteger(current, column: "revision")
            }
            // Check observed roles before a revision equality predicate could hide corruption.
            for observed in try Row.fetchAll(db, sql: "SELECT revision, room_sequence FROM group_role_policies WHERE room_id = ?", arguments: [request.roomID.rawValue]) {
                _ = try Self.effectInteger(observed, "revision")
                _ = try Self.optionalEffectInteger(observed, "room_sequence")
            }
            let admin = try Self.encodeRolePolicyPermissions(baseline.adminPermissions)
            let member = try Self.encodeRolePolicyPermissions(baseline.memberPermissions)
            let revision = Int64(baseline.permissionRevision)
            let previous = try Row.fetchOne(db, sql: "SELECT * FROM group_role_policy_baselines WHERE room_id = ?", arguments: [request.roomID.rawValue])
            let previousRevision = try previous.map { try Self.rolePolicyInteger($0, column: "permission_revision") } ?? 0
            let previousMembership = try previous.map { try Self.rolePolicyInteger($0, column: "membership_revision") } ?? 0
            let previousSequence = try previous.map { try Self.rolePolicyInteger($0, column: "room_sequence", minimum: 0) } ?? 0
            if let previous, previousRevision == revision {
                guard (previous["admin_permissions"] as Data) == admin, (previous["member_permissions"] as Data) == member else { throw RolePolicyRecoveryError.invalidBaseline }
            }
            guard previousRevision <= revision else { return false }
            var replaceObservation = true
            if previous != nil, replaceObservation {
                let membership = Int64(baseline.membershipRevision)
                let sequence = Int64(baseline.roomSequence)
                if previousRevision == revision, membership <= previousMembership, sequence <= previousSequence {
                    replaceObservation = false
                } else {
                    guard membership >= previousMembership, sequence >= previousSequence else { throw RolePolicyRecoveryError.invalidBaseline }
                }
            }
            if replaceObservation {
                for (role, permissions) in [("admin", admin), ("member", member)] {
                    if let observed = try Data.fetchOne(db, sql: "SELECT permissions FROM group_role_policies WHERE room_id = ? AND role = ? AND revision = ?", arguments: [request.roomID.rawValue, role, revision]), observed != permissions {
                        throw RolePolicyRecoveryError.invalidBaseline
                    }
                }
                try db.execute(sql: """
                    INSERT INTO group_role_policy_baselines (room_id, permission_revision, membership_revision, room_sequence, admin_permissions, member_permissions)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(room_id) DO UPDATE SET permission_revision = excluded.permission_revision,
                        membership_revision = excluded.membership_revision,
                        room_sequence = excluded.room_sequence,
                        admin_permissions = excluded.admin_permissions, member_permissions = excluded.member_permissions
                    """, arguments: [request.roomID.rawValue, revision, Int64(baseline.membershipRevision), Int64(baseline.roomSequence), admin, member])
            }
            try db.execute(sql: "INSERT INTO group_permission_revisions (room_id, revision) VALUES (?, ?) ON CONFLICT(room_id) DO UPDATE SET revision = MAX(group_permission_revisions.revision, excluded.revision)", arguments: [request.roomID.rawValue, revision])
            try db.execute(sql: "DELETE FROM role_policy_recovery_requests WHERE room_id = ? AND request_id = ?", arguments: [request.roomID.rawValue, request.requestID.uuidString])
            return true
        }
    }

    private static func matchesRolePolicyRecoveryRequest(_ request: RolePolicyRecoveryRequest, db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM role_policy_recovery_requests WHERE room_id = ?", arguments: [request.roomID.rawValue]),
                  try Self.decodeRolePolicyRecoveryRequest(row) == request,
                  let account = try Self.boundRolePolicyRecoveryAccount(db: db),
                  account.binding == request.installationBinding, account.user == request.userID,
                  let room = try Row.fetchOne(db, sql: "SELECT * FROM room_profile_projections WHERE room_id = ? AND is_group_event_authorized = 1", arguments: [request.roomID.rawValue]),
                  (try rolePolicyInteger(room, column: "membership_revision")) == request.membershipRevision,
                  (room["source_event_id"] as String) == request.membershipSourceEventID,
                  (try Self.readCursor(db)?.generation ?? 1) == UInt64(request.generation)
            else { return false }
        return true
    }

    private static func requireRolePolicyRecoveryReady(db: Database) throws {
        try requireProjectionWritesUnfenced(db: db)
        if let cursor = try readCursor(db), cursor.state != .ready { throw ClientSyncError.resetPending }
    }

    private static func boundRolePolicyRecoveryAccount(db: Database) throws -> (binding: String, user: UserID)? {
        guard let row = try Row.fetchOne(db, sql: "SELECT binding, user_id FROM local_installation WHERE singleton = 1"),
              let user: String = row["user_id"] else { return nil }
        return (row["binding"], try UserID(user))
    }

    private static func enqueueRolePolicyRecovery(roomID: RoomID, db: Database) throws -> RolePolicyRecoveryRequest {
        guard let account = try boundRolePolicyRecoveryAccount(db: db) else { throw RolePolicyRecoveryError.accountUnavailable }
        guard let room = try Row.fetchOne(db, sql: "SELECT membership_revision, source_event_id FROM room_profile_projections WHERE room_id = ? AND is_group_event_authorized = 1", arguments: [roomID.rawValue]) else { throw RolePolicyRecoveryError.roomUnauthorized }
        let generation = try storageInteger(readCursor(db)?.generation ?? 1)
        let membership = try rolePolicyInteger(room, column: "membership_revision")
        let source: String = room["source_event_id"]
        if let row = try Row.fetchOne(db, sql: "SELECT * FROM role_policy_recovery_requests WHERE room_id = ?", arguments: [roomID.rawValue]) {
            let previous = try decodeRolePolicyRecoveryRequest(row)
            if previous.installationBinding == account.binding, previous.userID == account.user,
               previous.membershipRevision == membership, previous.membershipSourceEventID == source, previous.generation == generation { return previous }
        }
        let request = RolePolicyRecoveryRequest(roomID: roomID, requestID: UUID(), installationBinding: account.binding, userID: account.user, membershipRevision: membership, membershipSourceEventID: source, generation: generation, attemptCount: 0)
        try db.execute(sql: """
            INSERT INTO role_policy_recovery_requests (room_id, request_id, installation_binding, user_id, membership_revision, membership_source_event_id, generation)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(room_id) DO UPDATE SET request_id = excluded.request_id, installation_binding = excluded.installation_binding,
                user_id = excluded.user_id, membership_revision = excluded.membership_revision,
                membership_source_event_id = excluded.membership_source_event_id, generation = excluded.generation, attempt_count = 0, next_attempt_at = 0, state = 'pending'
            """, arguments: [roomID.rawValue, request.requestID.uuidString, account.binding, account.user.rawValue, membership, source, generation])
        return request
    }

    private static func rolePolicyInteger(_ row: Row, column: String, minimum: Int64 = 1) throws -> Int64 {
        let value: DatabaseValue = row[column]
        guard case .int64(let integer) = value.storage, integer >= minimum else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return integer
    }

    private static func decodeRolePolicyRecoveryRequest(_ row: Row) throws -> RolePolicyRecoveryRequest {
        let attemptValue: DatabaseValue = row["attempt_count"]
        let membershipValue: DatabaseValue = row["membership_revision"]
        let generationValue: DatabaseValue = row["generation"]
        guard case .int64(let attemptCount) = attemptValue.storage,
              case .int64(let membershipRevision) = membershipValue.storage,
              case .int64(let generation) = generationValue.storage,
              membershipRevision > 0, generation > 0,
              (0...Int64(Int32.max)).contains(attemptCount),
              let id = UUID(uuidString: row["request_id"] as String) else { throw ClientProjectionError.invalidMessagePayload }
        return try .init(roomID: .init(row["room_id"] as String), requestID: id, installationBinding: row["installation_binding"], userID: .init(row["user_id"] as String), membershipRevision: membershipRevision, membershipSourceEventID: row["membership_source_event_id"], generation: generation, attemptCount: Int(attemptCount))
    }

    private static func encodeRolePolicyPermissions(_ permissions: Set<GroupPermission>) throws -> Data {
        try JSONEncoder().encode(permissions.map(\.rawValue).sorted())
    }

    /// 读取房间的角色策略。
    ///
    /// 缺失角色在事件或一次完整的归属观测确立其取值之前保持未知状态；
    /// 基线不会凭空造出事件。
    ///
    /// - Parameter roomID: 目标房间。
    /// - Returns: 已知的角色策略列表。
    /// - Throws: 数据库读取失败时抛出。
    public func groupRolePolicies(roomID: RoomID) throws -> [ClientGroupRolePolicy] {
        try databasePool.read { try Self.readGroupRolePolicies(roomID: roomID, db: $0) }
    }

    public func groupRolePolicyState(roomID: RoomID) throws -> ClientGroupRolePolicyState {
        try databasePool.read { db in
            guard try Self.boundRolePolicyRecoveryAccount(db: db) != nil,
                  try Bool.fetchOne(db, sql: "SELECT is_group_event_authorized FROM room_profile_projections WHERE room_id = ?", arguments: [roomID.rawValue]) == true
            else { return .init(policies: [], recovery: .unavailable) }
            let policies = try Self.readGroupRolePolicies(roomID: roomID, db: db)
            if let cursor = try Self.readCursor(db), cursor.state != .ready {
                return .init(policies: policies, recovery: .waitingForSynchronization)
            }
            if let row = try Row.fetchOne(db, sql: "SELECT * FROM role_policy_recovery_requests WHERE room_id = ?", arguments: [roomID.rawValue]) {
                let request = try Self.decodeRolePolicyRecoveryRequest(row)
                guard try Self.matchesRolePolicyRecoveryRequest(request, db: db) else { return .init(policies: policies, recovery: .needed) }
                switch row["state"] as String {
                case "paused": return .init(policies: policies, recovery: .paused)
                case "pending": return .init(policies: policies, recovery: .pending(nextAttemptAt: .init(timeIntervalSince1970: row["next_attempt_at"] as Double)))
                default: throw ClientProjectionError.invalidMessagePayload
                }
            }
            let hasBaseline = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM group_role_policy_baselines WHERE room_id = ?)", arguments: [roomID.rawValue]) == true
            return .init(policies: policies, recovery: hasBaseline ? .ready : .needed)
        }
    }

    private static func readGroupRolePolicies(roomID: RoomID, db: Database) throws -> [ClientGroupRolePolicy] {
        if try Bool.fetchOne(db, sql: "SELECT is_group_event_authorized FROM room_profile_projections WHERE room_id = ?", arguments: [roomID.rawValue]) == false { return [] }
        let rows = try Row.fetchAll(db, sql: "SELECT * FROM group_role_policies WHERE room_id = ? ORDER BY role", arguments: [roomID.rawValue])
        let baseline = try Row.fetchOne(db, sql: "SELECT * FROM group_role_policy_baselines WHERE room_id = ?", arguments: [roomID.rawValue])
        if let baseline {
            _ = try rolePolicyInteger(baseline, column: "membership_revision")
            _ = try rolePolicyInteger(baseline, column: "room_sequence", minimum: 0)
        }
        let storedBaselineRevision = try baseline.map { try rolePolicyInteger($0, column: "permission_revision") }
        let revisionRow = try Row.fetchOne(db, sql: "SELECT revision FROM group_permission_revisions WHERE room_id = ?", arguments: [roomID.rawValue])
        let storedRevision = try revisionRow.map { try rolePolicyInteger($0, column: "revision") }
        for row in rows { _ = try rolePolicyInteger(row, column: "revision") }
        let baselineRevision = storedBaselineRevision ?? 0
        let revision = try Self.storageUnsigned(max(storedRevision ?? 1, baselineRevision))
        var observed = Dictionary(uniqueKeysWithValues: rows.map { ($0["role"] as String, $0) })
        var result: [ClientGroupRolePolicy] = []
        for role in [RoomMembershipRole.admin, .member] {
            let row = observed.removeValue(forKey: role.rawValue)
            let data: Data
            if let baseline, (try row.map { try rolePolicyInteger($0, column: "revision") } ?? 0) <= baselineRevision {
                data = baseline[role == .admin ? "admin_permissions" : "member_permissions"]
            } else if let row { data = row["permissions"] }
            else { continue }
            let names = try JSONDecoder().decode([String].self, from: data)
            let permissions = Set(names.compactMap(GroupPermission.init(rawValue:)))
            guard permissions.count == names.count else { throw ClientProjectionError.invalidMessagePayload }
            result.append(.init(roomID: roomID, role: role, permissions: permissions, revision: revision))
        }
        guard observed.isEmpty else { throw ClientProjectionError.invalidMessagePayload }
        return result
    }
}
