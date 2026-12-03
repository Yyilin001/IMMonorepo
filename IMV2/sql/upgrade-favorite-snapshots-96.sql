-- Offline cutover for schema 95. Run via psql on the fixed application database.
-- Drain the old user projector before stopping the services. Do not drain the
-- favorite outbox: pending bookmark writes are intentionally retired.
\set ON_ERROR_STOP on
BEGIN;
LOCK TABLE im_v2.schema_contract IN ACCESS EXCLUSIVE MODE;
SELECT EXISTS (SELECT 1 FROM im_v2.schema_contract WHERE schema_id = 'im-v2-current-96') AS already_upgraded \gset
\if :already_upgraded
COMMIT;
\else
DO $$ BEGIN
    IF (SELECT schema_id FROM im_v2.schema_contract) IS DISTINCT FROM 'im-v2-current-95' THEN
        RAISE EXCEPTION 'favorite snapshot cutover requires schema 95';
    END IF;
END $$;
CREATE TEMP TABLE retired_favorite_users ON COMMIT DROP AS
    SELECT user_id FROM im_v2.user_message_favorites
    UNION SELECT user_id FROM im_v2.user_sync_log WHERE projection_kind='message_favorite'
    UNION SELECT user_id FROM im_v2.user_projection_versions WHERE projection_kind='message_favorite'
    UNION SELECT user_id FROM im_v2.user_projection_effects WHERE projection_kind='message_favorite'
    UNION SELECT user_id FROM im_v2.user_state_event_receipts WHERE projection_kind='message_favorite'
    UNION SELECT user_id FROM im_v2.user_state_event_outbox WHERE projection_kind='message_favorite'
    UNION SELECT actor_user_id FROM im_v2.personal_preference_operation_receipts WHERE kind='messageFavorite';
CREATE UNIQUE INDEX ON retired_favorite_users(user_id);
-- Removing records ahead of the projector would leave holes in its input.
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM im_v2.user_sync_log l
        LEFT JOIN im_v2.user_projection_checkpoints c USING(user_id)
        WHERE l.projection_kind='message_favorite' AND l.user_sync_sequence > COALESCE(c.projected_sequence,0)) THEN
        RAISE EXCEPTION 'project pending bookmark log records with schema 95 before retrying the cutover';
    END IF;
END $$;
-- Keep the other domains' log entries. Readers below the retired positions
-- rebuild from the already materialized projection checkpoint.
INSERT INTO im_v2.user_sync_retention(user_id,compacted_through_sequence,updated_at)
SELECT user_id, max(user_sync_sequence), now() FROM im_v2.user_sync_log
WHERE projection_kind='message_favorite' GROUP BY user_id
ON CONFLICT(user_id) DO UPDATE
SET compacted_through_sequence=greatest(im_v2.user_sync_retention.compacted_through_sequence,excluded.compacted_through_sequence),updated_at=now();
-- Retire issued cursors, cached snapshot pages, and pending reset tickets for
-- these accounts only. Preserve every unrelated account's synchronization.
DELETE FROM im_v2.sync_tokens WHERE user_id IN (SELECT user_id FROM retired_favorite_users);
UPDATE im_v2.device_sync_cursors
SET state='ready', reset_generation=reset_generation+1, acknowledged_sequence=0,
    pending_snapshot_id=NULL,pending_base_sequence=NULL,pending_snapshot_expires_at=NULL,
    completed_snapshot_id=NULL,completed_snapshot_ack_receipt=NULL,
    completed_snapshot_generation=NULL,completed_snapshot_base_sequence=NULL
WHERE user_id IN (SELECT user_id FROM retired_favorite_users);
DELETE FROM im_v2.device_snapshot_resets WHERE user_id IN (SELECT user_id FROM retired_favorite_users);
DELETE FROM im_v2.sync_snapshot_artifacts WHERE user_id IN (SELECT user_id FROM retired_favorite_users);
DELETE FROM im_v2.user_state_event_outbox WHERE projection_kind='message_favorite';
DELETE FROM im_v2.user_state_event_receipts WHERE projection_kind='message_favorite';
DELETE FROM im_v2.user_projection_effects WHERE projection_kind='message_favorite';
DELETE FROM im_v2.user_projection_versions WHERE projection_kind='message_favorite';
DELETE FROM im_v2.user_sync_log WHERE projection_kind='message_favorite';
ALTER TABLE im_v2.personal_preference_operation_receipts DISABLE TRIGGER personal_preference_operation_immutable;
DELETE FROM im_v2.personal_preference_operation_receipts WHERE kind='messageFavorite';
ALTER TABLE im_v2.personal_preference_operation_receipts ENABLE TRIGGER personal_preference_operation_immutable;
ALTER TABLE im_v2.personal_preference_operation_receipts DROP CONSTRAINT personal_preference_operation_receipts_kind_check;
ALTER TABLE im_v2.personal_preference_operation_receipts ADD CHECK(kind='conversationPreference');
ALTER TABLE im_v2.user_state_event_outbox DROP CONSTRAINT user_state_event_outbox_projection_kind_check;
ALTER TABLE im_v2.user_state_event_receipts DROP CONSTRAINT user_state_event_receipts_projection_kind_check;
ALTER TABLE im_v2.user_state_event_outbox ADD CHECK(projection_kind IN ('room','room_head','membership','direct_room_profile','own_read_watermark','direct_read_receipt','read_receipt_preferences','conversation_state','contact_alias','timeline_activity','direct_sending_capability'));
ALTER TABLE im_v2.user_state_event_receipts ADD CHECK(projection_kind IN ('room','room_head','membership','direct_room_profile','own_read_watermark','direct_read_receipt','read_receipt_preferences','conversation_state','contact_alias','timeline_activity','direct_sending_capability'));
DROP TABLE im_v2.user_message_favorites;
\ir install-account-favorite-snapshots.sql
ALTER TABLE im_v2.schema_contract DROP CONSTRAINT schema_contract_schema_id_check;
ALTER TABLE im_v2.schema_contract ALTER COLUMN schema_id SET DEFAULT 'im-v2-current-96';
UPDATE im_v2.schema_contract SET schema_id='im-v2-current-96';
ALTER TABLE im_v2.schema_contract ADD CONSTRAINT schema_contract_schema_id_check CHECK(schema_id='im-v2-current-96');
COMMIT;
\endif
