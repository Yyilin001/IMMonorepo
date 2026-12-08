import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// 房间事件日志的 PostgreSQL 存储实现。
///
/// 它同时服务群房间与私聊房间：私聊路径只有在用户对与成员策略接受该写入之后才会进入，
/// 并且每次拉取仍会校验成员修订栅栏，因此陈旧唤醒无法泄漏入群前或退群后的载荷。
public struct PostgresGroupEventLogStore: GroupEventLogStore {
    private let database: any Database

    public init(database: any Database) { self.database = database }

    /// 按房间序号拉取一页事件。
    ///
    /// 起始序号需可表示为合法游标，分页大小需落在服务上限内；
    /// 拉取前会校验房间存在性与发起者的当前成员资格。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间。
    ///   - actorUserID: 发起拉取的用户。
    ///   - afterRoomSequence: 起始序号。
    ///   - pageSize: 本页条数。
    /// - Returns: 事件分页。
    /// - Throws: 参数越界时抛出 ``GroupEventLogError/invalidRequest``；
    ///   标识非法或连接不支持 SQL 时抛出
    ///   ``GroupEventLogError/corruptPersistenceState``；房间不存在或发起者非成员时抛出对应错误。
    public func pull(roomID: RoomID, actorUserID: UserID, afterRoomSequence: UInt64, pageSize: Int) async throws -> GroupEventLogPage {
        guard let cursor = try? RoomCursor(afterRoomSequence),
              (1 ... GroupEventLogService.maximumPageSize).contains(pageSize)
        else { throw GroupEventLogError.invalidRequest }
        guard let sql = database as? any SQLDatabase,
              let roomUUID = UUID(uuidString: roomID.rawValue),
              let actorUUID = UUID(uuidString: actorUserID.rawValue)
        else { throw GroupEventLogError.corruptPersistenceState }

        let rows = try await sql.raw(groupEventPullQuery(room: "\(bind: roomUUID)",
            viewer: "\(bind: actorUUID)", cursor: "\(bind: cursor.signedValue)",
            pageLimit: "\(bind: pageSize)", candidateLimit: "\(bind: pageSize + 1)"))
            .all(decoding: GroupEventLogRow.self)

        return try decodeGroupEventPull(rows, roomID: roomID, afterRoomSequence: afterRoomSequence)
    }

    public func pullTail(
        roomID: RoomID,
        actorUserID: UserID,
        beforeRoomSequence: UInt64,
        pageSize: Int
    ) async throws -> GroupEventTailLogPage {
        guard let before = try? RoomCursor(beforeRoomSequence),
              (1 ... GroupEventLogService.maximumPageSize).contains(pageSize)
        else { throw GroupEventLogError.invalidRequest }
        guard let sql = database as? any SQLDatabase,
              let roomUUID = UUID(uuidString: roomID.rawValue),
              let actorUUID = UUID(uuidString: actorUserID.rawValue)
        else { throw GroupEventLogError.corruptPersistenceState }

        let rows = try await sql.raw(groupEventTailPullQuery(
            room: "\(bind: roomUUID)",
            viewer: "\(bind: actorUUID)",
            beforeSequence: "\(bind: before.signedValue)",
            pageLimit: "\(bind: pageSize)",
            candidateLimit: "\(bind: pageSize + 1)"
        )).all(decoding: GroupEventTailLogRow.self)

        return try decodeGroupEventTailPull(rows, roomID: roomID)
    }

    /// 校验订阅资格并返回当前水位与成员修订。
    ///
    /// 与拉取路径共用同一套房间与成员校验，因此订阅成功即代表该连接在当前修订下具备资格。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间。
    ///   - actorUserID: 发起订阅的用户。
    /// - Returns: 订阅结果。
    /// - Throws: 房间不存在、发起者非成员或持久化失败时抛出。
    public func subscribe(roomID: RoomID, actorUserID: UserID) async throws -> GroupEventSubscription {
        guard let sql = database as? any SQLDatabase else {
            throw GroupEventLogError.corruptPersistenceState
        }
        let room = try await authorizedRoom(roomID: roomID, actorUserID: actorUserID, sql: sql)
        return try .init(
            roomID: roomID,
            highWatermark: try persistenceUnsigned(room.roomSequence, invalid: GroupEventLogError.corruptPersistenceState),
            membershipRevision: try persistenceUnsigned(room.membershipRevision, invalid: GroupEventLogError.corruptPersistenceState)
        )
    }

