import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

public struct ClientConversationListCursor: Equatable, Sendable {
    public let isPinned: Bool
    public let lastActivity: Date
    public let roomID: RoomID

    public init(isPinned: Bool, lastActivity: Date, roomID: RoomID) {
        self.isPinned = isPinned
        self.lastActivity = lastActivity
        self.roomID = roomID
    }
}

/// 由单次 SQLite 读取快照组装出的有界会话列表行。
///
/// 可变的资料展示与持久房间身份保持分离，同时可见页面所需的全部取值都在本次读取中取齐，
/// 无需为每个房间追加一次查询。
public struct ClientConversationListEntry: Equatable, Sendable {
    public let roomID: RoomID
    public let lastMessage: ClientMessageProjection?
    public let latestVisible: RoomLatestVisible?
    public let roomProfile: ClientRoomProfileProjection?
    public let directIdentity: ClientDirectRoomIdentity?
    public let directProfileView: ProfileView?
    public let lastActivity: Date
    public let isPinned: Bool
    public let isArchived: Bool
    public let muteUntil: Date?

    public init(
        roomID: RoomID,
        lastMessage: ClientMessageProjection?,
        roomProfile: ClientRoomProfileProjection?,
        directIdentity: ClientDirectRoomIdentity?,
        directProfileView: ProfileView?,
        lastActivity: Date,
        isPinned: Bool,
        isArchived: Bool,
        muteUntil: Date?,
        latestVisible: RoomLatestVisible? = nil
    ) {
        precondition(lastMessage == nil || lastMessage?.roomID == roomID)
        precondition(roomProfile == nil || roomProfile?.roomID == roomID)
        precondition(directIdentity == nil || directIdentity?.roomID == roomID)
        self.roomID = roomID
        self.lastMessage = lastMessage
        self.latestVisible = latestVisible
        self.roomProfile = roomProfile
        self.directIdentity = directIdentity
        self.directProfileView = directProfileView
        self.lastActivity = lastActivity
        self.isPinned = isPinned
        self.isArchived = isArchived
        self.muteUntil = muteUntil
    }
}

public struct ClientConversationListPage: Equatable, Sendable {
    public let entries: [ClientConversationListEntry]
    public let nextCursor: ClientConversationListCursor?

    public init(entries: [ClientConversationListEntry], nextCursor: ClientConversationListCursor?) {
        self.entries = entries
        self.nextCursor = nextCursor
    }
}

extension GRDBLocalSyncStore {
    static func rebuildConversationListEntries(
        messages: String = "message_projections",
        summaries: String = "conversation_summaries",
        roomProfiles: String = "room_profile_projections",
        directProfiles: String = "direct_room_profile_projections",
        directIdentities: String = "direct_room_identities",
        conversationStates: String = "conversation_states",
        entries: String = "conversation_list_entries",
        db: Database
    ) throws {
        let cachedRooms = entries == "conversation_list_entries" ? "UNION SELECT room_id FROM room_latest_visible" : ""
        let cachedActivity = entries == "conversation_list_entries"
            ? "(SELECT created_at_reference + 978307200.0 FROM room_latest_visible WHERE room_id = all_rooms.room_id)" : "NULL"
        try db.execute(sql: """
            DELETE FROM \(entries);
            WITH all_rooms AS (
                SELECT room_id FROM \(summaries)
                UNION SELECT room_id FROM \(roomProfiles)
                UNION SELECT room_id FROM \(directProfiles)
                UNION SELECT room_id FROM \(directIdentities)
                \(cachedRooms)
            )
            INSERT INTO \(entries)
                (room_id, last_activity, is_pinned, is_archived, mute_until)
            SELECT all_rooms.room_id,
                   COALESCE(
                       \(cachedActivity),
                       (SELECT message.server_created_at
                        FROM \(summaries) AS summary
                        JOIN \(messages) AS message
                          ON message.message_id = summary.message_id
                        WHERE summary.room_id = all_rooms.room_id),
                       (SELECT created_at FROM \(roomProfiles)
                        WHERE room_id = all_rooms.room_id),
                       (SELECT room_created_at FROM \(directProfiles)
                        WHERE room_id = all_rooms.room_id),
                       (SELECT room_created_at FROM \(directIdentities)
                        WHERE room_id = all_rooms.room_id), 0
                   ),
                   COALESCE(state.is_pinned, 0),
                   COALESCE(state.is_archived, 0),
                   COALESCE(state.mute_until, 0)
            FROM all_rooms
            LEFT JOIN \(conversationStates) AS state
              ON state.room_id = all_rooms.room_id
            """)
    }

