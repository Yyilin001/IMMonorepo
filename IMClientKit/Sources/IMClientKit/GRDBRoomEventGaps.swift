import Foundation
import GRDB
import IMCore

/// 本地尚未拉取的房间事件空洞闭区间 `[startSequence, endSequence]`。
public struct RoomEventGap: Equatable, Hashable, Sendable {
    public let startSequence: UInt64
    public let endSequence: UInt64

    public init(startSequence: UInt64, endSequence: UInt64) {
        precondition(startSequence > 0 && endSequence >= startSequence)
        self.startSequence = startSequence
        self.endSequence = endSequence
    }
}

/// 倒序尾部拉取响应的领域模型。
public struct ClientGroupEventTailPage: Equatable, Sendable {
    public let roomID: RoomID
    /// 按 `roomSequence` 升序排列，便于与正向事件共用投影逻辑。
    public let events: [ClientGroupEvent]
    public let oldestReturnedSequence: UInt64
    public let newestReturnedSequence: UInt64
    public let headRoomSequence: UInt64
    public let hasOlder: Bool
    public let logTrimmedThroughRoomSequence: UInt64

    public init(
        roomID: RoomID,
        events: [ClientGroupEvent],
        oldestReturnedSequence: UInt64,
        newestReturnedSequence: UInt64,
        headRoomSequence: UInt64,
        hasOlder: Bool,
        logTrimmedThroughRoomSequence: UInt64 = 0
    ) throws {
        guard headRoomSequence <= UInt64(Int64.max),
              logTrimmedThroughRoomSequence <= headRoomSequence,
              oldestReturnedSequence <= newestReturnedSequence, newestReturnedSequence <= headRoomSequence,
              (oldestReturnedSequence == 0) == (newestReturnedSequence == 0),
              oldestReturnedSequence > 0 || (events.isEmpty && !hasOlder),
              zip(events, events.dropFirst()).allSatisfy({ $0.roomSequence < $1.roomSequence }) else {
            throw ClientSyncError.invalidRecordOrdering
        }
        if let first = events.first, oldestReturnedSequence > 0, first.roomSequence < oldestReturnedSequence {
            throw ClientSyncError.invalidRecordOrdering
        }
        if let last = events.last, newestReturnedSequence > 0, last.roomSequence > newestReturnedSequence {
            throw ClientSyncError.invalidRecordOrdering
        }
        self.roomID = roomID
        self.events = events
        self.oldestReturnedSequence = oldestReturnedSequence
        self.newestReturnedSequence = newestReturnedSequence
        self.headRoomSequence = headRoomSequence
        self.hasOlder = hasOlder
        self.logTrimmedThroughRoomSequence = logTrimmedThroughRoomSequence
    }
}

/// 应用一页倒序尾部事件后的持久化结果。
public struct GroupEventTailApplyResult: Equatable, Sendable {
    public let appliedEventCount: Int
    public let remainingGaps: [RoomEventGap]
    public let appliedContinuousCursor: UInt64
    public let tailAppliedCursor: UInt64
    /// Largest observed head, including events not covered by this page.
    public let targetHead: UInt64
    public let historyIncomplete: Bool

    public init(
        appliedEventCount: Int,
        remainingGaps: [RoomEventGap],
        appliedContinuousCursor: UInt64,
        tailAppliedCursor: UInt64,
        historyIncomplete: Bool,
        targetHead: UInt64? = nil
    ) {
        self.appliedEventCount = appliedEventCount
        self.remainingGaps = remainingGaps
        self.appliedContinuousCursor = appliedContinuousCursor
        self.tailAppliedCursor = tailAppliedCursor
        self.targetHead = targetHead ?? tailAppliedCursor
        self.historyIncomplete = historyIncomplete
    }
}

extension GRDBLocalSyncStore {

    /// 读取指定房间当前未填平的空洞区间，按 `startSequence` 升序排列。
    public func roomEventGaps(roomID: RoomID) throws -> [RoomEventGap] {
        try databasePool.read { db in
            try Self.readRoomEventGaps(roomID: roomID, db: db)
        }
    }

