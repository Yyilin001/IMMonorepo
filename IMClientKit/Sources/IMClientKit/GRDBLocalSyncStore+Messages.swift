import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

extension GRDBLocalSyncStore {
    /// 读取指定房间的全部消息投影。
    ///
    /// 界面与仓储读取的是这份持久化投影，而不是在主线程上扫描不透明的同步事件字节。
    ///
    /// - Parameter roomID: 目标房间。
    /// - Returns: 该房间的消息投影列表。
    /// - Throws: 数据库读取失败时抛出。
    public nonisolated func messages(in roomID: RoomID) async throws -> [ClientMessageProjection] {
        try await databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM message_projections WHERE room_id = ? ORDER BY timeline_sequence, message_id", arguments: [roomID.rawValue]).map(Self.decodeMessageProjection)
        }
    }

    static func preserveMessageEffectsInSnapshot(db: Database) throws {
        // Keep only receipts represented by the new authoritative baseline.
        // Future effects must replay if this reset installs an older revision;
        // removed rooms must not retain claims that suppress a later rebuild.
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
                SELECT 1 FROM (
                    SELECT message_revision FROM \(snapshotShadowTable(for: "message_effects"))
                    UNION ALL SELECT effect.message_revision FROM message_effects AS effect
                    JOIN \(snapshotShadowTable(for: "message_projections")) AS message
                      ON message.message_id = effect.entity_key AND message.room_id = effect.room_id
                ) WHERE typeof(message_revision) <> 'integer' OR message_revision <= 0
            )
            """) == true { throw ClientProjectionError.invalidMessagePayload }
        try db.execute(sql: """
            INSERT INTO \(snapshotShadowTable(for: "message_effects"))
            SELECT effect.* FROM message_effects AS effect
            JOIN \(snapshotShadowTable(for: "message_projections")) AS message ON message.message_id = effect.entity_key
              AND message.room_id = effect.room_id
              AND message.message_revision >= effect.message_revision
            ON CONFLICT DO NOTHING
            """)
    }

    static func applyMessage(_ record: ClientSyncRecord, expectedRoomID: RoomID, expectedRoomSequence: UInt64, db: Database) throws {
        let effect = try LocalMessageEffect(record: record)
        guard effect.roomID == expectedRoomID else { throw ClientProjectionError.invalidMessagePayload }
        if case .accepted(let message) = effect, message.roomSequence != expectedRoomSequence {
            throw ClientProjectionError.invalidMessagePayload
        }
        if case .edited(let edit) = effect, edit.replacement.mutationRoomSequence != expectedRoomSequence {
            throw ClientProjectionError.invalidMessagePayload
        }
        guard try claimMessageEffect(effect, sourceEventID: record.sourceEventID, db: db) else { return }
        switch effect {
        case .accepted(let value): try persist(value, db: db)
        case .edited(let value): try persist(value, db: db)
        case .withdrawn(let value), .redacted(let value): try persist(value, db: db)
        }
    }

    /// 为一条消息效果登记认领。
    ///
    /// 账号绑定的数据库就是该效果的账号作用域。认领标记、投影变更、全文检索任务与消费游标
    /// 共享同一次写入事务，因此应用失败不会留下已提交的认领记录。
    ///
    /// - Parameters:
    ///   - effect: 待应用的消息效果。
    ///   - sourceEventID: 来源事件标识。
    ///   - db: 当前写入事务。
    /// - Returns: 首次认领时为 `true`；重复应用时返回 `false`。
    /// - Throws: 数据库读写失败时抛出。
    private static func claimMessageEffect(_ effect: LocalMessageEffect, sourceEventID: EventID, db: Database) throws -> Bool {
        let digest = try effect.digest()
        let revision = try storageInteger(effect.revision)
        if let row = try Row.fetchOne(db, sql: "SELECT room_id, message_revision, canonical_digest FROM message_effects WHERE source_event_id = ? AND projection_kind = 'message' AND entity_key = ?", arguments: [sourceEventID.rawValue, effect.messageID.rawValue]) {
            guard (row["room_id"] as String) == effect.roomID.rawValue,
                  (try storageInteger(row, column: "message_revision")) == revision,
                  (row["canonical_digest"] as Data) == digest
            else { throw ClientProjectionError.invalidMessagePayload }
            return false
        }
        try db.execute(sql: "INSERT INTO message_effects (source_event_id, projection_kind, entity_key, room_id, message_revision, canonical_digest) VALUES (?, 'message', ?, ?, ?, ?)", arguments: [sourceEventID.rawValue, effect.messageID.rawValue, effect.roomID.rawValue, revision, digest])
        return true
    }

    private static func persist(
        _ projection: ClientMessageProjection,
        updateConversationSummary: Bool = true,
        enqueueSearchIndex: Bool = true,
        target: ProjectionTableTarget = .live,
        db: Database
    ) throws {
        if case .live = target {
            // Validation below shares this transaction: invalid projections roll
            // back the marker as well as the projection. Cache trimming later
            // cannot resurrect a previously materialized local send row.
            try db.cachedStatement(sql: "UPDATE message_send_operations SET accepted_projection_observed=1,projection_observed_snapshot_id=NULL WHERE accepted_message_id=? AND room_id=? AND accepted_room_sequence=? AND accepted_projection_observed=0").execute(
                arguments: [projection.messageID.rawValue,projection.roomID.rawValue,try storageInteger(projection.roomSequence)])
        }
        let messages = target.table("message_projections")
        let tombstones = target.table("message_tombstones")
        if let existing = try Row.fetchOne(try db.cachedStatement(sql: "SELECT * FROM \(messages) WHERE message_id = ?"), arguments: [projection.messageID.rawValue]) {
            let decoded = try decodeMessageProjection(existing)
            if projection.messageRevision < decoded.messageRevision {
                guard decoded.hasSameAcceptance(as: projection) else { throw ClientProjectionError.invalidMessagePayload }
                return
            }
            guard decoded.sourceEventID == projection.sourceEventID, decoded.messageID == projection.messageID,
                  decoded.roomID == projection.roomID, decoded.roomSequence == projection.roomSequence, decoded.timelineSequence == projection.timelineSequence,
                  decoded.messageRevision == projection.messageRevision, decoded.senderUserID == projection.senderUserID,
                  decoded.text == projection.text, decoded.media == projection.media, decoded.mediaPresentations == projection.mediaPresentations,
                  decoded.mentions == projection.mentions, decoded.entities == projection.entities, decoded.replyTo == projection.replyTo, decoded.forwardedFrom == projection.forwardedFrom, decoded.createdAt == projection.createdAt,
                  decoded.isWithdrawn == projection.isWithdrawn
            else { throw ClientProjectionError.invalidMessagePayload }
            return
        }
        try db.cachedStatement(sql: """
            INSERT INTO \(messages)
                (message_id, source_event_id, room_id, room_sequence, timeline_sequence, message_revision, sender_user_id, text_body, media_ids, media_presentations, mention_targets, entities, reply_to_message_id, forwarded_from_message_id, forwarded_from_user_id, server_created_at, is_withdrawn)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """).execute(
            arguments: [projection.messageID.rawValue, projection.sourceEventID.rawValue, projection.roomID.rawValue,
                        try storageInteger(projection.roomSequence), try storageInteger(projection.timelineSequence), try storageInteger(projection.messageRevision), projection.senderUserID.rawValue, projection.text, try encodeMedia(projection.media), try encodeMediaPresentations(projection.mediaPresentations), try encodeMentions(projection.mentions), try encodeEntities(projection.entities, text: projection.text), projection.replyTo?.messageID.rawValue, projection.forwardedFrom?.messageID.rawValue, projection.forwardedFrom?.senderUserID.rawValue,
                        projection.createdAt.timeIntervalSince1970, projection.isWithdrawn]
        )
        if let tombstone = try Row.fetchOne(try db.cachedStatement(sql: "SELECT room_id, message_revision FROM \(tombstones) WHERE message_id = ?"), arguments: [projection.messageID.rawValue]) {
            let roomID: String = tombstone["room_id"]
            let revision = try storageInteger(tombstone, column: "message_revision")
            guard roomID == projection.roomID.rawValue, revision > (try storageInteger(projection.messageRevision)) else { throw ClientProjectionError.invalidMessagePayload }
            try redactLocalMessageProjection(messageID: projection.messageID, revision: revision, target: target, db: db)
        }
        if case .live = target { try indexMessageResources(projection, db: db) }
        else if !projection.media.isEmpty {
            try db.cachedStatement(sql: "INSERT OR REPLACE INTO \(target.table("resource_projection_index_jobs"))(message_id,room_id,queued_revision) VALUES(?,?,?)").execute(
                arguments: [projection.messageID.rawValue,projection.roomID.rawValue,try storageInteger(projection.messageRevision)])
        }
        if updateConversationSummary {
            try upsertConversationSummary(for: projection, db: db)
        }
        if enqueueSearchIndex {
            try enqueueMessageSearchIndexJob(messageID: projection.messageID, db: db)
        }
    }

    private static func upsertConversationSummary(
        for projection: ClientMessageProjection,
        db: Database
    ) throws {
        try refreshEffectiveConversationSummary(roomID: projection.roomID, db: db)
    }

    // Reuse the connection-owned program, including its visibility/list triggers.
    // Message/room values remain bound parameters, so the statement cache is bounded.
    private static func refreshEffectiveConversationSummary(roomID: RoomID, db: Database) throws {
        let candidate = try String.fetchOne(try db.cachedStatement(sql: """
            SELECT message_id FROM message_projections
            WHERE room_id = ? AND is_withdrawn = 0
            ORDER BY room_sequence DESC, message_id DESC LIMIT 1
            """), arguments: [roomID.rawValue])
        if let candidate {
            try db.cachedStatement(sql: """
                INSERT INTO conversation_summaries (room_id, message_id) VALUES (?, ?)
                ON CONFLICT(room_id) DO UPDATE SET message_id = excluded.message_id
                WHERE message_id <> excluded.message_id
                """).execute(arguments: [roomID.rawValue, candidate])
        } else {
            try db.cachedStatement(sql: "DELETE FROM conversation_summaries WHERE room_id = ?").execute(arguments: [roomID.rawValue])
        }
    }

    static func rebuildConversationSummaries(
        messages: String = "message_projections",
        summaries: String = "conversation_summaries",
        db: Database
    ) throws {
        try db.execute(sql: """
            INSERT INTO \(summaries) (room_id, message_id)
            SELECT room_id, message_id
            FROM (
                SELECT room_id, message_id,
                       ROW_NUMBER() OVER (
                           PARTITION BY room_id
                           ORDER BY room_sequence DESC, message_id DESC
                       ) AS room_rank
                FROM \(messages)
                WHERE is_withdrawn = 0
            )
            WHERE room_rank = 1
            """)
    }

    private static func persist(_ tombstone: ClientMessageTombstone, db: Database) throws {
        try db.execute(sql: "UPDATE message_send_operations SET accepted_projection_observed=1,projection_observed_snapshot_id=NULL WHERE accepted_message_id=? AND room_id=? AND accepted_projection_observed=0",
            arguments: [tombstone.messageID.rawValue,tombstone.roomID.rawValue])
        let tombstoneRevision = try storageInteger(tombstone.messageRevision)
        if let existing = try Row.fetchOne(db, sql: "SELECT room_id, message_revision FROM message_tombstones WHERE message_id = ?", arguments: [tombstone.messageID.rawValue]) {
            let roomID: String = existing["room_id"]
            let revision = try storageInteger(existing, column: "message_revision")
            guard roomID == tombstone.roomID.rawValue, revision == tombstoneRevision else { throw ClientProjectionError.invalidMessagePayload }
        } else {
            try db.execute(sql: "INSERT INTO message_tombstones (message_id, source_event_id, room_id, message_revision) VALUES (?, ?, ?, ?)", arguments: [tombstone.messageID.rawValue, tombstone.sourceEventID.rawValue, tombstone.roomID.rawValue, try storageInteger(tombstone.messageRevision)])
        }
        if let projection = try Row.fetchOne(db, sql: "SELECT * FROM message_projections WHERE message_id = ?", arguments: [tombstone.messageID.rawValue]) {
            let roomID: String = projection["room_id"]
            let revision = try storageInteger(projection, column: "message_revision")
            guard roomID == tombstone.roomID.rawValue, revision <= tombstoneRevision else { throw ClientProjectionError.invalidMessagePayload }
            if revision == tombstoneRevision {
                // Snapshot activation may have installed this terminal value
                // without the source-event effect claim. Validate materialized
                // content, then consume the late event without another FTS job.
                let current = try decodeMessageProjection(projection)
                guard current.isWithdrawn, current.text == "[removed]",
                      current.media.isEmpty, current.mediaPresentations.isEmpty,
                      current.mentions.isEmpty, current.entities.isEmpty,
                      current.forwardedFrom == nil
                else { throw ClientProjectionError.invalidMessagePayload }
                if current.replyTo != nil {
                    try db.execute(sql: "UPDATE message_projections SET reply_to_message_id = NULL WHERE message_id = ?", arguments: [tombstone.messageID.rawValue])
                }
                return
            }
            try redactLocalMessageProjection(messageID: tombstone.messageID, revision: try storageInteger(tombstone.messageRevision), db: db)
            try enqueueMessageSearchIndexJob(messageID: tombstone.messageID, db: db)
        }
    }

    /// 清除本地消息投影中的正文内容。
    ///
    /// 墓碑是持久化的权限吊销，而不只是一个渲染标记。这里会在全文检索任务运行之前
    /// 先删除承载内容的本地列，使崩溃也不会让正文、媒体引用、富文本实体或提及目标
    /// 通过其他本地功能继续可见。
    ///
    /// - Parameters:
    ///   - messageID: 目标消息。
    ///   - roomID: 目标房间。
    ///   - messageRevision: 目标修订。
    ///   - db: 当前写入事务。
    /// - Throws: 数据库读写失败时抛出。
    private static func redactLocalMessageProjection(
        messageID: MessageID,
        revision: Int64,
        target: ProjectionTableTarget = .live,
        db: Database
    ) throws {
        let messages = target.table("message_projections")
        try db.execute(
            sql: """
            UPDATE \(messages)
            SET message_revision = ?, is_withdrawn = 1, text_body = '[removed]',
                media_ids = '[]', media_presentations = '[]',
                mention_targets = '[]', entities = '[]',
                reply_to_message_id = NULL, forwarded_from_message_id = NULL, forwarded_from_user_id = NULL
            WHERE message_id = ?
            """,
            arguments: [revision, messageID.rawValue]
        )
        if case .live = target,
           let room = try String.fetchOne(db, sql: "SELECT room_id FROM message_projections WHERE message_id = ?", arguments: [messageID.rawValue]) {
            try db.execute(sql: "UPDATE resource_references SET is_revoked=1,business_revision=MAX(business_revision,?) WHERE context_kind='message' AND context_id=?",
                arguments: [revision,messageID.rawValue])
            try refreshEffectiveConversationSummary(roomID: RoomID(room), db: db)
        }
    }

    private static func persistReplacement(_ replacement: ClientMessageReplacement, db: Database) throws {
        let value = replacement.projection
        let incoming = try storageInteger(value.messageRevision)
        if let stone = try Row.fetchOne(db, sql: "SELECT room_id, message_revision FROM message_tombstones WHERE message_id = ?", arguments: [value.messageID.rawValue]) {
            guard (stone["room_id"] as String) == value.roomID.rawValue, incoming < (try storageInteger(stone, column: "message_revision"))
            else { throw ClientProjectionError.invalidMessagePayload }
            return
        }
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM message_projections WHERE message_id = ?", arguments: [value.messageID.rawValue]) else {
            try persist(value, db: db)
            return
        }
        _ = try storageInteger(row, column: "message_revision")
        let current = try decodeMessageProjection(row)
        guard current.hasSameAcceptance(as: value) else { throw ClientProjectionError.invalidMessagePayload }
        if current.messageRevision > value.messageRevision { return }
        guard !current.isWithdrawn else { throw ClientProjectionError.invalidMessagePayload }
        if current.messageRevision == value.messageRevision {
            guard current == value else { throw ClientProjectionError.invalidMessagePayload }
            return
        }
        try db.execute(sql: "UPDATE message_projections SET message_revision = ?, text_body = ?, media_ids = ?, media_presentations = ?, mention_targets = ?, entities = ?, reply_to_message_id = ?, forwarded_from_message_id = ?, forwarded_from_user_id = ? WHERE message_id = ?",
            arguments: [incoming, value.text, try encodeMedia(value.media), try encodeMediaPresentations(value.mediaPresentations), try encodeMentions(value.mentions), try encodeEntities(value.entities, text: value.text), value.replyTo?.messageID.rawValue, value.forwardedFrom?.messageID.rawValue, value.forwardedFrom?.senderUserID.rawValue, value.messageID.rawValue])
        try indexMessageResources(value, db: db)
        try enqueueMessageSearchIndexJob(messageID: value.messageID, db: db)
    }

    private static func persist(_ edit: ClientMessageEditProjection, db: Database) throws {
        try persistReplacement(edit.replacement, db: db)
    }

    static func decodeMessageProjection(_ row: Row) throws -> ClientMessageProjection {
        let sourceEventID = try EventID(row["source_event_id"] as String)
        let messageID = try MessageID(row["message_id"] as String)
        let roomID = try RoomID(row["room_id"] as String)
        let senderUserID = try UserID(row["sender_user_id"] as String)
        let text: String = row["text_body"]
        let roomSequence = try projectionStorageUnsigned(row, column: "room_sequence")
        let timelineSequence = try projectionStorageUnsigned(row, column: "timeline_sequence")
        let messageRevision = try projectionStorageUnsigned(row, column: "message_revision")
        let media = try decodeMedia(row["media_ids"])
        let mediaPresentations = try decodeMediaPresentations(row["media_presentations"])
        let mentions = try decodeMentions(row["mention_targets"])
        let entities = try decodeEntities(row["entities"], text: text)
        let replyTo = try (row["reply_to_message_id"] as String?).map { try MessageReplyReference(messageID: .init($0)) }
        let forwardedFromMessageID: String? = row["forwarded_from_message_id"]
        let forwardedFromUserID: String? = row["forwarded_from_user_id"]
        let forwardedFrom: ForwardedMessageAttribution?
        switch (forwardedFromMessageID, forwardedFromUserID) {
        case (nil, nil):
            forwardedFrom = nil
        case let (.some(messageID), .some(userID)) where !messageID.isEmpty && !userID.isEmpty:
            forwardedFrom = try .init(messageID: .init(messageID), senderUserID: .init(userID))
        default:
            throw ClientProjectionError.invalidMessagePayload
        }
        return .init(
            sourceEventID: sourceEventID,
            messageID: messageID,
            roomID: roomID,
            roomSequence: roomSequence,
            timelineSequence: timelineSequence,
            messageRevision: messageRevision,
            senderUserID: senderUserID,
            text: text,
            media: media,
            mediaPresentations: mediaPresentations,
            mentions: mentions,
            entities: entities,
            replyTo: replyTo,
            forwardedFrom: forwardedFrom,
            createdAt: Date(timeIntervalSince1970: row["server_created_at"] as Double),
            isWithdrawn: (row["is_withdrawn"] as Int64) != 0
        )
    }

    static func encodeMedia(_ media: [MediaReference]) throws -> String {
        guard media.count <= MessageCommandLimits.maxMediaAttachments,
              Set(media).count == media.count,
              let encoded = String(data: try JSONEncoder().encode(media.map { $0.mediaID.rawValue }), encoding: .utf8)
        else { throw ClientCommandError.commandConflict }
        return encoded
    }

    static func decodeMedia(_ encoded: String) throws -> [MediaReference] {
        let rawIDs: [String]
        do { rawIDs = try JSONDecoder().decode([String].self, from: Data(encoded.utf8)) }
        catch { throw ClientCommandError.commandConflict }
        let media = try rawIDs.map { try MediaReference(mediaID: .init($0)) }
        guard media.count <= MessageCommandLimits.maxMediaAttachments,
              Set(media).count == media.count
        else { throw ClientCommandError.commandConflict }
        return media
    }

    private struct MediaPresentationWire: Codable {
        let mediaID: String
        let kind: MediaPresentation.Kind
        let contentType: String
        let byteCount: Int64
        let resourceDescriptor: ResourceDescriptor?

        init(_ presentation: MediaPresentation) {
            mediaID = presentation.mediaID.rawValue
            kind = presentation.kind
            contentType = presentation.contentType
            byteCount = presentation.byteCount
            resourceDescriptor = presentation.resourceDescriptor
        }

        func presentation() throws -> MediaPresentation {
            try .init(mediaID: .init(mediaID), kind: kind, contentType: contentType, byteCount: byteCount, resourceDescriptor: resourceDescriptor)
        }

        enum CodingKeys: String, CodingKey {
            case mediaID = "media_id"
            case kind
            case contentType = "content_type"
            case byteCount = "byte_count"
            case resourceDescriptor = "resource_descriptor"
        }
    }

    static func encodeMediaPresentations(_ presentations: [MediaPresentation]) throws -> String {
        guard let encoded = String(data: try JSONEncoder().encode(presentations.map(MediaPresentationWire.init)), encoding: .utf8) else {
            throw ClientCommandError.commandConflict
        }
        return encoded
    }

    static func decodeMediaPresentations(_ encoded: String) throws -> [MediaPresentation] {
        let wire: [MediaPresentationWire]
        do { wire = try JSONDecoder().decode([MediaPresentationWire].self, from: Data(encoded.utf8)) }
        catch { throw ClientCommandError.commandConflict }
        return try wire.map { try $0.presentation() }
    }

    private struct MentionWire: Codable { let kind: String; let userID: String?; enum CodingKeys: String, CodingKey { case kind; case userID = "user_id" } }

    static func encodeMentions(_ mentions: [MentionTarget]) throws -> String {
        guard mentions.count <= MessageCommandLimits.maxMentions,
              Set(mentions).count == mentions.count
        else { throw ClientCommandError.commandConflict }
        let wire = mentions.map { target -> MentionWire in
            switch target { case .user(let userID): .init(kind: "user", userID: userID.rawValue); case .everyone: .init(kind: "everyone", userID: nil) }
        }
        guard let encoded = String(data: try JSONEncoder().encode(wire), encoding: .utf8) else { throw ClientCommandError.commandConflict }
        return encoded
    }

    static func decodeMentions(_ encoded: String) throws -> [MentionTarget] {
        let wire: [MentionWire]
        do { wire = try JSONDecoder().decode([MentionWire].self, from: Data(encoded.utf8)) }
        catch { throw ClientCommandError.commandConflict }
        let mentions = try wire.map { value -> MentionTarget in
            switch value.kind { case "user": guard let userID = value.userID else { throw ClientCommandError.commandConflict }; return .user(try .init(userID)); case "everyone": guard value.userID == nil else { throw ClientCommandError.commandConflict }; return .everyone; default: throw ClientCommandError.commandConflict }
        }
        guard mentions.count <= MessageCommandLimits.maxMentions, Set(mentions).count == mentions.count else { throw ClientCommandError.commandConflict }
        return mentions
    }

    static func encodeEntities(_ entities: [MessageEntity], text: String) throws -> String {
        try RichMessageContent.validate(text: text, entities: entities)
        guard let encoded = String(data: try JSONEncoder().encode(entities), encoding: .utf8) else { throw ClientCommandError.commandConflict }
        return encoded
    }

    static func decodeEntities(_ encoded: String, text: String) throws -> [MessageEntity] {
        let entities: [MessageEntity]
        do { entities = try JSONDecoder().decode([MessageEntity].self, from: Data(encoded.utf8)) }
        catch { throw ClientCommandError.commandConflict }
        try RichMessageContent.validate(text: text, entities: entities)
        return entities
    }
}

public struct DeliveredNotificationProjectionStatus: Equatable, Sendable {
    public let readThroughByRoom: [RoomID: UInt64]
    public let withdrawnMessageIDs: Set<MessageID>

    public init(
        readThroughByRoom: [RoomID: UInt64] = [:],
        withdrawnMessageIDs: Set<MessageID> = []
    ) {
        self.readThroughByRoom = readThroughByRoom
        self.withdrawnMessageIDs = withdrawnMessageIDs
    }
}

extension GRDBLocalSyncStore {
    /// 按通知中心当前已送达提醒中的候选房间与消息主键，读取本机已读水位与撤回状态。
    public nonisolated func deliveredNotificationProjectionStatus(
        roomIDs: Set<RoomID>,
        messageIDs: Set<MessageID>
    ) async throws -> DeliveredNotificationProjectionStatus {
        guard !roomIDs.isEmpty || !messageIDs.isEmpty else {
            return .init()
        }
        return try await databasePool.read { db in
            var readThroughByRoom: [RoomID: UInt64] = [:]
            if !roomIDs.isEmpty {
                let rawRooms = roomIDs.map(\.rawValue)
                let placeholders = Array(repeating: "?", count: rawRooms.count).joined(separator: ",")
                let args = StatementArguments(rawRooms)
                for row in try Row.fetchAll(
                    db,
                    sql: "SELECT room_id, read_through_room_sequence AS seq FROM room_read_watermarks WHERE room_id IN (\(placeholders))",
                    arguments: args
                ) {
                    if let room = try? RoomID(row["room_id"] as String),
                       let seq = (row["seq"] as Int64?).flatMap(UInt64.init(exactly:)),
                       seq > 0 {
                        readThroughByRoom[room] = max(readThroughByRoom[room] ?? 0, seq)
                    }
                }
                for row in try Row.fetchAll(
                    db,
                    sql: "SELECT room_id, read_through AS seq FROM room_sync_states WHERE room_id IN (\(placeholders)) AND read_through > 0",
                    arguments: args
                ) {
                    if let room = try? RoomID(row["room_id"] as String),
                       let seq = (row["seq"] as Int64?).flatMap(UInt64.init(exactly:)),
                       seq > 0 {
                        readThroughByRoom[room] = max(readThroughByRoom[room] ?? 0, seq)
                    }
                }
            }

            var withdrawnMessageIDs = Set<MessageID>()
            if !messageIDs.isEmpty {
                let rawMessages = messageIDs.map(\.rawValue)
                let placeholders = Array(repeating: "?", count: rawMessages.count).joined(separator: ",")
                let args = StatementArguments(rawMessages)
                for row in try Row.fetchAll(
                    db,
                    sql: "SELECT message_id FROM message_projections WHERE is_withdrawn = 1 AND message_id IN (\(placeholders))",
                    arguments: args
                ) {
                    if let messageID = try? MessageID(row["message_id"] as String) {
                        withdrawnMessageIDs.insert(messageID)
                    }
                }
            }

            return .init(
                readThroughByRoom: readThroughByRoom,
                withdrawnMessageIDs: withdrawnMessageIDs
            )
        }
    }
}
