import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

extension GRDBLocalSyncStore {
    public func apply(_ batch: ClientSyncBatch) throws -> LocalSyncCursor {
        try databasePool.write { db in
            try Self.validatePersistable(batch)
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sync_rebuild_requests)") == false else { throw ClientSyncError.snapshotRebuildRequired }
            var cursor = try Self.readCursor(db) ?? .init(
                state: .ready,
                generation: batch.generation,
                appliedSequence: 0,
                serverAcknowledgedSequence: 0,
                syncToken: nil,
                pendingAcknowledgementReceipt: nil,
                pendingAcknowledgementSequence: nil,
                pendingReset: nil
            )
            guard cursor.state == .ready else { throw ClientSyncError.resetPending }
            guard cursor.generation == batch.generation else { throw ClientSyncError.generationMismatch }
            try Self.validateOrdering(batch.records)
            var applied = cursor.appliedSequence
            for record in batch.records {
                if record.sequence <= applied {
                    guard try Self.matchesExisting(record, db: db) else { throw ClientSyncError.invalidRecordOrdering }
                    continue
                }
                guard record.sequence == applied + 1 else { throw ClientSyncError.invalidRecordOrdering }
                if try Self.isRevokedRoomRecord(record, isRoomEvent: false, db: db) {
                    // Keep the durable receipt below while discarding stale room-scoped content.
                } else if record.projectionKind == "relationship" {
                    try Self.applyRelationship(record, db: db)
                } else if record.projectionKind == "user_block" {
                    try Self.applyUserBlock(record, db: db)
                } else if record.projectionKind == "stranger_message_permission" {
                    try Self.applyStrangerMessagePermission(record, db: db)
                } else if record.projectionKind == "user_add_permission" {
                    try Self.applyUserAddPermission(record, db: db)
                } else if record.projectionKind == "live_activity_preferences" {
                    try Self.applyLiveActivityPreference(record,db:db)
                } else if record.projectionKind == "direct_read_receipt" {
                    try Self.applyDirectReadReceipt(record, db: db)
                } else if record.projectionKind == "room_head" {
                    try Self.applyAccountRoomHead(record, db: db)
                } else if record.projectionKind == "own_read_watermark" {
                    try Self.applyOwnReadWatermark(record, db: db)
                } else if record.projectionKind == "read_receipt_preferences" {
                    try Self.applyReadReceiptPreference(record, db: db)
                } else if record.projectionKind == "conversation_state" {
                    try Self.persist(ClientConversationState(record: record), db: db)
                } else if record.projectionKind == "favorite_snapshot" {
                    try Self.applyFavoriteSnapshot(record, target: .live, db: db)
                } else if record.projectionKind == "contact_alias" {
                    try Self.applyContactAliasInvalidation(record, db: db)
                } else if record.projectionKind == "room" || record.projectionKind == "membership" {
                    try Self.applyMembershipAwareRoomProjection(record, isRoomEvent: false, db: db)
                } else if record.projectionKind == "direct_room_profile" {
                    try Self.persist(ClientDirectRoomProfileProjection(record: record), db: db)
                } else if record.projectionKind == "timeline_activity" {
                    try Self.persist(ClientTimelineActivityProjection(record: record), db: db)
                } else if record.projectionKind == "direct_sending_capability" {
                    try Self.persist(ClientDirectSendingCapability(record: record), db: db)
                } else if record.projectionKind == "profile_invalidation" {
                    try Self.persist(ClientProfileInvalidation(record: record), db: db)
                }
                try db.execute(
                    sql: """
                    INSERT INTO sync_events (sequence, source_event_id, projection_kind, payload)
                    VALUES (?, ?, ?, ?)
                    """,
                    arguments: [try Self.storageInteger(record.sequence), record.sourceEventID.rawValue, record.projectionKind, record.payload]
                )
                applied = record.sequence
            }
            // During ordinary delivery this is the new applied watermark. It
            // can be lower than `applied` only after a terminal reset rollback
            // cleared expired capabilities and the server is replaying facts
            // already present locally in bounded pages.
            // A lost ACK response followed by token expiry clears the old receipt. An empty
            // terminal pull from the server cursor issues a fresh receipt at that position.
            // Reconfirm it with the server before advancing the local acknowledged watermark.
            let acknowledgementSequence = batch.records.last?.sequence ??
                cursor.pendingAcknowledgementSequence ??
                (cursor.syncToken == nil && !batch.hasMore ? applied : nil)
            let needsAcknowledgement = acknowledgementSequence.map {
                $0 > cursor.serverAcknowledgedSequence
            } ?? false
            cursor = try .init(
                state: .ready,
                generation: cursor.generation,
                appliedSequence: applied,
                serverAcknowledgedSequence: cursor.serverAcknowledgedSequence,
                syncToken: batch.nextSyncToken,
                pendingAcknowledgementReceipt: needsAcknowledgement ? batch.receipt : nil,
                pendingAcknowledgementSequence: needsAcknowledgement ? acknowledgementSequence : nil,
                pendingReset: nil
            )
            try Self.writeCursor(cursor, db: db)
            return cursor
        }
    }

    public func markServerAcknowledged(generation: UInt64, sequence: UInt64, receipt: SyncReceipt) throws {
        try databasePool.write { db in
            guard let cursor = try Self.readCursor(db), cursor.state == .ready else { throw ClientSyncError.resetPending }
            guard cursor.generation == generation,
                  sequence == cursor.pendingAcknowledgementSequence,
                  receipt == cursor.pendingAcknowledgementReceipt
            else { throw ClientSyncError.acknowledgementReceiptMismatch }
            let updated = try LocalSyncCursor(
                state: .ready,
                generation: generation,
                appliedSequence: cursor.appliedSequence,
                serverAcknowledgedSequence: max(cursor.serverAcknowledgedSequence, sequence),
                syncToken: cursor.syncToken,
                pendingAcknowledgementReceipt: nil,
                pendingAcknowledgementSequence: nil,
                pendingReset: nil
            )
            try Self.writeCursor(updated, db: db)
        }
    }

    public func beginReset(_ reset: ClientResetRequired) throws {
        try databasePool.write { db in
            let current = try Self.readCursor(db)
            if let current, current.state == .resetPending {
                guard current.pendingReset == reset else { throw ClientSyncError.resetFenceMismatch }
                return
            }
            let previous = try current ?? .init(
                state: .ready,
                generation: reset.generation.subtractingReportingOverflow(1).partialValue,
                appliedSequence: 0,
                serverAcknowledgedSequence: 0,
                syncToken: nil,
                pendingAcknowledgementReceipt: nil,
                pendingAcknowledgementSequence: nil,
                pendingReset: nil
            )
            let nextGeneration = previous.generation.addingReportingOverflow(1)
            let rebuilding = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM sync_rebuild_requests)") == true
            guard !nextGeneration.overflow,
                  nextGeneration.partialValue == reset.generation || (rebuilding && reset.generation > previous.generation) else {
                throw ClientSyncError.generationMismatch
            }
            try db.execute(
                sql: """
                INSERT INTO reset_rollback
                    (singleton, generation, applied_sequence, server_acknowledged_sequence)
                VALUES (1, ?, ?, ?)
                """,
                arguments: [
                    try Self.storageInteger(previous.generation),
                    try Self.storageInteger(previous.appliedSequence),
                    try Self.storageInteger(previous.serverAcknowledgedSequence),
                ]
            )
            try Self.writeCursor(try .init(
                state: .resetPending,
                generation: reset.generation,
                appliedSequence: previous.appliedSequence,
                serverAcknowledgedSequence: previous.serverAcknowledgedSequence,
                syncToken: previous.syncToken,
                pendingAcknowledgementReceipt: nil,
                pendingAcknowledgementSequence: nil,
                pendingReset: reset
            ), db: db)
        }
    }

    public func cancelReset(_ reset: ClientResetRequired) throws {
        try databasePool.write { db in
            guard let cursor = try Self.readCursor(db),
                  cursor.state == .resetPending,
                  cursor.pendingReset == reset,
                  let rollback = try Row.fetchOne(
                    db,
                    sql: "SELECT * FROM reset_rollback WHERE singleton = 1"
                  )
            else { throw ClientSyncError.resetFenceMismatch }
            try Self.restoreBeforeReset(rollback, db: db)
        }
    }

    private static func restoreBeforeReset(_ rollback: Row, db: Database) throws {
        let restored = try LocalSyncCursor(
            state: .ready,
            generation: try Self.storageUnsigned(rollback, column: "generation"),
            appliedSequence: try Self.storageUnsigned(rollback, column: "applied_sequence"),
            serverAcknowledgedSequence: try Self.storageUnsigned(rollback, column: "server_acknowledged_sequence"),
            // A reset can expire after the capabilities that preceded it.
            // Pull without either old capability and acknowledge bounded
            // duplicate pages until the server cursor catches up.
            syncToken: nil,
            pendingAcknowledgementReceipt: nil,
            pendingAcknowledgementSequence: nil,
            pendingReset: nil
        )
        try Self.dropSnapshotShadowTables(db: db)
        try db.execute(sql: "DELETE FROM snapshot_import")
        try db.execute(sql: "DELETE FROM reset_rollback WHERE singleton = 1")
        try Self.writeCursor(restored, db: db)
    }

    public func events() throws -> [ClientSyncRecord] {
        try databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT sequence, source_event_id, projection_kind, payload FROM sync_events ORDER BY sequence").map(Self.decodeEvent)
        }
    }

    public func strangerMessagePreference() throws -> ClientStrangerMessagePreference? {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT allows_stranger_messages, updated_at FROM stranger_message_preference WHERE singleton = 1") else { return nil }
            return .init(allowsStrangerMessages: row["allows_stranger_messages"], updatedAt: Date(timeIntervalSince1970: row["updated_at"]))
        }
    }

    public func userAddPreference() throws -> ClientUserAddPreference? {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT allows_being_added, updated_at FROM user_add_preference WHERE singleton = 1") else { return nil }
            return .init(allowsBeingAdded: row["allows_being_added"], updatedAt: Date(timeIntervalSince1970: row["updated_at"]))
        }
    }

    public func directReadReceipt(roomID: RoomID) throws -> DirectReadReceiptProjection? {
        try databasePool.read { db -> DirectReadReceiptProjection? in
            guard let row = try Row.fetchOne(db, sql: "SELECT room_id, reader_user_id, read_through_room_sequence, recorded_at FROM direct_read_receipt_projections WHERE room_id = ? AND is_visible = 1 AND read_through_room_sequence > 0", arguments: [roomID.rawValue]) else { return nil }
            return try .init(roomID: .init(row["room_id"] as String), readerUserID: .init(row["reader_user_id"] as String), readThroughRoomSequence: try Self.storageUnsigned(row, column: "read_through_room_sequence"), recordedAt: Date(timeIntervalSince1970: row["recorded_at"] as Double), isVisible: true)
        }
    }

    public func readReceiptPreference() throws -> ReadReceiptPreferences? {
        try databasePool.read { db -> ReadReceiptPreferences? in
            guard let row = try Row.fetchOne(db, sql: "SELECT allows_direct_read_receipts, allows_group_read_receipts, updated_at FROM read_receipt_preference WHERE singleton = 1") else { return nil }
            return .init(allowsDirectReadReceipts: row["allows_direct_read_receipts"], allowsGroupReadReceipts: row["allows_group_read_receipts"], updatedAt: Date(timeIntervalSince1970: row["updated_at"]))
        }
    }

    /// 读取本账号在某房间的已读水位。
    ///
    /// 该值是**有效水位**：同一账号其他设备的已读回执投影，与本设备已经入队（等待发送）
    /// 或已被服务端确认的回执，两者取较大值。进入房间时本地推进无需等待网络往返即可把
    /// 未读清零，重试期间也不会退化。
    ///
    /// 未读数本身由服务端摘要给出；本访问器只回答"我已经读到哪个房间序号"。
    ///
    /// - Parameter roomID: 目标房间。
    /// - Returns: 已读水位；该房间尚无记录时为 nil。
    /// - Throws: 本地数据库读取失败。
    public func roomReadWatermark(roomID: RoomID) throws -> UInt64? {
        try roomReadWatermarks(roomIDs: [roomID])[roomID]
    }

    /// 批量读取若干房间的有效已读水位。
    ///
    /// 一次会话列表刷新只查一次：投影表按主键点查，本设备待发送与已确认的回执按房间取
    /// 较大值。归档只停止服务器核对，仍保留本设备阅读位置；不作为服务器已读证明。
    /// 被拒绝的回执不计入，否则一次越界的上报就会永久压低未读。
    ///
    /// - Parameter roomIDs: 目标房间，调用方需传入有界集合。
    /// - Returns: 有水位记录的房间到水位的映射；没有记录的房间不出现。
    /// - Throws: 本地数据库读取失败。
    public func roomReadWatermarks(roomIDs: [RoomID]) throws -> [RoomID: UInt64] {
        guard !roomIDs.isEmpty else { return [:] }
        let identifiers = roomIDs.map(\.rawValue)
        let placeholders = Array(repeating: "?", count: identifiers.count).joined(separator: ", ")
        return try databasePool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT room_id, CASE WHEN MIN(CASE WHEN typeof(value) = 'integer' AND value > 0
                        THEN 1 ELSE 0 END) = 1 THEN MAX(value) ELSE NULL END AS value FROM (
                        SELECT room_id, read_through_room_sequence AS value
                        FROM room_read_watermarks
                        WHERE room_id IN (\(placeholders))
                        UNION ALL
                        SELECT room_id,desired_sequence AS value FROM read_receipt_intents WHERE room_id IN (\(placeholders))
                        UNION ALL
                        SELECT room_id,requested_sequence AS value FROM read_receipt_archives WHERE room_id IN (\(placeholders))
                        UNION ALL
                        SELECT r.room_id,r.requested_sequence AS value FROM read_receipt_operations r
                        JOIN operation_work w ON w.work_id=r.work_id
                        WHERE r.room_id IN (\(placeholders)) AND w.execution_state NOT IN ('rejected','closed','cancelledLocally','expiredUnsubmitted')
                    )
                    GROUP BY room_id
                    """,
                arguments: StatementArguments(identifiers + identifiers + identifiers + identifiers)
            )
            var watermarks: [RoomID: UInt64] = [:]
            for row in rows {
                let stored: String = row["room_id"]
                guard let roomID = try? RoomID(stored) else { continue }
                watermarks[roomID] = try Self.storageUnsigned(row, column: "value")
            }
            return watermarks
        }
    }

    private static func validateOrdering(_ records: [ClientSyncRecord]) throws {
        for pair in zip(records, records.dropFirst()) where pair.1.sequence <= pair.0.sequence {
            throw ClientSyncError.invalidRecordOrdering
        }
    }

    /// Personal cursors/snapshots never carry public room content. Both direct
    /// and group conversations recover that content through the room log.
    static func requirePersonalProjection(_ kind: String) throws {
        guard !["message", "group_capability", "moderation"].contains(kind) else {
            throw ClientSyncError.unexpectedPersonalProjection(kind)
        }
    }

    private static func validatePersistable(_ batch: ClientSyncBatch) throws {
        _ = try storageInteger(batch.generation)
        for record in batch.records {
            try requirePersonalProjection(record.projectionKind)
            _ = try storageInteger(record.sequence)
        }
    }

    private static func matchesExisting(_ record: ClientSyncRecord, db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: "SELECT source_event_id, projection_kind, payload FROM sync_events WHERE sequence = ?", arguments: [try storageInteger(record.sequence)]) else { return false }
        let eventID: String = row["source_event_id"]
        let kind: String = row["projection_kind"]
        let payload: Data = row["payload"]
        return eventID == record.sourceEventID.rawValue && kind == record.projectionKind && payload == record.payload
    }

    private static func decodeEvent(_ row: Row) throws -> ClientSyncRecord {
        try .init(sequence: storageUnsigned(row, column: "sequence"), sourceEventID: .init(row["source_event_id"] as String), projectionKind: row["projection_kind"], payload: row["payload"])
    }

    static func applyStrangerMessagePermission(_ record:ClientSyncRecord,target:ProjectionTableTarget = .live,db:Database) throws {
        guard let envelope = try? ClientWirePayloadDecoder.decodePersonalPayload(record.payload),
              case .strangerMessagePermission(let value)? = envelope.kind
        else { throw ClientSocialProjectionError.invalidPayload }
        try applyVersionedPreference(table:target.table("stranger_message_preference"),values:["allows_stranger_messages":value.allowsStrangerMessages],revision:value.revision,updatedAt:value.updatedAtMs,db:db)
    }

    static func applyUserAddPermission(_ record:ClientSyncRecord,target:ProjectionTableTarget = .live,db:Database) throws {
        guard let envelope = try? ClientWirePayloadDecoder.decodePersonalPayload(record.payload),
              case .userAddPermission(let value)? = envelope.kind
        else { throw ClientSocialProjectionError.invalidPayload }
        try applyVersionedPreference(table:target.table("user_add_preference"),values:["allows_being_added":value.allowsBeingAdded],revision:value.revision,updatedAt:value.updatedAtMs,db:db)
    }

    static func applyLiveActivityPreference(_ record:ClientSyncRecord,target:ProjectionTableTarget = .live,db:Database) throws {
        guard let envelope = try? ClientWirePayloadDecoder.decodePersonalPayload(record.payload),
              case .liveActivityPreferences(let value)? = envelope.kind
        else { throw ClientSocialProjectionError.invalidPayload }
        try applyVersionedPreference(table:target.table("live_activity_preference"),values:["allows_online_presence":value.allowsOnlinePresence,"allows_typing_indicators":value.allowsTypingIndicators],revision:value.revision,updatedAt:value.updatedAtMs,db:db)
    }

    // Only schema-owned table/column names reach this helper; payloads carry values.
    private static func applyVersionedPreference(table:String,values:[String:Bool],revision:UInt64,updatedAt:Int64,db:Database) throws {
        guard revision>0,revision<=UInt64(Int64.max),updatedAt>=0 else {throw ClientSocialProjectionError.invalidPayload}
        let columns=values.keys.sorted(),time=Double(updatedAt)/1000
        if let prior=try Row.fetchOne(db,sql:"SELECT * FROM \(table) WHERE singleton=1") {
            let old=try storageUnsigned(prior,column:"revision")
            guard old>0 else {throw ClientSyncError.storageRangeExceeded}
            if revision<old {return}
            if revision==old {
                guard columns.allSatisfy({(prior[$0] as Bool)==values[$0]}),(prior["updated_at"] as Double)==time else {throw ClientSocialProjectionError.invalidPayload};return
            }
        }
        let names=columns.joined(separator:","),marks=columns.map {_ in "?"}.joined(separator:","),updates=columns.map {"\($0)=excluded.\($0)"}.joined(separator:",")
        var arguments=StatementArguments(columns.map {values[$0]!});arguments += [Int64(revision),time]
        try db.execute(sql:"INSERT INTO \(table)(singleton,\(names),revision,updated_at) VALUES(1,\(marks),?,?) ON CONFLICT(singleton) DO UPDATE SET \(updates),revision=excluded.revision,updated_at=excluded.updated_at",arguments:arguments)
        if ["stranger_message_preference","user_add_preference","live_activity_preference"].contains(table) {try persistAccountPreferenceFloors(db:db)}
    }

    static func applyDirectReadReceipt(_ record: ClientSyncRecord, target: ProjectionTableTarget = .live, db: Database) throws {
        guard let envelope = try? ClientWirePayloadDecoder.decodePersonalPayload(record.payload),
              case .directReadReceipt(let payload)? = envelope.kind,
              let roomID = try? RoomID(wireBytes: payload.roomID),
              let readerID = try? UserID(wireBytes: payload.readerUserID),
              (payload.isVisible || payload.readThroughRoomSequence == 0),
              payload.readThroughRoomSequence <= UInt64(Int64.max),
              payload.readerPreferenceRevision <= UInt64(Int64.max),
              payload.viewerPreferenceRevision <= UInt64(Int64.max)
        else { throw ClientSocialProjectionError.invalidPayload }
        let table = target.table("direct_read_receipt_projections")
        if let prior = try Row.fetchOne(db, sql: "SELECT * FROM \(table) WHERE room_id = ?", arguments: [roomID.rawValue]) {
            guard (prior["reader_user_id"] as String) == readerID.rawValue else { throw ClientSocialProjectionError.invalidPayload }
            let priorSequence = try storageUnsigned(prior, column: "read_through_room_sequence")
            let readerVersion = try storageUnsigned(prior, column: "reader_preference_revision")
            let viewerVersion = try storageUnsigned(prior, column: "viewer_preference_revision")
            let older = payload.readerPreferenceRevision < readerVersion || payload.viewerPreferenceRevision < viewerVersion
            let newer = payload.readerPreferenceRevision > readerVersion || payload.viewerPreferenceRevision > viewerVersion
            if older && newer { throw ClientSocialProjectionError.invalidPayload }
            if older { return }
            if !newer {
                guard (prior["is_visible"] as Bool) == payload.isVisible else { throw ClientSocialProjectionError.invalidPayload }
                if !payload.isVisible { return }
                if payload.readThroughRoomSequence < priorSequence { return }
                if payload.readThroughRoomSequence == priorSequence,
                   Double(payload.recordedAtMs) / 1_000 <= (prior["recorded_at"] as Double) { return }
            }
        }
        try db.execute(sql: """
            INSERT INTO \(table) (room_id, reader_user_id, read_through_room_sequence, recorded_at,
                is_visible, reader_preference_revision, viewer_preference_revision)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(room_id) DO UPDATE SET reader_user_id = excluded.reader_user_id,
                read_through_room_sequence = excluded.read_through_room_sequence,
                recorded_at = excluded.recorded_at, is_visible = excluded.is_visible,
                reader_preference_revision = excluded.reader_preference_revision,
                viewer_preference_revision = excluded.viewer_preference_revision
            """, arguments: [roomID.rawValue, readerID.rawValue,
                payload.isVisible ? Int64(payload.readThroughRoomSequence) : 0,
                Double(payload.recordedAtMs) / 1_000, payload.isVisible,
                Int64(payload.readerPreferenceRevision), Int64(payload.viewerPreferenceRevision)])
    }

    static func applyOwnReadWatermark(_ record: ClientSyncRecord, target: ProjectionTableTarget = .live, db: Database) throws {
        guard let envelope = try? ClientWirePayloadDecoder.decodePersonalPayload(record.payload),
              case .ownReadWatermark(let payload)? = envelope.kind,
              payload.readThroughRoomSequence > 0,
              payload.readThroughRoomSequence <= UInt64(Int64.max),
              let roomID = try? RoomID(wireBytes: payload.roomID)
        else { throw ClientSocialProjectionError.invalidPayload }
        let table = target.table("room_read_watermarks")
        if let prior = try Row.fetchOne(db, sql: "SELECT read_through_room_sequence FROM \(table) WHERE room_id = ?", arguments: [roomID.rawValue]) {
            let sequence = try storageInteger(prior, column: "read_through_room_sequence")
            guard sequence > 0 else { throw ClientSyncError.storageRangeExceeded }
        }
        try db.execute(sql: """
            INSERT INTO \(table) (room_id, read_through_room_sequence, recorded_at)
            VALUES (?, ?, ?)
            ON CONFLICT(room_id) DO UPDATE SET
                read_through_room_sequence = MAX(\(table).read_through_room_sequence, excluded.read_through_room_sequence),
                recorded_at = CASE
                    WHEN excluded.read_through_room_sequence >= \(table).read_through_room_sequence
                    THEN excluded.recorded_at
                    ELSE \(table).recorded_at
                END
            """, arguments: [
                roomID.rawValue,
                try Self.storageInteger(payload.readThroughRoomSequence),
                Double(payload.recordedAtMs) / 1_000
            ])
    }

    static func applyReadReceiptPreference(_ record: ClientSyncRecord, target: ProjectionTableTarget = .live, db: Database) throws {
        guard let envelope = try? ClientWirePayloadDecoder.decodePersonalPayload(record.payload),
              case .readReceiptPreferences(let payload)? = envelope.kind,
              payload.updatedAtMs >= 0,
              payload.preferenceRevision > 0, payload.preferenceRevision <= UInt64(Int64.max)
        else { throw ClientSocialProjectionError.invalidPayload }
        let table = target.table("read_receipt_preference")
        if let prior = try Row.fetchOne(db, sql: "SELECT * FROM \(table) WHERE singleton = 1") {
            let revision = try storageUnsigned(prior, column: "preference_revision")
            guard revision > 0 else { throw ClientSyncError.storageRangeExceeded }
            if payload.preferenceRevision < revision { return }
            if payload.preferenceRevision == revision {
                guard (prior["allows_direct_read_receipts"] as Bool) == payload.allowsDirectReadReceipts,
                      (prior["allows_group_read_receipts"] as Bool) == payload.allowsGroupReadReceipts,
                      (prior["updated_at"] as Double) == Double(payload.updatedAtMs) / 1_000 else {
                    throw ClientSocialProjectionError.invalidPayload
                }
                return
            }
        }
        try db.execute(sql: """
            INSERT INTO \(table) (singleton, allows_direct_read_receipts, allows_group_read_receipts, updated_at, preference_revision)
            VALUES (1, ?, ?, ?, ?)
            ON CONFLICT(singleton) DO UPDATE SET allows_direct_read_receipts = excluded.allows_direct_read_receipts,
                allows_group_read_receipts = excluded.allows_group_read_receipts,
                updated_at = excluded.updated_at, preference_revision = excluded.preference_revision
            """, arguments: [payload.allowsDirectReadReceipts, payload.allowsGroupReadReceipts, Double(payload.updatedAtMs) / 1_000, Int64(payload.preferenceRevision)])
        if case .live = target {try persistAccountPreferenceFloors(db:db)}
    }
}