    /// 读取指定房间的尾部已应用序号（存在空洞时高于连续游标，无空洞时为 0）。
    public func roomEventTailCursor(roomID: RoomID) throws -> UInt64 {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(
                try db.cachedStatement(sql: "SELECT tail_applied_room_sequence FROM room_event_tail_cursors WHERE room_id = ?"),
                arguments: [roomID.rawValue]
            ) else { return 0 }
            return try Self.storageUnsigned(row, column: "tail_applied_room_sequence")
        }
    }

    /// 读取指定房间面向用户的有效已应用序号：`max(连续游标, 尾部游标)`。
    ///
    /// 用于已读线推进（用户已看到最新一屏时允许推进已读），同时保持 `group_event_cursors`
    /// 仅在所有空洞填平后才推进的严格连续语义。
    public func effectiveAppliedRoomSequence(roomID: RoomID) throws -> UInt64? {
        try databasePool.read { db in
            let continuousRow = try Row.fetchOne(
                try db.cachedStatement(sql: "SELECT applied_room_sequence FROM group_event_cursors WHERE room_id = ?"),
                arguments: [roomID.rawValue]
            )
            let tailRow = try Row.fetchOne(
                try db.cachedStatement(sql: "SELECT tail_applied_room_sequence FROM room_event_tail_cursors WHERE room_id = ?"),
                arguments: [roomID.rawValue]
            )
            let continuous = try continuousRow.map { try Self.storageUnsigned($0, column: "applied_room_sequence") }
            let tail = try tailRow.map { try Self.storageUnsigned($0, column: "tail_applied_room_sequence") }
            switch (continuous, tail) {
            case let (c?, t?): return max(c, t)
            case let (c?, nil): return c
            case let (nil, t?): return t
            case (nil, nil): return nil
            }
        }
    }

    /// 在单个 SQLite 事务中原子应用一页倒序尾部事件，并维护空洞区间与历史裁剪不变量。
    public func applyGroupEventTailPage(_ page: ClientGroupEventTailPage) throws -> GroupEventTailApplyResult {
        try databasePool.write { db in
            try Self.requireProjectionWritesUnfenced(db: db)

            let cursorRow = try Row.fetchOne(
                try db.cachedStatement(sql: "SELECT applied_room_sequence, log_trimmed_through_room_sequence, history_incomplete FROM group_event_cursors WHERE room_id = ?"),
                arguments: [page.roomID.rawValue]
            )
            let continuousCursor = try cursorRow.map { try Self.storageUnsigned($0, column: "applied_room_sequence") } ?? 0
            let priorTrimmed = try cursorRow.map { try Self.storageUnsigned($0, column: "log_trimmed_through_room_sequence") } ?? 0
            let priorIncomplete = (cursorRow?["history_incomplete"] as Int64? ?? 0) != 0

            let priorTailRow = try Row.fetchOne(
                try db.cachedStatement(sql: "SELECT tail_applied_room_sequence, observed_head FROM room_event_tail_cursors WHERE room_id = ?"),
                arguments: [page.roomID.rawValue]
            )
            let priorTail = try priorTailRow.map { try Self.storageUnsigned($0, column: "tail_applied_room_sequence") } ?? 0
            let priorHead = try priorTailRow.map { try Self.storageUnsigned($0, column: "observed_head") } ?? 0

            var insertedEvents = 0
            for event in page.events {
                if let existing = try Row.fetchOne(
                    try db.cachedStatement(sql: "SELECT source_event_id, projection_kind, payload FROM group_events WHERE room_id = ? AND room_sequence = ?"),
                    arguments: [page.roomID.rawValue, try Self.storageInteger(event.roomSequence)]
                ) {
                    let sourceEventID: String = existing["source_event_id"]
                    let projectionKind: String = existing["projection_kind"]
                    let payload: Data = existing["payload"]
                    guard sourceEventID == event.sourceEventID.rawValue,
                          projectionKind == event.projectionKind,
                          payload == event.payload
                    else { throw ClientSyncError.invalidRecordOrdering }
                    continue
                }
                let record = try ClientSyncRecord(
                    sequence: event.roomSequence,
                    sourceEventID: event.sourceEventID,
                    projectionKind: event.projectionKind,
                    payload: event.payload
                )
                try Self.applyRoomEventProjection(record, roomID: page.roomID, db: db)
                try db.cachedStatement(sql: "INSERT INTO group_events (room_id, room_sequence, source_event_id, projection_kind, payload) VALUES (?, ?, ?, ?, ?)").execute(
                    arguments: [
                        page.roomID.rawValue,
                        try Self.storageInteger(event.roomSequence),
                        event.sourceEventID.rawValue,
                        event.projectionKind,
                        event.payload
                    ]
                )
                insertedEvents += 1
            }

            let trimmedThrough = max(priorTrimmed, page.logTrimmedThroughRoomSequence)
            let historyIncomplete = priorIncomplete || (trimmedThrough > continuousCursor)

            let existingHigh = max(continuousCursor, priorTail)
            let pageOldest = page.oldestReturnedSequence
            let pageNewest = page.newestReturnedSequence

            // 1) 若本页尾部跨越了当前已覆盖最高位，为中间未拉取区间登记新空洞
            if pageOldest > existingHigh + 1 {
                let gapStart = max(existingHigh + 1, trimmedThrough + 1)
                let gapEnd = pageOldest - 1
                if gapStart <= gapEnd {
                    try Self.insertGap(roomID: page.roomID, start: gapStart, end: gapEnd, db: db)
                }
            }

            // 2) 从现有空洞中扣除本页已覆盖的区间
            if pageOldest > 0 && pageNewest >= pageOldest {
                try Self.subtractCoveredRangeFromGaps(
                    roomID: page.roomID,
                    coveredStart: pageOldest,
                    coveredEnd: pageNewest,
                    db: db
                )
            }

            // 3) 若服务端已裁剪历史，截断/移除不可恢复区间的空洞
            if trimmedThrough > 0 {
                try Self.subtractCoveredRangeFromGaps(
                    roomID: page.roomID,
                    coveredStart: 1,
                    coveredEnd: trimmedThrough,
                    db: db
                )
            }

            let remainingGaps = try Self.readRoomEventGaps(roomID: page.roomID, db: db)
            // An older page is bounded by 'before'. The current room head may have grown
            // since the first tail pull, even when this page closes the last historical gap.
            let nextTail = max(existingHigh, pageNewest, trimmedThrough)
            let targetHead = max(priorHead, page.headRoomSequence, nextTail)

            let nextContinuous: UInt64
            let finalTail: UInt64
            if remainingGaps.isEmpty {
                // 所有空洞已填平：将权威连续游标推进到尾部并清理临时尾部游标
                nextContinuous = max(continuousCursor, nextTail)
                finalTail = nextContinuous
                try db.cachedStatement(sql: "DELETE FROM room_event_tail_cursors WHERE room_id = ?")
                    .execute(arguments: [page.roomID.rawValue])
                try Self.retainTailCatchUp(roomID: page.roomID, through: nextContinuous, target: targetHead, db: db)
            } else {
                nextContinuous = continuousCursor
                finalTail = nextTail
                try db.cachedStatement(sql: """
                    INSERT INTO room_event_tail_cursors (room_id, tail_applied_room_sequence, observed_head, updated_at)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(room_id) DO UPDATE SET
                        tail_applied_room_sequence = MAX(room_event_tail_cursors.tail_applied_room_sequence, excluded.tail_applied_room_sequence),
                        observed_head = excluded.observed_head,
                        updated_at = excluded.updated_at
                    """).execute(arguments: [
                        page.roomID.rawValue,
                        try Self.storageInteger(finalTail),
                        try Self.storageInteger(targetHead),
                        Date().timeIntervalSince1970
                    ])
            }

            try db.cachedStatement(sql: """
                INSERT INTO group_event_cursors
                    (room_id, applied_room_sequence, log_trimmed_through_room_sequence, history_incomplete)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(room_id) DO UPDATE SET
                    applied_room_sequence = MAX(group_event_cursors.applied_room_sequence, excluded.applied_room_sequence),
                    log_trimmed_through_room_sequence = MAX(group_event_cursors.log_trimmed_through_room_sequence, excluded.log_trimmed_through_room_sequence),
                    history_incomplete = MAX(group_event_cursors.history_incomplete, excluded.history_incomplete)
                """).execute(arguments: [
                    page.roomID.rawValue,
                    try Self.storageInteger(nextContinuous),
                    try Self.storageInteger(trimmedThrough),
                    historyIncomplete ? 1 : 0
                ])

            return GroupEventTailApplyResult(
                appliedEventCount: insertedEvents,
                remainingGaps: remainingGaps,
                appliedContinuousCursor: nextContinuous,
                tailAppliedCursor: finalTail,
                historyIncomplete: historyIncomplete,
                targetHead: targetHead
            )
        }
    }

    static func retainTailCatchUp(roomID: RoomID, through: UInt64, target: UInt64, db: Database) throws {
        guard target > through else { return }
        try enqueueRoomRecovery(roomID: roomID, head: target, priority: 1, now: .now, db: db)
        // Even large rooms need the observed suffix after an interrupted foreground pull.
        try db.execute(sql: "UPDATE room_recovery_work SET tail_target = MAX(tail_target, ?) WHERE room_id = ?",
                       arguments: [try storageInteger(target), roomID.rawValue])
    }

    static func readRoomEventGaps(roomID: RoomID, db: Database) throws -> [RoomEventGap] {
        let rows = try Row.fetchAll(
            try db.cachedStatement(sql: "SELECT start_seq, end_seq FROM room_event_gaps WHERE room_id = ? ORDER BY start_seq ASC"),
            arguments: [roomID.rawValue]
        )
        return try rows.map { row in
            RoomEventGap(
                startSequence: try Self.storageUnsigned(row, column: "start_seq"),
                endSequence: try Self.storageUnsigned(row, column: "end_seq")
            )
        }
    }

    static func insertGap(roomID: RoomID, start: UInt64, end: UInt64, db: Database) throws {
        guard start > 0, end >= start else { return }
        var gaps = try readRoomEventGaps(roomID: roomID, db: db)
        gaps.append(RoomEventGap(startSequence: start, endSequence: end))
        gaps.sort { $0.startSequence < $1.startSequence }
        var merged: [RoomEventGap] = []
        for gap in gaps {
            if let last = merged.last, gap.startSequence <= last.endSequence + 1 {
                merged[merged.count - 1] = RoomEventGap(
                    startSequence: last.startSequence,
                    endSequence: max(last.endSequence, gap.endSequence)
                )
            } else {
                merged.append(gap)
            }
        }
        try replaceRoomEventGaps(roomID: roomID, gaps: merged, db: db)
    }

    static func subtractCoveredRangeFromGaps(
        roomID: RoomID,
        coveredStart: UInt64,
        coveredEnd: UInt64,
        db: Database
    ) throws {
        guard coveredStart > 0, coveredEnd >= coveredStart else { return }
        let existing = try readRoomEventGaps(roomID: roomID, db: db)
        guard !existing.isEmpty else { return }
        var updated: [RoomEventGap] = []
        updated.reserveCapacity(existing.count)
        for gap in existing {
            if coveredEnd < gap.startSequence || coveredStart > gap.endSequence {
                updated.append(gap)
                continue
            }
            if coveredStart > gap.startSequence {
                updated.append(RoomEventGap(startSequence: gap.startSequence, endSequence: coveredStart - 1))
            }
            if coveredEnd < gap.endSequence {
                updated.append(RoomEventGap(startSequence: coveredEnd + 1, endSequence: gap.endSequence))
            }
        }
        if updated != existing {
            try replaceRoomEventGaps(roomID: roomID, gaps: updated, db: db)
        }
    }

    private static func replaceRoomEventGaps(roomID: RoomID, gaps: [RoomEventGap], db: Database) throws {
        try db.cachedStatement(sql: "DELETE FROM room_event_gaps WHERE room_id = ?")
            .execute(arguments: [roomID.rawValue])
        let insert = try db.cachedStatement(
            sql: "INSERT INTO room_event_gaps (room_id, start_seq, end_seq) VALUES (?, ?, ?)"
        )
        for gap in gaps {
            try insert.execute(arguments: [
                roomID.rawValue,
                try Self.storageInteger(gap.startSequence),
                try Self.storageInteger(gap.endSequence)
            ])
        }
    }
}