    /// 由单次快照读取一页有界时间线（含装饰数据）。
    ///
    /// - Parameter roomID: 目标房间。
    /// - Parameter cursor: 更早页面的游标；为空表示从最新开始。
    /// - Parameter limit: 本页最多返回的条目数。
    /// - Returns: 时间线分页。
    /// - Throws: 参数越界或数据库读取失败时抛出。
    public nonisolated func conversationTimelinePage(
        in roomID: RoomID,
        before cursor: ClientTimelineCursor? = nil,
        limit: Int,
        presentationUserID: UserID? = nil
    ) async throws -> ClientConversationTimelinePage {
        guard (1 ... 10_000).contains(limit) else { throw ClientProjectionError.invalidMessagePayload }
        return try await databasePool.read { db in
            try Self.readTimelinePage(db: db, roomID: roomID, cursor: cursor, limit: limit, userID: presentationUserID)
        }
    }

    /// One SQLite read version for a visible chat: a projected send cannot vanish
    /// from the journal without its matching timeline version being read as well.
    public nonisolated func conversationSendTimeline(in roomID: RoomID, for userID: UserID, before cursor: ClientTimelineCursor?,
                                                     limit: Int, pendingPage: Int, requiresAuthorization: Bool) async throws
        -> (timeline: ClientConversationTimelinePage, pending: PendingResourceSendSnapshot) {
        guard (1...10_000).contains(limit), (0...(Int.max / 200 - 1)).contains(pendingPage) else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return try await databasePool.read { db in
            if requiresAuthorization, try !Self.roomAllowsLocalRead(roomID: roomID, db: db) {
                return (.init(messages: [], activities: [], pinnedMessageIDs: [],
                              directReadReceipt: nil, olderCursor: nil),
                        .init(preparing: [], submitted: [], hasNext: false, localImages: [:]))
            }
            return try (Self.readTimelinePage(db: db, roomID: roomID, cursor: cursor, limit: limit, userID: userID),
                        Self.readPendingResourceSends(in: roomID, page: pendingPage, now: .now, db: db))
        }
    }

    private static func readTimelinePage(db: Database, roomID: RoomID, cursor: ClientTimelineCursor?, limit: Int,
                                         userID: UserID?) throws -> ClientConversationTimelinePage {
        var candidates = try timelineCandidates(db: db, roomID: roomID, cursor: cursor, newer: false, limit: limit + 1)
        // The cache may already contain older history on the far side of a tail gap.
        // Convert the room boundary to a timeline boundary using an actual message.
        // Private activities have no room sequence and cannot establish coverage.
        if let gapEnd = try Int64.fetchOne(db, sql: """
            SELECT MAX(end_seq) FROM room_event_gaps
            WHERE room_id = ? AND end_seq < COALESCE((
                SELECT room_sequence FROM message_projections
                WHERE room_id = ? AND timeline_sequence >= ? ORDER BY timeline_sequence LIMIT 1
            ), 9223372036854775807)
            """, arguments: [roomID.rawValue, roomID.rawValue, try cursor.map { try storageInteger($0.timelineSequence) }]) {
            let firstAfterGap = try Int64.fetchOne(db, sql: """
                SELECT timeline_sequence FROM message_projections
                WHERE room_id = ? AND room_sequence > ? ORDER BY room_sequence LIMIT 1
                """, arguments: [roomID.rawValue, gapEnd])
            candidates = Array(candidates.prefix { item in
                if let message = item.message { return message.roomSequence > gapEnd }
                return firstAfterGap.map { item.timelineSequence >= $0 } ?? false
            })
        }
        return try timelinePage(db: db, roomID: roomID, selected: Array(candidates.prefix(limit).reversed()),
                                hasOlder: candidates.count > limit, presentationUserID: userID)
    }

