import Foundation
import IMCore
import PostgresNIO
import SQLKit

/// 面向更丰富内容路径的标量等价实现。
///
/// 完成台账中不保留正文、实体 URL、媒体展示信息或当前投影。
func sendCompletionCTE(
    fingerprint: SendMessageFingerprint,
    eventID: UUID,
    acceptedMembershipRevision: Int64,
    groupCapacityClass: GroupCapacityClass?,
    mentionedUserIDs: [UUID],
    mentionsEveryone: Bool
) -> SQLQueryString {
    """
    \(unsafeRaw: SendSuccessMetadata.cte)
    , completion_insert AS (
        INSERT INTO im.message_send_completions
            (room_id, sender_user_id, client_message_id,
             fingerprint_version, request_fingerprint, message_id, event_id,
             room_sequence, timeline_sequence, accepted_membership_revision,
             group_capacity_class, direct_recipient_user_id, created_at,
             submission_deadline,
             dispatch_mentioned_user_ids, dispatch_mentions_everyone,
             operation_fingerprint, operation_resolved_at_ms)
        SELECT message.room_id, message.sender_user_id, message.client_message_id,
               \(bind: Int16(fingerprint.version)), \(bind: fingerprint.digest),
               message.message_id, \(bind: eventID), message.room_sequence,
               message.timeline_sequence, \(bind: acceptedMembershipRevision),
               \(bind: groupCapacityClass?.rawValue),
               CASE WHEN pair.lower_user_id = message.sender_user_id THEN pair.higher_user_id
                    WHEN pair.higher_user_id = message.sender_user_id THEN pair.lower_user_id END,
               message.created_at,
               CASE WHEN metadata.submission_deadline_ms IS NOT NULL THEN
                        (TIMESTAMPTZ '1970-01-01 00:00:00+00'
                         + (metadata.submission_deadline_ms / 86400000) * INTERVAL '1 day'
                         + (metadata.submission_deadline_ms % 86400000) * INTERVAL '1 millisecond')
                    ELSE message.created_at + INTERVAL '24 hours'
               END,
               \(bind: mentionedUserIDs)::uuid[], \(bind: mentionsEveryone),
               metadata.operation_fingerprint,
               metadata.operation_resolved_at_ms
        FROM message_insert AS message
        LEFT JOIN im.direct_room_pairs AS pair ON pair.room_id = message.room_id
        \(unsafeRaw: SendSuccessMetadata.join)
        RETURNING message_id
    )
    """
}
