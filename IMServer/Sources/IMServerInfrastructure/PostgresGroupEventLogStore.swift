import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit

/// 房间事件日志的 PostgreSQL 存储实现。
///
/// 它同时服务群房间与私聊房间：私聊路径只有在用户对与成员策略接受该写入之后才会进入，
/// 并且每次拉取仍会校验成员修订栅栏，因此陈旧唤醒无法泄漏入群前或退群后的载荷。
public struct PostgresGroupEventLogStore: GroupEventLogStore {
    private let database: any Database

    public init(database: any Database) { self.database = database }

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

private func buildHydratedRoomMessagePayload(
    roomSequence: Int64,
    hydratedMessageID: UUID?,
    hydratedRoomID: UUID?,
    hydratedTimelineSequence: Int64?,
    hydratedSenderUserID: UUID?,
    hydratedText: String?,
    hydratedEntitiesJSON: String?,
    hydratedReplyToMessageID: UUID?,
    hydratedForwardedFromMessageID: UUID?,
    hydratedForwardedFromUserID: UUID?,
    hydratedMessageRevision: Int64?,
    hydratedCreatedAtMs: Int64?
) throws -> Data {
    guard let messageID = hydratedMessageID,
          let roomUUID = hydratedRoomID,
          let timelineSeq = hydratedTimelineSequence,
          let senderID = hydratedSenderUserID,
          let text = hydratedText,
          let entitiesJSON = hydratedEntitiesJSON,
          let revision = hydratedMessageRevision,
          let createdAtMs = hydratedCreatedAtMs
    else {
        throw GroupEventLogError.corruptPersistenceState
    }
    let entities = try ServerJSON.decode([MessageEntity].self, from: Data(entitiesJSON.utf8))
    var accepted = IMRoomMessageAcceptedPayload()
    accepted.roomID = roomUUID.wireBytes
    accepted.messageID = messageID.wireBytes
    accepted.roomSequence = try persistenceUnsigned(roomSequence, invalid: GroupEventLogError.corruptPersistenceState)
    accepted.timelineSequence = try persistenceUnsigned(timelineSeq, invalid: GroupEventLogError.corruptPersistenceState)
    accepted.messageRevision = try persistenceUnsigned(revision, invalid: GroupEventLogError.corruptPersistenceState)
    accepted.senderUserID = senderID.wireBytes
    accepted.text = text
    accepted.entities = try entities.map(RealtimeWirePrimitivesCodec.encode(entity:))
    if let reply = hydratedReplyToMessageID {
        accepted.replyToMessageID = reply.wireBytes
    }
    if let fwdMsg = hydratedForwardedFromMessageID {
        accepted.forwardedFromMessageID = fwdMsg.wireBytes
    }
    if let fwdUser = hydratedForwardedFromUserID {
        accepted.forwardedFromUserID = fwdUser.wireBytes
    }
    accepted.serverCreatedAtMs = createdAtMs
    accepted.isWithdrawn = false
    var envelope = IMRoomEventPayload()
    envelope.messageAccepted = accepted
    return try envelope.serializedDeterministicData()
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
    var payload: Data?
    let hydratedMessageID: UUID?
    let hydratedRoomID: UUID?
    let hydratedTimelineSequence: Int64?
    let hydratedSenderUserID: UUID?
    let hydratedText: String?
    let hydratedEntitiesJSON: String?
    let hydratedReplyToMessageID: UUID?
    let hydratedForwardedFromMessageID: UUID?
    let hydratedForwardedFromUserID: UUID?
    let hydratedMessageRevision: Int64?
    let hydratedCreatedAtMs: Int64?
    let payloadIsComplete: Bool
    var resolvedPayload: Data?

    enum CodingKeys: String, CodingKey {
        case hasMoreCandidates = "has_more_candidates"
        case scannedThroughRoomSequence = "scanned_through_room_sequence"
        case trimmedThroughRoomSequence = "trimmed_through_room_sequence"
        case roomKind = "room_kind"
        case actorIsActiveMember = "actor_is_active_member"
        case eventID = "event_id"
        case roomSequence = "room_sequence"
        case eventType = "event_type"
        case payload
        case hydratedMessageID = "hydrated_message_id"
        case hydratedRoomID = "hydrated_room_id"
        case hydratedTimelineSequence = "hydrated_timeline_sequence"
        case hydratedSenderUserID = "hydrated_sender_user_id"
        case hydratedText = "hydrated_text"
        case hydratedEntitiesJSON = "hydrated_entities_json"
        case hydratedReplyToMessageID = "hydrated_reply_to_message_id"
        case hydratedForwardedFromMessageID = "hydrated_forwarded_from_message_id"
        case hydratedForwardedFromUserID = "hydrated_forwarded_from_user_id"
        case hydratedMessageRevision = "hydrated_message_revision"
        case hydratedCreatedAtMs = "hydrated_created_at_ms"
        case payloadIsComplete = "payload_is_complete"
    }

    func resolvePayloadData() throws -> Data {
        if let resolvedPayload { return resolvedPayload }
        if let payload { return payload }
        guard let roomSequence else { throw GroupEventLogError.corruptPersistenceState }
        return try buildHydratedRoomMessagePayload(
            roomSequence: roomSequence,
            hydratedMessageID: hydratedMessageID,
            hydratedRoomID: hydratedRoomID,
            hydratedTimelineSequence: hydratedTimelineSequence,
            hydratedSenderUserID: hydratedSenderUserID,
            hydratedText: hydratedText,
            hydratedEntitiesJSON: hydratedEntitiesJSON,
            hydratedReplyToMessageID: hydratedReplyToMessageID,
            hydratedForwardedFromMessageID: hydratedForwardedFromMessageID,
            hydratedForwardedFromUserID: hydratedForwardedFromUserID,
            hydratedMessageRevision: hydratedMessageRevision,
            hydratedCreatedAtMs: hydratedCreatedAtMs
        )
    }
}

func groupEventProjectionKind(for eventType: String) -> String {
    switch eventType {
    case "room.created": "room"
    case "membership_changed", "group.ownership_transferred", "group.dissolved": "membership"
    case "member.muted", "room.frozen", "room.unfrozen": "moderation"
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
              row.payloadIsComplete
        else { throw GroupEventLogError.corruptPersistenceState }
        let payload = try row.resolvePayloadData()
        return try GroupEventLogEntry(
            sourceEventID: try EventID(eventID.uuidString),
            roomSequence: try persistenceUnsigned(roomSequence, invalid: GroupEventLogError.corruptPersistenceState),
            projectionKind: groupEventProjectionKind(for: eventType),
            payload: payload
        )
    }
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
    var payload: Data?
    let hydratedMessageID: UUID?
    let hydratedRoomID: UUID?
    let hydratedTimelineSequence: Int64?
    let hydratedSenderUserID: UUID?
    let hydratedText: String?
    let hydratedEntitiesJSON: String?
    let hydratedReplyToMessageID: UUID?
    let hydratedForwardedFromMessageID: UUID?
    let hydratedForwardedFromUserID: UUID?
    let hydratedMessageRevision: Int64?
    let hydratedCreatedAtMs: Int64?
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
        case payload
        case hydratedMessageID = "hydrated_message_id"
        case hydratedRoomID = "hydrated_room_id"
        case hydratedTimelineSequence = "hydrated_timeline_sequence"
        case hydratedSenderUserID = "hydrated_sender_user_id"
        case hydratedText = "hydrated_text"
        case hydratedEntitiesJSON = "hydrated_entities_json"
        case hydratedReplyToMessageID = "hydrated_reply_to_message_id"
        case hydratedForwardedFromMessageID = "hydrated_forwarded_from_message_id"
        case hydratedForwardedFromUserID = "hydrated_forwarded_from_user_id"
        case hydratedMessageRevision = "hydrated_message_revision"
        case hydratedCreatedAtMs = "hydrated_created_at_ms"
        case payloadIsComplete = "payload_is_complete"
    }

    func resolvePayloadData() throws -> Data {
        if let payload { return payload }
        guard let roomSequence else { throw GroupEventLogError.corruptPersistenceState }
        return try buildHydratedRoomMessagePayload(
            roomSequence: roomSequence,
            hydratedMessageID: hydratedMessageID,
            hydratedRoomID: hydratedRoomID,
            hydratedTimelineSequence: hydratedTimelineSequence,
            hydratedSenderUserID: hydratedSenderUserID,
            hydratedText: hydratedText,
            hydratedEntitiesJSON: hydratedEntitiesJSON,
            hydratedReplyToMessageID: hydratedReplyToMessageID,
            hydratedForwardedFromMessageID: hydratedForwardedFromMessageID,
            hydratedForwardedFromUserID: hydratedForwardedFromUserID,
            hydratedMessageRevision: hydratedMessageRevision,
            hydratedCreatedAtMs: hydratedCreatedAtMs
        )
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
              row.payloadIsComplete
        else { throw GroupEventLogError.corruptPersistenceState }
        let payload = try row.resolvePayloadData()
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
