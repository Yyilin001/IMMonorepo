import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import IMServerContracts
import SQLKit

/// 面向 iOS `NotificationServiceExtension` 的通知展示富化查询存储。
///
/// 在单次只读数据库快照中严格核对：
/// 1. 账号未停用且当前为房间有效成员；
/// 2. 请求者在消息最初接受的成员修订处具备历史可见权限（遵循离群空档隔离）；
/// 3. 消息撤回/编辑可见性（不越权泄露离群期间的编辑正文）；
/// 4. 接收者视角的会话标题（群名称或私聊备注/昵称）、发送者副标题（群昵称/备注/昵称）与附件类型摘要。
public struct PostgresPushNotificationResolver: PushNotificationContentResolving {
    private let database: any Database

    public init(database: any Database) {
        self.database = database
    }

    public func resolve(
        actorUserID: UserID,
        request: PushNotificationResolveRequest,
        now: Date
    ) async throws -> ResolvedPushNotificationContent {
        guard postgresTimestampCanEncode(now),
              let sql = database as? any SQLDatabase else {
            throw PushNotificationResolveError.unavailable
        }
        guard let actorUUID = actorUserID.uuidValue,
              let roomUUID = request.roomID.uuidValue,
              let messageUUID = request.messageID.uuidValue
        else {
            throw PushNotificationResolveError.invalidRequest
        }

        let badgeSubquery = unreadBadgeCountSQL(userUUID: actorUUID, now: now)
        guard let row = try await sql.raw("""
            WITH gate AS (
                SELECT EXISTS (
                    SELECT 1 FROM im.account_disables WHERE user_id = \(bind: actorUUID)
                ) AS actor_disabled
            ),
            target AS (
                SELECT room.room_kind,
                       room.dissolved_at IS NOT NULL AS is_dissolved,
                       EXISTS (
                           SELECT 1 FROM im.room_memberships AS cur
                           WHERE cur.room_id = room.room_id
                             AND cur.user_id = \(bind: actorUUID)
                             AND cur.left_revision IS NULL
                             AND cur.joined_revision <= room.membership_revision
                       ) AS currently_member,
                       EXISTS (
                           SELECT 1 FROM im.user_room_preferences AS pref
                           WHERE pref.room_id = room.room_id
                             AND pref.user_id = \(bind: actorUUID)
                             AND pref.mute_until > \(bind: now)
                       ) AS room_muted,
                       grp.title AS group_title,
                       msg.withdrawn_at IS NOT NULL AS is_withdrawn,
                       msg.content_revision,
                       msg.text_body AS current_text_body,
                       accepted.revision AS accepted_revision,
                       CASE
                           WHEN accepted.revision IS NULL THEN false
                           ELSE EXISTS (
                               SELECT 1 FROM im.room_memberships AS hm
                               WHERE hm.room_id = room.room_id
                                 AND hm.user_id = \(bind: actorUUID)
                                 AND hm.joined_revision <= accepted.revision
                                 AND (hm.left_revision IS NULL OR hm.left_revision > accepted.revision)
                           )
                       END AS authorized_at_acceptance,
                       visible_edit.visible_revision,
                       edit_snapshot.payload AS edit_snapshot_payload,
                       alias.remark_name AS sender_remark_name,
                       nick.nickname AS sender_group_nickname,
                       CASE WHEN profile.state = 'active' THEN profile.display_name ELSE NULL END AS sender_display_name,
                       primary_media.primary_media_content_type,
                       COALESCE(primary_media.has_media, 0)::bigint AS media_count
                FROM gate
                JOIN im.rooms AS room
                  ON NOT gate.actor_disabled
                 AND room.room_id = \(bind: roomUUID)
                JOIN im.messages AS msg
                  ON msg.room_id = room.room_id
                 AND msg.message_id = \(bind: messageUUID)
                LEFT JOIN im.group_rooms AS grp ON grp.room_id = room.room_id
                LEFT JOIN im.room_events AS acc_event
                  ON msg.accepted_event_storage = 'room_event'
                 AND acc_event.room_id = msg.room_id
                 AND acc_event.room_sequence = msg.room_sequence
                 AND acc_event.event_type = 'message.accepted'
                 AND acc_event.message_id = msg.message_id
                CROSS JOIN LATERAL (
                    SELECT CASE msg.accepted_event_storage
                        WHEN 'message_row' THEN msg.accepted_membership_revision
                        WHEN 'room_event' THEN acc_event.committed_membership_revision
                    END AS revision
                ) AS accepted
                LEFT JOIN LATERAL (
                    SELECT ev.message_revision AS visible_revision
                    FROM im.message_edit_visibility AS ev
                    WHERE msg.content_revision > 1
                      AND ev.room_id = msg.room_id
                      AND ev.message_id = msg.message_id
                      AND ev.message_revision BETWEEN 2 AND msg.content_revision
                      AND EXISTS (
                          SELECT 1 FROM im.room_memberships AS hm
                          WHERE hm.room_id = msg.room_id
                            AND hm.user_id = \(bind: actorUUID)
                            AND hm.joined_revision <= ev.committed_membership_revision
                            AND (hm.left_revision IS NULL OR hm.left_revision > ev.committed_membership_revision)
                      )
                    ORDER BY ev.message_revision DESC
                    LIMIT 1
                ) AS visible_edit ON true
                LEFT JOIN im.message_projection_states AS edit_snapshot
                  ON msg.content_revision > 1
                 AND edit_snapshot.message_id = msg.message_id
                 AND edit_snapshot.message_revision = COALESCE(visible_edit.visible_revision, 1)
                 AND edit_snapshot.variant_key = 0
                LEFT JOIN LATERAL (
                    SELECT 1 AS has_media,
                           mo.content_type AS primary_media_content_type
                    FROM im.message_media_references AS ref
                    JOIN im.media_objects AS mo ON mo.media_id = ref.media_id
                    WHERE ref.message_id = msg.message_id
                      AND ref.revoked_at IS NULL
                    ORDER BY ref.ordinal ASC
                    LIMIT 1
                ) AS primary_media ON true
                LEFT JOIN im.user_contact_aliases AS alias
                  ON alias.owner_user_id = \(bind: actorUUID)
                 AND alias.target_user_id = msg.sender_user_id
                LEFT JOIN im.room_member_nicknames AS nick
                  ON nick.room_id = room.room_id
                 AND nick.user_id = msg.sender_user_id
                LEFT JOIN im.public_user_profiles AS profile
                  ON profile.user_id = msg.sender_user_id
                LIMIT 1
            )
            SELECT gate.actor_disabled,
                   target.room_kind IS NOT NULL AS message_found,
                   target.room_kind,
                   target.is_dissolved,
                   target.currently_member,
                   target.room_muted,
                   target.group_title,
                   target.is_withdrawn,
                   target.content_revision,
                   target.current_text_body,
                   target.accepted_revision,
                   target.authorized_at_acceptance,
                   target.visible_revision,
                   target.edit_snapshot_payload,
                   target.sender_remark_name,
                   target.sender_group_nickname,
                   target.sender_display_name,
                   target.primary_media_content_type,
                   target.media_count,
                   CASE
                       WHEN NOT gate.actor_disabled
                        AND target.room_kind IN ('direct', 'group')
                        AND target.is_dissolved = false
                        AND target.currently_member = true
                        AND target.accepted_revision IS NOT NULL
                        AND target.authorized_at_acceptance = true
                       THEN (\(badgeSubquery))
                       ELSE 0::bigint
                   END AS badge_count
            FROM gate
            LEFT JOIN target ON true
            """).first(decoding: PushNotificationResolveRow.self)
        else {
            throw PushNotificationResolveError.unavailable
        }

        if row.actorDisabled {
            throw PushNotificationResolveError.unauthenticated
        }

        guard row.messageFound,
              let roomKindRaw = row.roomKind,
              let isDissolved = row.isDissolved,
              let currentlyMember = row.currentlyMember,
              let roomMuted = row.roomMuted,
              let isWithdrawn = row.isWithdrawn,
              let contentRevision = row.contentRevision,
              let currentTextBody = row.currentTextBody,
              let mediaCount = row.mediaCount
        else {
            throw PushNotificationResolveError.notFound
        }

        guard !isDissolved,
              currentlyMember,
              row.acceptedRevision != nil,
              row.authorizedAtAcceptance == true
        else {
            throw PushNotificationResolveError.forbidden
        }

        let roomKind: RoomKind
        switch roomKindRaw {
        case "direct": roomKind = .direct
        case "group": roomKind = .group
        default: throw PushNotificationResolveError.unavailable
        }

        let senderLabel = nonEmpty(row.senderRemarkName)
            ?? (roomKind == .group ? nonEmpty(row.senderGroupNickname) : nil)
            ?? nonEmpty(row.senderDisplayName)
            ?? "联系人"

        let title: String
        let subtitle: String?
        switch roomKind {
        case .direct:
            title = senderLabel
            subtitle = nil
        case .group:
            title = nonEmpty(row.groupTitle) ?? "群聊"
            subtitle = senderLabel
        }

        let badgeCount = Int(max(0, min(Int64(accountUnreadBadgeCountCap), row.badgeCount)))

        if isWithdrawn {
            return ResolvedPushNotificationContent(
                roomKind: roomKind,
                title: title,
                subtitle: subtitle,
                body: "撤回了一条消息",
                isWithdrawn: true,
                isRoomMuted: roomMuted,
                badgeCount: badgeCount
            )
        }

        let targetRevision = row.visibleRevision ?? 1
        let resolvedText: String
        if contentRevision == targetRevision {
            resolvedText = currentTextBody
        } else if let snapshotBytes = row.editSnapshotPayload,
                  let snapshotWire = try? IMRoomMessageAcceptedPayload(serializedBytes: snapshotBytes) {
            resolvedText = snapshotWire.text
        } else {
            resolvedText = ""
        }

        let previewBody = Self.formatPreviewBody(
            text: resolvedText,
            mediaCount: Int(mediaCount),
            primaryMediaContentType: row.primaryMediaContentType
        )
        return ResolvedPushNotificationContent(
            roomKind: roomKind,
            title: title,
            subtitle: subtitle,
            body: previewBody,
            isWithdrawn: false,
            isRoomMuted: roomMuted,
            badgeCount: badgeCount
        )
    }