    /// 读取包含目标消息的时间线窗口。
    ///
    /// 实现为一次消息标识查找加两次索引检索：开销与保留载荷都不随目标在房间历史中的深度增长，
    /// 不使用 OFFSET，也不扫描此前所有分页；账号、目标与装饰数据共享同一次读取快照。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间。
    ///   - messageID: 目标消息。
    ///   - limit: 窗口内最多返回的条目数。
    /// - Returns: 目标消息所在的时间线窗口。
    /// - Throws: 参数越界或数据库读取失败时抛出。
    public nonisolated func conversationTimelineWindow(
        in roomID: RoomID,
        for userID: UserID,
        around messageID: MessageID,
        before: Int,
        after: Int
    ) async throws -> ClientTimelineLocation {
        guard (0..<800).contains(before), (0..<800).contains(after), before + after + 1 <= 800 else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return try await databasePool.read { db in
            guard let storedUser = try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton = 1"),
                  storedUser == userID.rawValue || (userID.uuidValue != nil && UUID(uuidString: storedUser) == userID.uuidValue),
                  let row = try Row.fetchOne(db, sql: "SELECT * FROM message_projections WHERE message_id = ? AND room_id = ?", arguments: [messageID.rawValue, roomID.rawValue])
            else { return .unavailable }
            let revoked = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM room_profile_projections WHERE room_id = ? AND is_group_event_authorized = 0
                    UNION ALL
                    SELECT 1 FROM room_event_authorizations WHERE room_id = ? AND is_authorized = 0
                )
                """, arguments: [roomID.rawValue, roomID.rawValue]) ?? false
            guard !revoked else { return .unavailable }
            let target = try Self.decodeMessageProjection(row)
            guard !target.isWithdrawn else { return .withdrawn }
            let anchor = TimelinePageCandidate.message(target)
            let older = try Self.timelineCandidates(db: db, roomID: roomID, cursor: anchor.cursor, newer: false, limit: before + 1)
            let newer = try Self.timelineCandidates(db: db, roomID: roomID, cursor: anchor.cursor, newer: true, limit: after + 1)
            let selected = Array(older.prefix(before).reversed()) + [anchor] + Array(newer.prefix(after))
            let page = try Self.timelinePage(db: db, roomID: roomID, selected: selected, hasOlder: older.count > before, presentationUserID: userID)
            return .found(.init(page: page, newerBoundary: newer.count > after ? newer[after].cursor : nil))
        }
    }

    private static func timelineCandidates(db: Database, roomID: RoomID, cursor: ClientTimelineCursor?, newer: Bool, limit: Int) throws -> [TimelinePageCandidate] {
        let order = newer ? "ASC" : "DESC"
        func rows(table: String, id: String, kind: ClientTimelineItemKind, columns: String) throws -> [Row] {
            var predicate = ""
            var arguments: StatementArguments = [roomID.rawValue]
            if let cursor {
                // Kind is the final tie breaker when a message and a private
                // activity happen to share both their sequence and opaque ID.
                let inclusive = newer ? kind.rawValue > cursor.kind.rawValue : kind.rawValue < cursor.kind.rawValue
                let comparison = (newer ? ">" : "<") + (inclusive ? "=" : "")
                predicate = " AND (timeline_sequence, \(id)) \(comparison) (?, ?)"
                arguments += [try storageInteger(cursor.timelineSequence), cursor.itemID]
            }
            arguments += [limit]
            return try Row.fetchAll(db, sql: "SELECT \(columns) FROM \(table) WHERE room_id = ?\(predicate) ORDER BY timeline_sequence \(order), \(id) \(order) LIMIT ?", arguments: arguments)
        }
        let messages = try rows(table: "message_projections", id: "message_id", kind: .message, columns: "*").map(decodeMessageProjection).map(TimelinePageCandidate.message)
        let activities = try rows(table: "timeline_activity_projections", id: "source_event_id", kind: .activity, columns: "source_event_id, room_id, timeline_sequence, event_type, server_created_at").map(decodeTimelineActivity).map(TimelinePageCandidate.activity)
        return Array((messages + activities).sorted(by: newer ? TimelinePageCandidate.olderFirst : TimelinePageCandidate.newerFirst).prefix(limit))
    }

    private static func timelinePage(db: Database, roomID: RoomID, selected: [TimelinePageCandidate], hasOlder: Bool, presentationUserID: UserID? = nil) throws -> ClientConversationTimelinePage {
        let messages = selected.compactMap(\.message)
        let activities = selected.compactMap(\.activity)
        let messageIDs = messages.map(\.messageID)

        let pinnedMessageIDs: Set<MessageID>
        if messageIDs.isEmpty {
            pinnedMessageIDs = []
        } else {
            let placeholders = Array(repeating: "?", count: messageIDs.count).joined(separator: ", ")
            let messageArguments = StatementArguments(messageIDs.map(\.rawValue))
            pinnedMessageIDs = try Set(String.fetchAll(
                db,
                sql: "SELECT message_id FROM group_pinned_messages WHERE room_id = ? AND is_pinned = 1 AND message_id IN (\(placeholders))",
                arguments: StatementArguments([roomID.rawValue]) + messageArguments
            ).map(MessageID.init))
        }

        let directReadReceipt: DirectReadReceiptProjection?
        if let row = try Row.fetchOne(
            db,
            sql: "SELECT room_id, reader_user_id, read_through_room_sequence, recorded_at FROM direct_read_receipt_projections WHERE room_id = ? AND is_visible = 1 AND read_through_room_sequence > 0",
            arguments: [roomID.rawValue]
        ) {
            directReadReceipt = try .init(
                roomID: .init(row["room_id"] as String),
                readerUserID: .init(row["reader_user_id"] as String),
                readThroughRoomSequence: Self.storageUnsigned(row, column: "read_through_room_sequence"),
                recordedAt: Date(timeIntervalSince1970: row["recorded_at"] as Double),
                isVisible: true
            )
        } else {
            directReadReceipt = nil
        }

        var localSendIntentIDs: [MessageID: UUID] = [:]
        let outgoing = messages.filter { $0.senderUserID == presentationUserID }
        if !outgoing.isEmpty {
            let placeholders = Array(repeating: "?", count: outgoing.count).joined(separator: ",")
            let receipts = try Row.fetchAll(db, sql: """
                SELECT m.accepted_message_id, w.intent_id FROM message_send_operations m
                JOIN operation_work w USING(work_id)
                JOIN message_projections p ON p.room_id=m.room_id AND p.message_id=m.accepted_message_id
                    AND p.room_sequence=m.accepted_room_sequence
                WHERE m.room_id=? AND m.accepted_message_id IN (\(placeholders))
                """, arguments: StatementArguments([roomID.rawValue] + outgoing.map { $0.messageID.rawValue }))
            for row in receipts {
                localSendIntentIDs[try MessageID(row["accepted_message_id"] as String)] = UUID(uuidString: row["intent_id"])
            }
        }
        let olderCursor = hasOlder ? selected.first.map(\.cursor) : nil
        return .init(
            messages: messages,
            activities: activities,
            pinnedMessageIDs: pinnedMessageIDs,
            directReadReceipt: directReadReceipt,
            olderCursor: olderCursor,
            localSendIntentIDs: localSendIntentIDs
        )
    }

    public nonisolated func timelineActivities(in roomID: RoomID) async throws -> [ClientTimelineActivityProjection] {
        try await databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT source_event_id, room_id, timeline_sequence, event_type, server_created_at FROM timeline_activity_projections WHERE room_id = ? ORDER BY timeline_sequence, source_event_id", arguments: [roomID.rawValue]).map(Self.decodeTimelineActivity)
        }
    }

    public nonisolated func directSendingCapability(roomID: RoomID) async throws -> ClientDirectSendingCapability? {
        try await databasePool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT room_id, can_send, state_version, updated_at FROM direct_sending_capabilities WHERE room_id = ?", arguments: [roomID.rawValue]) else { return nil }
            return .init(roomID: try .init(row["room_id"] as String), canSend: row["can_send"], stateVersion: try Self.storageUnsigned(row, column: "state_version"), updatedAt: Date(timeIntervalSince1970: row["updated_at"] as Double))
        }
    }

    public nonisolated func conversationState(roomID: RoomID) async throws -> ClientConversationState? {
        try await databasePool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT room_id, is_pinned, is_archived, mute_until, updated_at, revision FROM conversation_states WHERE room_id = ?", arguments: [roomID.rawValue]) else { return nil }
            return try Self.decodeConversationState(row)
        }
    }

    /// 批量读取全部会话状态，供测试与诊断使用。
    ///
    /// 生产环境的列表渲染使用下方有界的物化会话分页。
    ///
    /// - Returns: 按房间标识索引的会话状态。
    /// - Throws: 数据库读取失败时抛出。
    nonisolated func conversationStates() async throws -> [RoomID: ClientConversationState] {
        try await databasePool.read { db in
            let states = try Row.fetchAll(
                db,
                sql: "SELECT room_id, is_pinned, is_archived, mute_until, updated_at, revision FROM conversation_states"
            ).map(Self.decodeConversationState)
            return Dictionary(uniqueKeysWithValues: states.map { ($0.roomID, $0) })
        }
    }

    /// 仅为有界的单个界面分页解析标题。
    ///
    /// 群房间优先使用群投影；私聊房间优先使用已同步的私聊资料，而不是更早的发现缓存。
    ///
    /// - Parameter roomIDs: 本页涉及的房间列表。
    /// - Returns: 房间到标题的映射。
    /// - Throws: 数据库读取失败时抛出。
    public nonisolated func conversationTitles(for roomIDs: [RoomID]) async throws -> [RoomID: String] {
        guard roomIDs.count <= 100 else { throw ClientProjectionError.invalidMessagePayload }
        let unique = Array(Set(roomIDs)).sorted()
        guard !unique.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: unique.count).joined(separator: ",")
        let rawRoomIDs = unique.map(\.rawValue)
        return try await databasePool.read { db in
            let arguments = StatementArguments(rawRoomIDs)
            var titles: [RoomID: String] = [:]
            for row in try Row.fetchAll(
                db,
                sql: "SELECT room_id, display_name FROM direct_room_identities WHERE room_id IN (\(placeholders))",
                arguments: arguments
            ) {
                titles[try .init(row["room_id"] as String)] = row["display_name"]
            }
            for row in try Row.fetchAll(
                db,
                sql: "SELECT room_id, display_name FROM direct_room_profile_projections WHERE room_id IN (\(placeholders))",
                arguments: arguments
            ) {
                titles[try .init(row["room_id"] as String)] = row["display_name"]
            }
            for row in try Row.fetchAll(
                db,
                sql: "SELECT room_id, title FROM room_profile_projections WHERE room_id IN (\(placeholders))",
                arguments: arguments
            ) {
                titles[try .init(row["room_id"] as String)] = row["title"]
            }
            return titles
        }
    }

    /// Reads at most one page in a single SQLite snapshot. Direct profile text
    /// is deliberately excluded: these facts select a lookup, not display access.
    public nonisolated func conversationLookupContexts(for roomIDs: [RoomID]) async throws -> [RoomID: ClientConversationLookupContext] {
        guard roomIDs.count <= 100 else { throw ClientProjectionError.invalidMessagePayload }
        let unique = Array(Set(roomIDs)).sorted()
        guard !unique.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: unique.count).joined(separator: ",")
        let rawRoomIDs = unique.map(\.rawValue)
        return try await databasePool.read { db in
            let arguments = StatementArguments(rawRoomIDs)
            var contexts: [RoomID: ClientConversationLookupContext] = [:]
            for table in ["direct_room_identities", "direct_room_profile_projections"] {
                for row in try Row.fetchAll(db,
                    sql: "SELECT room_id, target_user_id FROM \(table) WHERE room_id IN (\(placeholders))", arguments: arguments) {
                    contexts[try .init(row["room_id"] as String)] = .direct(peerUserID: try .init(row["target_user_id"] as String))
                }
            }
            for row in try Row.fetchAll(db,
                sql: "SELECT room_id, title FROM room_profile_projections WHERE room_id IN (\(placeholders))", arguments: arguments) {
                contexts[try .init(row["room_id"] as String)] = .group(title: row["title"])
            }
            return contexts
        }
    }

    /// Read the complete ordered list from a single database snapshot.
    public nonisolated func allConversationListEntries(isArchived: Bool) async throws -> [ClientConversationListEntry] {
        try await databasePool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT room_id, last_activity, is_pinned, is_archived, mute_until
                FROM conversation_list_entries WHERE is_archived = ?
                ORDER BY is_pinned DESC, last_activity DESC, room_id ASC
                """, arguments: [isArchived])
            var entries: [ClientConversationListEntry] = []
            // Bound SQL parameter counts while retaining one consistent snapshot.
            for offset in stride(from: 0, to: rows.count, by: 100) {
                entries += try Self.conversationListEntries(Array(rows[offset..<min(offset + 100, rows.count)]), db: db)
            }
            return entries
        }
    }

    /// 按房间集合在单次读事务中增量读取匹配归档状态的会话列表项。
    ///
    /// 若某个房间已被删除或切换到了另一归档视图，则不会出现在结果中，
    /// 调用方据此可将其从当前内存视图中移除。
    public nonisolated func conversationListEntries(roomIDs: [RoomID], isArchived: Bool) async throws -> [ClientConversationListEntry] {
        guard !roomIDs.isEmpty else { return [] }
        let uniqueRoomIDs = Array(Set(roomIDs.map(\.rawValue)))
        return try await databasePool.read { db in
            var matchedRows: [Row] = []
            for offset in stride(from: 0, to: uniqueRoomIDs.count, by: 100) {
                let slice = Array(uniqueRoomIDs[offset..<min(offset + 100, uniqueRoomIDs.count)])
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ", ")
                var arguments: [any DatabaseValueConvertible] = [isArchived]
                arguments.append(contentsOf: slice)
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT room_id, last_activity, is_pinned, is_archived, mute_until
                    FROM conversation_list_entries
                    WHERE is_archived = ? AND room_id IN (\(placeholders))
                    ORDER BY is_pinned DESC, last_activity DESC, room_id ASC
                    """,
                    arguments: StatementArguments(arguments)
                )
                matchedRows.append(contentsOf: rows)
            }
            guard !matchedRows.isEmpty else { return [] }
            var entries: [ClientConversationListEntry] = []
            for offset in stride(from: 0, to: matchedRows.count, by: 100) {
                entries += try Self.conversationListEntries(Array(matchedRows[offset..<min(offset + 100, matchedRows.count)]), db: db)
            }
            return entries
        }
    }

    /// 通过物化排序索引读取一页收件箱或归档列表。
    ///
    /// 键集谓词与索引顺序完全一致，且本页全部细节都在同一读事务内补齐。
    ///
    /// - Parameters:
    ///   - isArchived: 是否读取归档列表。
    ///   - cursor: 上一页游标。
    ///   - limit: 本页最多返回的条数。
    /// - Returns: 会话列表分页。
    /// - Throws: 参数越界或数据库读取失败时抛出。
    public nonisolated func conversationListPage(
        isArchived: Bool,
        before cursor: ClientConversationListCursor? = nil,
        limit: Int = 50
    ) async throws -> ClientConversationListPage {
        guard (1 ... 100).contains(limit) else { throw ClientProjectionError.invalidMessagePayload }
        return try await databasePool.read { db in
            let predicate: String
            let arguments: StatementArguments
            if let cursor {
                predicate = """
                    AND (
                        is_pinned < ?
                        OR (is_pinned = ? AND last_activity < ?)
                        OR (is_pinned = ? AND last_activity = ? AND room_id > ?)
                    )
                    """
                arguments = [
                    isArchived,
                    cursor.isPinned,
                    cursor.isPinned,
                    cursor.lastActivity.timeIntervalSince1970,
                    cursor.isPinned,
                    cursor.lastActivity.timeIntervalSince1970,
                    cursor.roomID.rawValue,
                    limit + 1,
                ]
            } else {
                predicate = ""
                arguments = [isArchived, limit + 1]
            }
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT room_id, last_activity, is_pinned, is_archived, mute_until
                FROM conversation_list_entries
                WHERE is_archived = ?
                \(predicate)
                ORDER BY is_pinned DESC, last_activity DESC, room_id ASC
                LIMIT ?
                """,
                arguments: arguments
            )
            let pageRows = Array(rows.prefix(limit))
            guard !pageRows.isEmpty else { return .init(entries: [], nextCursor: nil) }

            let entries = try Self.conversationListEntries(pageRows, db: db)
            let nextCursor: ClientConversationListCursor? = rows.count > limit ? try pageRows.last.map { row in
                try .init(
                    isPinned: row["is_pinned"],
                    lastActivity: Date(timeIntervalSince1970: row["last_activity"] as Double),
                    roomID: .init(row["room_id"] as String)
                )
            } : nil
            return .init(entries: entries, nextCursor: nextCursor)
        }
    }

    private static func decodeConversationState(_ row: Row) throws -> ClientConversationState {
        let muteUntil: Double = row["mute_until"]
        let rawRevision = try projectionStorageUnsigned(row, column: "revision")
        guard let revision = PersonalPreferenceRevision(rawValue: rawRevision) else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return try .init(
            roomID: .init(row["room_id"] as String),
            isPinned: row["is_pinned"],
            isArchived: row["is_archived"],
            muteUntil: muteUntil == 0 ? nil : Date(timeIntervalSince1970: muteUntil),
            updatedAt: Date(timeIntervalSince1970: row["updated_at"] as Double),
            revision: revision
        )
    }

    static func persist(_ projection: ClientConversationState, target: ProjectionTableTarget = .live, db: Database) throws {
        let table = target.table("conversation_states")
        if let prior = try Row.fetchOne(db, sql: "SELECT * FROM \(table) WHERE room_id=?", arguments: [projection.roomID.rawValue]) {
            let previous: Int64 = prior["revision"]
            if previous > projection.revision.signedValue { return }
            if previous == projection.revision.signedValue {
                guard (prior["is_pinned"] as Bool) == projection.isPinned, (prior["is_archived"] as Bool) == projection.isArchived, (prior["mute_until"] as Double) == (projection.muteUntil?.timeIntervalSince1970 ?? 0), (prior["updated_at"] as Double) == projection.updatedAt.timeIntervalSince1970 else { throw ClientProjectionError.invalidMessagePayload }
                return
            }
        }
        try db.execute(sql: "INSERT INTO \(table) (room_id, is_pinned, is_archived, mute_until, updated_at, revision) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(room_id) DO UPDATE SET is_pinned = excluded.is_pinned, is_archived = excluded.is_archived, mute_until = excluded.mute_until, updated_at = excluded.updated_at, revision=excluded.revision", arguments: [projection.roomID.rawValue, projection.isPinned, projection.isArchived, projection.muteUntil?.timeIntervalSince1970 ?? 0, projection.updatedAt.timeIntervalSince1970, projection.revision.signedValue])
    }

    static func persist(_ projection: ClientTimelineActivityProjection, target: ProjectionTableTarget = .live, db: Database) throws {
        let timelineSequence = try storageInteger(projection.timelineSequence)
        let table = target.table("timeline_activity_projections")
        if let row = try Row.fetchOne(db, sql: "SELECT room_id, timeline_sequence, event_type, server_created_at FROM \(table) WHERE source_event_id = ?", arguments: [projection.sourceEventID.rawValue]) {
            guard (row["room_id"] as String) == projection.roomID.rawValue,
                  (try storageInteger(row, column: "timeline_sequence")) == timelineSequence,
                  (row["event_type"] as String) == projection.kind.rawValue,
                  (row["server_created_at"] as Double) == projection.createdAt.timeIntervalSince1970
            else { throw ClientProjectionError.invalidMessagePayload }
            return
        }
        try db.execute(sql: "INSERT INTO \(table) (source_event_id, room_id, timeline_sequence, event_type, server_created_at) VALUES (?, ?, ?, ?, ?)", arguments: [projection.sourceEventID.rawValue, projection.roomID.rawValue, timelineSequence, projection.kind.rawValue, projection.createdAt.timeIntervalSince1970])
    }

    static func persist(_ projection: ClientDirectSendingCapability, target: ProjectionTableTarget = .live, db: Database) throws {
        let table = target.table("direct_sending_capabilities")
        let version = try storageInteger(projection.stateVersion)
        guard version > 0 else { throw ClientProjectionError.invalidMessagePayload }
        if let row = try Row.fetchOne(db, sql: "SELECT can_send, state_version, updated_at FROM \(table) WHERE room_id = ?", arguments: [projection.roomID.rawValue]) {
            let existingVersion = try storageInteger(row, column: "state_version")
            guard existingVersion > 0 else { throw ClientSyncError.storageRangeExceeded }
            if existingVersion > version { return }
            if existingVersion == version {
                guard (row["can_send"] as Bool) == projection.canSend,
                      (row["updated_at"] as Double) == projection.updatedAt.timeIntervalSince1970
                else { throw ClientProjectionError.invalidMessagePayload }
                return
            }
        }
        try db.execute(sql: "INSERT INTO \(table) (room_id, can_send, state_version, updated_at) VALUES (?, ?, ?, ?) ON CONFLICT(room_id) DO UPDATE SET can_send = excluded.can_send, state_version = excluded.state_version, updated_at = excluded.updated_at", arguments: [projection.roomID.rawValue, projection.canSend, version, projection.updatedAt.timeIntervalSince1970])
    }

    private static func decodeTimelineActivity(_ row: Row) throws -> ClientTimelineActivityProjection {
        guard let kind = ClientTimelineActivityProjection.Kind(rawValue: row["event_type"] as String) else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return try .init(
            sourceEventID: .init(row["source_event_id"] as String),
            roomID: .init(row["room_id"] as String),
            timelineSequence: projectionStorageUnsigned(row, column: "timeline_sequence"),
            kind: kind,
            createdAt: Date(timeIntervalSince1970: row["server_created_at"] as Double)
        )
    }
}

