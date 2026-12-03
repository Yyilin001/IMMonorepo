-- Run once in a new database after schema.sql, as the publication owner.
BEGIN;
CREATE PUBLICATION imv2_room_dispatch FOR TABLE
    im_v2.message_send_completions (
        event_id, room_id, room_sequence, message_id, accepted_membership_revision,
        sender_user_id, direct_recipient_user_id, group_capacity_class, dispatch_mentioned_user_ids,
        dispatch_mentions_everyone, created_at
    ) WHERE (rejection_code IS NULL),
    im_v2.room_events (
        event_id, room_id, room_sequence, committed_membership_revision, actor_user_id, created_at
    ) WHERE (event_type <> 'message.accepted')
    WITH (publish = 'insert');
COMMIT;