    static func formatPreviewBody(
        text: String,
        mediaCount: Int,
        primaryMediaContentType: String?
    ) -> String {
        let trimmed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let mediaTag: String?
        if mediaCount > 0 {
            let lower = (primaryMediaContentType ?? "").lowercased()
            if lower.hasPrefix("image/") {
                mediaTag = "[图片]"
            } else if lower.hasPrefix("video/") {
                mediaTag = "[视频]"
            } else if lower.hasPrefix("audio/") {
                mediaTag = "[语音]"
            } else {
                mediaTag = "[文件]"
            }
        } else {
            mediaTag = nil
        }

        let combined: String
        switch (mediaTag, trimmed.isEmpty) {
        case (let tag?, true):
            combined = tag
        case (let tag?, false):
            combined = "\(tag) \(trimmed)"
        case (nil, false):
            combined = trimmed
        case (nil, true):
            combined = "你收到了一条新消息"
        }
        if combined.count <= 160 {
            return combined
        }
        return String(combined.prefix(160)) + "…"
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

let accountUnreadBadgeCountCap = RoomSynchronizationState.unreadBadgeLimit
private struct UnreadBadgeCountRow: Decodable { let value: Int64 }

/// Keep the same indexed, bounded candidate scan for APNs and both owner snapshot queries.
func unreadMessageRowsSQL(schema: String, room: SQLQueryString, viewer: SQLQueryString,
                          readThrough: SQLQueryString) -> SQLQueryString {
    """
    SELECT 1
    FROM unnest(ARRAY[0::smallint, 1::smallint, 2::smallint, 3::smallint]) AS band
    JOIN \(unsafeRaw: schema).messages AS m
      ON (((m.room_sequence / 64) % 4)::smallint) = band
     AND m.room_id = \(room)
     AND m.room_sequence > \(readThrough)
     AND m.withdrawn_at IS NULL
    WHERE m.sender_user_id <> \(viewer)
    LIMIT \(bind: accountUnreadBadgeCountCap)
    """
}

func unreadBadgeCountSQL(userUUID: UUID, now: Date) -> SQLQueryString {
    let unread = unreadMessageRowsSQL(schema: "im", room: "eligible_rooms.room_id", viewer: "\(bind: userUUID)",
                                      readThrough: "eligible_rooms.read_through_sequence")
    return """
    SELECT COUNT(*)::bigint AS value
    FROM (
        SELECT 1
        FROM (
            SELECT r.room_id,
                   COALESCE(rr.read_through_room_sequence, 0) AS read_through_sequence
            FROM im.room_memberships AS cur
            JOIN im.rooms AS r
              ON r.room_id = cur.room_id
             AND r.dissolved_at IS NULL
             AND cur.joined_revision <= r.membership_revision
            LEFT JOIN im.room_read_receipts AS rr
              ON rr.room_id = r.room_id
             AND rr.user_id = \(bind: userUUID)
            LEFT JOIN im.user_room_preferences AS pref
              ON pref.user_id = \(bind: userUUID)
             AND pref.room_id = r.room_id
            WHERE cur.user_id = \(bind: userUUID)
              AND cur.left_revision IS NULL
              AND pref.archived_at IS NULL
              AND (pref.mute_until IS NULL OR pref.mute_until <= \(bind: now))
              AND r.room_sequence > COALESCE(rr.read_through_room_sequence, 0)
        ) AS eligible_rooms
        CROSS JOIN LATERAL (\(unread)) AS room_unread
        LIMIT \(bind: accountUnreadBadgeCountCap)
    ) AS bounded_unread
    """
}

/// 计算指定用户在全账号未解散、未归档、未静音会话中的非本人未撤回未读消息总数（跨全会话短路上限 `500`）。
func queryAccountUnreadBadgeCount(
    userUUID: UUID,
    now: Date,
    on sql: any SQLDatabase
) async throws -> Int {
    let count = try await sql.raw(
        unreadBadgeCountSQL(userUUID: userUUID, now: now)
    ).first(decoding: UnreadBadgeCountRow.self)?.value ?? 0
    return Int(max(0, min(Int64(accountUnreadBadgeCountCap), count)))
}

private struct PushNotificationResolveRow: Decodable {
    let actorDisabled: Bool
    let messageFound: Bool
    let roomKind: String?
    let isDissolved: Bool?
    let currentlyMember: Bool?
    let roomMuted: Bool?
    let groupTitle: String?
    let isWithdrawn: Bool?
    let contentRevision: Int64?
    let currentTextBody: String?
    let acceptedRevision: Int64?
    let authorizedAtAcceptance: Bool?
    let visibleRevision: Int64?
    let editSnapshotPayload: Data?
    let senderRemarkName: String?
    let senderGroupNickname: String?
    let senderDisplayName: String?
    let primaryMediaContentType: String?
    let mediaCount: Int64?
    let badgeCount: Int64

    enum CodingKeys: String, CodingKey {
        case actorDisabled = "actor_disabled"
        case messageFound = "message_found"
        case roomKind = "room_kind"
        case isDissolved = "is_dissolved"
        case currentlyMember = "currently_member"
        case roomMuted = "room_muted"
        case groupTitle = "group_title"
        case isWithdrawn = "is_withdrawn"
        case contentRevision = "content_revision"
        case currentTextBody = "current_text_body"
        case acceptedRevision = "accepted_revision"
        case authorizedAtAcceptance = "authorized_at_acceptance"
        case visibleRevision = "visible_revision"
        case editSnapshotPayload = "edit_snapshot_payload"
        case senderRemarkName = "sender_remark_name"
        case senderGroupNickname = "sender_group_nickname"
        case senderDisplayName = "sender_display_name"
        case primaryMediaContentType = "primary_media_content_type"
        case mediaCount = "media_count"
        case badgeCount = "badge_count"
    }
}