private enum TimelinePageCandidate {
    case message(ClientMessageProjection)
    case activity(ClientTimelineActivityProjection)

    var timelineSequence: UInt64 {
        switch self {
        case .message(let message): message.timelineSequence
        case .activity(let activity): activity.timelineSequence
        }
    }

    var itemID: String {
        switch self {
        case .message(let message): message.messageID.rawValue
        case .activity(let activity): activity.sourceEventID.rawValue
        }
    }

    var cursor: ClientTimelineCursor {
        .init(timelineSequence: timelineSequence, itemID: itemID, kind: kind)
    }

    var kind: ClientTimelineItemKind {
        switch self { case .message: .message; case .activity: .activity }
    }

    var message: ClientMessageProjection? {
        guard case .message(let message) = self else { return nil }
        return message
    }

    var activity: ClientTimelineActivityProjection? {
        guard case .activity(let activity) = self else { return nil }
        return activity
    }

    static func newerFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        olderFirst(rhs, lhs)
    }

    static func olderFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.timelineSequence != rhs.timelineSequence { return lhs.timelineSequence < rhs.timelineSequence }
        if lhs.itemID != rhs.itemID { return lhs.itemID < rhs.itemID }
        return lhs.kind.rawValue < rhs.kind.rawValue
    }
}