    /// 校验房间与发起者资格。
    ///
    /// 群房间与私聊房间使用同一套游标协议。私聊房间只有在用户对与成员策略接受该写入之后
    /// 才会进入此路径；每次拉取仍会校验下方的修订栅栏，因此陈旧唤醒绝不会泄漏入群前或
    /// 退群后的载荷。标准群仍只是预览用途：除非房间显式配置为混合事件日志模式，
    /// 其投递流依然是权威。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间。
    ///   - actorUserID: 发起拉取的用户。
    ///   - sql: 当前使用的数据库连接。
    /// - Returns: 房间与成员状态行。
    /// - Throws: 房间不存在时抛出 ``GroupEventLogError/roomNotFound``；
    ///   发起者非成员时抛出 ``GroupEventLogError/actorNotMember``。
    private func authorizedRoom(
        roomID: RoomID,
        actorUserID: UserID,
        sql: any SQLDatabase
    ) async throws -> GroupEventLogRoomRow {
        guard let roomUUID = UUID(uuidString: roomID.rawValue),
              let actorUUID = UUID(uuidString: actorUserID.rawValue)
        else { throw GroupEventLogError.corruptPersistenceState }
        guard let room = try await sql.raw("""
            SELECT room_sequence, membership_revision, room_kind,
                   EXISTS (
                       SELECT 1 FROM im.room_memberships AS membership
                       WHERE membership.room_id = rooms.room_id
                         AND membership.user_id = \(bind: actorUUID)
                         AND membership.joined_revision <= rooms.membership_revision
                         AND (membership.left_revision IS NULL OR membership.left_revision > rooms.membership_revision)
                   ) AS actor_is_active_member
            FROM im.rooms AS rooms
            WHERE rooms.room_id = \(bind: roomUUID)
            """).first(decoding: GroupEventLogRoomRow.self)
        else { throw GroupEventLogError.roomNotFound }
        guard room.roomKind == "group" || room.roomKind == "direct" else {
            throw GroupEventLogError.roomNotFound
        }
        guard room.actorIsActiveMember else { throw GroupEventLogError.actorNotMember }
        return room
    }


}

private struct GroupEventLogRoomRow: Decodable {
    let roomSequence: Int64
    let membershipRevision: Int64
    let roomKind: String
    let actorIsActiveMember: Bool
    enum CodingKeys: String, CodingKey {
        case roomSequence = "room_sequence"
        case membershipRevision = "membership_revision"
        case roomKind = "room_kind"
        case actorIsActiveMember = "actor_is_active_member"
    }
}

struct GroupEventLogRow: Decodable {
    let hasMoreCandidates: Bool
    let scannedThroughRoomSequence: Int64
    let trimmedThroughRoomSequence: Int64
    let roomKind: String
    let actorIsActiveMember: Bool
    let eventID: UUID?
    let roomSequence: Int64?
    let eventType: String?
    var payloadJSON: String?
    let payloadIsComplete: Bool
    enum CodingKeys: String, CodingKey {
        case hasMoreCandidates = "has_more_candidates"
        case scannedThroughRoomSequence = "scanned_through_room_sequence"
        case trimmedThroughRoomSequence = "trimmed_through_room_sequence"
        case roomKind = "room_kind"
        case actorIsActiveMember = "actor_is_active_member"
        case eventID = "event_id"
        case roomSequence = "room_sequence"
        case eventType = "event_type"
        case payloadJSON = "payload_json"
        case payloadIsComplete = "payload_is_complete"
    }
}

func groupEventProjectionKind(for eventType: String) -> String {
    switch eventType {
    case "room.created": "room"
    case "membership_changed", "group.ownership_transferred", "group.dissolved": "membership"
    case "member.muted", "room.frozen", "room.unfrozen": "moderation"
    case "message.reaction_changed": "message_reaction"
    case "message.pinned_changed", "group.announcement_changed", "group.role_permissions_changed", "group.member_role_changed", "group.avatar_changed", "group.nickname_changed": "group_capability"
    default: "message"
    }
}

func decodeGroupEventPull(_ rows: [GroupEventLogRow], roomID: RoomID,
    afterRoomSequence: UInt64
) throws -> GroupEventLogPage {
        guard let room = rows.first else { throw GroupEventLogError.roomNotFound }
        guard room.roomKind == "group" || room.roomKind == "direct" else {
            throw GroupEventLogError.roomNotFound
        }
        guard room.actorIsActiveMember else { throw GroupEventLogError.actorNotMember }

        let eventRows = rows.compactMap { $0.eventID == nil ? nil : $0 }
        let hasMore = room.hasMoreCandidates
        let entries: [GroupEventLogEntry] = try eventRows.map { row in
            guard let eventID = row.eventID,
                  let roomSequence = row.roomSequence,
                  let eventType = row.eventType,
                  let payloadJSON = row.payloadJSON,
                  row.payloadIsComplete,
                  let payload = payloadJSON.data(using: .utf8)
            else { throw GroupEventLogError.corruptPersistenceState }
            return try GroupEventLogEntry(
                sourceEventID: try EventID(eventID.uuidString),
                roomSequence: try persistenceUnsigned(roomSequence, invalid: GroupEventLogError.corruptPersistenceState),
                projectionKind: groupEventProjectionKind(for: eventType),
                payload: payload
            )
        }
        // Advance through the inspected candidate window, including invisible
        // events. Only an exhausted pair of sources may advance to the room head.
        let trimmedThrough = try persistenceUnsigned(room.trimmedThroughRoomSequence, invalid: GroupEventLogError.corruptPersistenceState)
        let next = max(afterRoomSequence, try persistenceUnsigned(room.scannedThroughRoomSequence, invalid: GroupEventLogError.corruptPersistenceState))
        return try GroupEventLogPage(
            roomID: roomID,
            events: entries,
            nextRoomSequence: next,
            hasMore: hasMore,
            logTrimmedThroughRoomSequence: trimmedThrough
        )
}

struct GroupEventTailLogRow: Decodable {
    let headRoomSequence: Int64
    let oldestScannedRoomSequence: Int64
    let newestScannedRoomSequence: Int64
    let hasOlderCandidates: Bool
    let trimmedThroughRoomSequence: Int64
    let roomKind: String
    let actorIsActiveMember: Bool
    let eventID: UUID?
    let roomSequence: Int64?
    let eventType: String?
    var payloadJSON: String?
    let payloadIsComplete: Bool

    enum CodingKeys: String, CodingKey {
        case headRoomSequence = "head_room_sequence"
        case oldestScannedRoomSequence = "oldest_scanned_room_sequence"
        case newestScannedRoomSequence = "newest_scanned_room_sequence"
        case hasOlderCandidates = "has_older_candidates"
        case trimmedThroughRoomSequence = "trimmed_through_room_sequence"
        case roomKind = "room_kind"
        case actorIsActiveMember = "actor_is_active_member"
        case eventID = "event_id"
        case roomSequence = "room_sequence"
        case eventType = "event_type"
        case payloadJSON = "payload_json"
        case payloadIsComplete = "payload_is_complete"
    }
}

func decodeGroupEventTailPull(_ rows: [GroupEventTailLogRow], roomID: RoomID) throws -> GroupEventTailLogPage {
    guard let room = rows.first else { throw GroupEventLogError.roomNotFound }
    guard room.roomKind == "group" || room.roomKind == "direct" else {
        throw GroupEventLogError.roomNotFound
    }
    guard room.actorIsActiveMember else { throw GroupEventLogError.actorNotMember }

    let eventRows = rows.compactMap { $0.eventID == nil ? nil : $0 }
    let entries: [GroupEventLogEntry] = try eventRows.map { row in
        guard let eventID = row.eventID,
              let roomSequence = row.roomSequence,
              let eventType = row.eventType,
              let payloadJSON = row.payloadJSON,
              row.payloadIsComplete,
              let payload = payloadJSON.data(using: .utf8)
        else { throw GroupEventLogError.corruptPersistenceState }
        return try GroupEventLogEntry(
            sourceEventID: try EventID(eventID.uuidString),
            roomSequence: try persistenceUnsigned(roomSequence, invalid: GroupEventLogError.corruptPersistenceState),
            projectionKind: groupEventProjectionKind(for: eventType),
            payload: payload
        )
    }
    let head = try persistenceUnsigned(room.headRoomSequence, invalid: GroupEventLogError.corruptPersistenceState)
    let oldest = try persistenceUnsigned(room.oldestScannedRoomSequence, invalid: GroupEventLogError.corruptPersistenceState)
    let newest = try persistenceUnsigned(room.newestScannedRoomSequence, invalid: GroupEventLogError.corruptPersistenceState)
    let trimmed = try persistenceUnsigned(room.trimmedThroughRoomSequence, invalid: GroupEventLogError.corruptPersistenceState)
    return try GroupEventTailLogPage(
        roomID: roomID,
        events: entries,
        oldestReturnedSequence: oldest,
        newestReturnedSequence: newest,
        headRoomSequence: head,
        hasOlder: room.hasOlderCandidates,
        logTrimmedThroughRoomSequence: trimmed
    )
}
