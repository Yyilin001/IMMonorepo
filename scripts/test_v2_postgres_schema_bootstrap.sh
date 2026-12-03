#!/usr/bin/env bash
set -Eeuo pipefail

# Disposable clean-bootstrap and schema-drift regression. It never reuses the
# developer's local PostgreSQL volume.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"
compose_file="${repo_root}/IMV2/docker-compose.isolated-tests.yml"
schema_file="${repo_root}/IMV2/sql/schema.sql"
schema_contract_query="${repo_root}/IMV2/scripts/current_v2_schema_contract.sql"
project_name="${IMV2_SCHEMA_BOOTSTRAP_PROJECT:-imv2-schema-bootstrap-regression-$$}"
bootstrap_db="imv2_bootstrap_$$"
restore_db="imv2_restore_$$"
work_dir="$(mktemp -d)"

# Native mode uses standard PGHOST/PGPORT/PGUSER credentials and creates only
# uniquely named disposable databases. The connection must allow CREATE DATABASE.
if [[ "${IMV2_SCHEMA_BOOTSTRAP_NATIVE:-0}" == '1' ]]; then
  command -v psql >/dev/null
  admin_psql() { command psql -v ON_ERROR_STOP=1 -d postgres "$@"; }
  psql() { command psql -v ON_ERROR_STOP=1 -d "${bootstrap_db}" "$@"; }
  restore_psql() { command psql -v ON_ERROR_STOP=1 -d "${restore_db}" "$@"; }
  dump_schema() { command pg_dump --schema-only --schema=im_v2 --no-owner --no-privileges --no-comments -d "$1"; }
  dump_topology() { command pg_dump --data-only --table=im_v2.room_recovery_topology --table=im_v2.author_presentation_change_head --table=im_v2.control_housekeeping_cursor --table=im_v2.realtime_partition_leases --table=im_v2.room_dispatch_cdc_checkpoint --no-owner --no-privileges -d "$1"; }
  bootstrap_created=0
  restore_created=0
  cleanup() {
    if [[ "${bootstrap_created}" == 1 ]]; then
      admin_psql -c "DROP DATABASE IF EXISTS ${bootstrap_db}" >/dev/null 2>&1 || true
    fi
    if [[ "${restore_created}" == 1 ]]; then
      admin_psql -c "DROP DATABASE IF EXISTS ${restore_db}" >/dev/null 2>&1 || true
    fi
    rm -rf "${work_dir}"
  }
  trap cleanup EXIT
  admin_psql -c "CREATE DATABASE ${bootstrap_db} TEMPLATE template0" >/dev/null
  bootstrap_created=1
  admin_psql -c "CREATE DATABASE ${restore_db} TEMPLATE template0" >/dev/null
  restore_created=1
else
  command -v docker >/dev/null 2>&1 || {
    printf 'missing required command: docker\n' >&2
    exit 1
  }
  compose=(docker compose --project-name "${project_name}" --file "${compose_file}")
  cleanup() {
    "${compose[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
    rm -rf "${work_dir}"
  }
  trap cleanup EXIT
  "${compose[@]}" up --detach --wait postgres
  bootstrap_db=im_v2_test
  psql() { "${compose[@]}" exec -T postgres psql -v ON_ERROR_STOP=1 -U im_v2_test -d "${bootstrap_db}" "$@"; }
  restore_psql() { "${compose[@]}" exec -T postgres psql -v ON_ERROR_STOP=1 -U im_v2_test -d "${restore_db}" "$@"; }
  dump_schema() { "${compose[@]}" exec -T postgres pg_dump --schema-only --schema=im_v2 --no-owner --no-privileges --no-comments -U im_v2_test -d "$1"; }
  dump_topology() { "${compose[@]}" exec -T postgres pg_dump --data-only --table=im_v2.room_recovery_topology --table=im_v2.author_presentation_change_head --table=im_v2.control_housekeeping_cursor --table=im_v2.realtime_partition_leases --table=im_v2.room_dispatch_cdc_checkpoint --no-owner --no-privileges -U im_v2_test -d "$1"; }
  psql -c "CREATE DATABASE ${restore_db} TEMPLATE template0" >/dev/null
fi
scalar() {
  psql -tAc "$1" | tr -d '[:space:]'
}
current_schema_contract() {
  psql -tA < "${schema_contract_query}" | tr -d '[:space:]'
}

test "$(current_schema_contract)" = 'f'

psql < "${schema_file}" >/dev/null
test "$(current_schema_contract)" = 't'

# A login role named im_v2 makes the schema visible through PostgreSQL's
# default "$user" search path. The catalog contract must also work when
# pg_get_constraintdef / pg_get_indexdef would otherwise omit its qualifier.
visible_schema_contract="$({
  printf '%s\n' 'SET search_path TO im_v2, public;'
  cat "${schema_contract_query}"
} | psql -qAt | tr -d '[:space:]')"
test "${visible_schema_contract}" = 't'

assert_scalar() {
  local label="$1"
  local query="$2"
  local expected="$3"
  local actual
  actual="$(scalar "${query}")"
  if [[ "${actual}" != "${expected}" ]]; then
    printf '%s: expected %s, got %s\n' "${label}" "${expected}" "${actual}" >&2
    exit 1
  fi
}

# Fresh canonical schema, including permanent typed receipts and
# remote-device security metadata. Counts include views and application-only
# triggers; retired ledgers must remain absent rather than be recreated.
assert_scalar 'im_v2 relation count' \
  "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'im_v2'" '176'
assert_scalar 'unused Room Core writer authority' \
  "SELECT count(*) FROM im_v2.room_core_writer WHERE singleton AND epoch = 0 AND incarnation IS NULL" '1'
assert_scalar 'im_v2 index count' \
  "SELECT count(*) FROM pg_indexes WHERE schemaname = 'im_v2'" '380'
assert_scalar 'im_v2 application trigger count' \
  "SELECT count(*) FROM pg_trigger AS trigger JOIN pg_class AS relation ON relation.oid = trigger.tgrelid JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace WHERE namespace.nspname = 'im_v2' AND NOT trigger.tgisinternal" '70'
assert_scalar 'im_v2 function count' \
  "SELECT count(*) FROM pg_proc AS procedure JOIN pg_namespace AS namespace ON namespace.oid = procedure.pronamespace WHERE namespace.nspname = 'im_v2'" '48'
assert_scalar 'fresh CDC source checkpoint' \
  "SELECT count(*) FROM im_v2.room_dispatch_cdc_checkpoint WHERE singleton AND snapshot_lsn IS NULL" '1'

# A successful send must be safe to publish as a binary pgoutput record.
psql <<'SQL' >/dev/null
BEGIN;
CREATE FUNCTION pg_temp.test_send(groups text, peer uuid, mentions uuid[], seq bigint) RETURNS void
LANGUAGE sql AS $$
    WITH room AS (
        INSERT INTO im_v2.rooms(room_id, room_shard_id, capacity_profile_id)
        VALUES(gen_random_uuid(),'room-a','standard') RETURNING room_id
    )
    INSERT INTO im_v2.message_send_completions(room_id,sender_user_id,client_message_id,
        fingerprint_version,request_fingerprint,message_id,event_id,room_sequence,timeline_sequence,
        accepted_membership_revision,group_capacity_class,direct_recipient_user_id,dispatch_mentioned_user_ids,created_at)
    SELECT room_id,gen_random_uuid(),gen_random_uuid(),3,decode(repeat('aa',32),'hex'),
        gen_random_uuid(),gen_random_uuid(),seq,seq,1,groups,peer,mentions,now() FROM room
$$;
DO $$
DECLARE
    mentions uuid[];
    room uuid := gen_random_uuid();
BEGIN
    PERFORM pg_temp.test_send(NULL,gen_random_uuid(),'{}',1);
    PERFORM pg_temp.test_send('large',NULL,array_fill(gen_random_uuid(),ARRAY[20]),1);
    BEGIN
        PERFORM pg_temp.test_send('standard',gen_random_uuid(),'{}',1);
        RAISE EXCEPTION 'contradictory dispatch route accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    FOR mentions IN SELECT * FROM (VALUES
        (ARRAY[NULL::uuid]), (array_fill(gen_random_uuid(),ARRAY[21])),
        (array_fill(gen_random_uuid(),ARRAY[1,1])), (array_fill(gen_random_uuid(),ARRAY[1],ARRAY[0]))
    ) bad(value) LOOP
        BEGIN
            PERFORM pg_temp.test_send('standard',NULL,mentions,1);
            RAISE EXCEPTION 'invalid CDC mention array accepted';
        EXCEPTION WHEN check_violation THEN NULL;
        END;
    END LOOP;
    INSERT INTO im_v2.rooms(room_id,room_kind,room_shard_id,capacity_profile_id) VALUES(room,'direct','room-a','standard');
    BEGIN
        INSERT INTO im_v2.messages(message_id,room_id,room_sequence,timeline_sequence,sender_user_id,client_message_id,
            text_body,created_at,accepted_event_storage,accepted_event_id,is_direct_message_row)
        VALUES(gen_random_uuid(),room,2,1,gen_random_uuid(),gen_random_uuid(),'body',now(),'message_row',gen_random_uuid(),true);
        RAISE EXCEPTION 'message-row event accepted without membership revision';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    INSERT INTO im_v2.messages(message_id,room_id,room_sequence,timeline_sequence,sender_user_id,client_message_id,
        text_body,created_at,accepted_event_storage,accepted_event_id,accepted_membership_revision,is_direct_message_row)
    VALUES(gen_random_uuid(),room,2,1,gen_random_uuid(),gen_random_uuid(),'body',now(),'message_row',gen_random_uuid(),1,true);
    BEGIN
        UPDATE im_v2.messages SET is_direct_message_row=false WHERE room_id=room;
        RAISE EXCEPTION 'direct message accepted into the group visibility index';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO im_v2.room_events(event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at)
        VALUES(gen_random_uuid(),room,2,'room.frozen','{}',1,now());
        RAISE EXCEPTION 'event overlapped a message-row source';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    INSERT INTO im_v2.room_events(event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at)
    VALUES(gen_random_uuid(),room,3,'room.frozen','{}',1,now());
    BEGIN
        INSERT INTO im_v2.room_events(event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at)
        VALUES(gen_random_uuid(),room,3,'room.unfrozen','{}',1,now());
        RAISE EXCEPTION 'two event types occupied the same room cursor';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    BEGIN
        UPDATE im_v2.messages SET room_sequence=3 WHERE room_id=room;
        RAISE EXCEPTION 'message update overlapped a room event';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
END;
$$;
ROLLBACK;
SQL

psql < "${script_dir}/test_v2_room_log_invariants.sql" >/dev/null

# A same-named trigger function is not enough: replacing its body must fail
# readiness, as must a nullable ready-variant constraint or a weakened replay key.
for drift in \
  "CREATE TABLE im_v2.deployment_shard_sources (obsolete boolean);" \
  "ALTER TABLE im_v2.message_send_completions DISABLE TRIGGER completions_log_position_insert;" \
  "ALTER TABLE im_v2.rooms DROP CONSTRAINT rooms_log_trimmed_through_check, ADD CONSTRAINT rooms_log_trimmed_through_check CHECK (log_trimmed_through_room_sequence >= 0);" \
  "ALTER TABLE im_v2.message_projection_states DROP CONSTRAINT message_projection_states_inline_payload_check, ADD CONSTRAINT message_projection_states_inline_payload_check CHECK (true);" \
  "ALTER TABLE im_v2.messages DISABLE TRIGGER messages_log_position_insert;" \
  "ALTER TABLE im_v2.message_send_completions DROP CONSTRAINT message_send_completions_dispatch_route_check, ADD CONSTRAINT message_send_completions_dispatch_route_check CHECK (true);" \
  "DROP INDEX im_v2.room_dispatch_progress_pending_idx;" \
  "DROP INDEX im_v2.account_favorite_snapshots_page;" \
  "ALTER TABLE im_v2.account_favorite_assets DROP CONSTRAINT account_favorite_assets_media_id_fkey;" \
  "DROP INDEX im_v2.rooms_large_dispatch_scan_idx;" \
  "ALTER FUNCTION im_v2.enqueue_user_projection_v8() RESET enable_seqscan;" \
  "CREATE UNIQUE INDEX messages_room_sender_client_key ON im_v2.messages (room_id,sender_user_id,client_message_id);" \
  "DROP INDEX im_v2.messages_room_timeline_sequence_key;" \
  "ALTER TABLE im_v2.message_send_completions DROP CONSTRAINT message_send_completions_pkey;" \
  "ALTER TABLE im_v2.room_events DISABLE TRIGGER room_events_immutable;" \
  "ALTER TABLE im_v2.rooms DISABLE TRIGGER rooms_recovery_fence;" \
  "ALTER TABLE im_v2.group_join_requests DISABLE TRIGGER group_join_review_authority;" \
  'CREATE OR REPLACE FUNCTION im_v2.advance_group_join_review_authority() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END; $$;' \
  "DROP TABLE im_v2.author_presentation_control_changes;" \
  "ALTER TABLE im_v2.user_contact_aliases DISABLE TRIGGER contact_alias_presentation_change;" \
  "DROP TRIGGER relationship_presentation_change ON im_v2.social_relationship_revisions;" \
  "ALTER TABLE im_v2.social_block_revisions DISABLE TRIGGER user_block_presentation_change;" \
  "ALTER FUNCTION im_v2.append_author_presentation_control_change(text,uuid,uuid,bigint) IMMUTABLE;" \
  "DROP INDEX im_v2.author_presentation_control_changes_cleanup_idx;" \
  "DROP TABLE im_v2.author_presentation_change_head;" \
  "ALTER TABLE im_v2.profile_security_invalidation_outbox DROP CONSTRAINT profile_security_invalidation_outbox_profile_state_check;" \
  "ALTER TABLE im_v2.public_profile_update_outbox DISABLE TRIGGER public_profile_update_sequence;" \
  "ALTER TABLE im_v2.public_profile_update_outbox ALTER COLUMN publication_sequence DROP NOT NULL;" \
  "ALTER TABLE im_v2.public_profile_update_outbox DROP CONSTRAINT public_profile_update_outbox_publication_sequence_key;" \
  'CREATE OR REPLACE FUNCTION im_v2.sequence_public_profile_update() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END; $$;' \
  "CREATE TABLE im_v2.mention_push_wake_intents (obsolete boolean);" \
  "ALTER TABLE im_v2.push_wake_outbox ADD FOREIGN KEY (source_event_id) REFERENCES im_v2.room_events(event_id);" \
  "DROP INDEX im_v2.account_password_login_rate_limits_cleanup_idx;" \
  "DROP TABLE im_v2.message_edit_visibility;" \
  "ALTER TABLE im_v2.message_edit_visibility DROP CONSTRAINT message_edit_visibility_pkey;" \
  "ALTER TABLE im_v2.message_edit_visibility ALTER COLUMN committed_membership_revision DROP NOT NULL;" \
  "DROP INDEX im_v2.message_send_completions_dispatch_sequence_idx; CREATE UNIQUE INDEX message_send_completions_dispatch_sequence_idx ON im_v2.message_send_completions (room_id,room_sequence) INCLUDE (event_id) WHERE rejection_code IS NULL;" \
  "DROP INDEX im_v2.message_edit_visibility_latest_idx;" \
  "DROP TRIGGER room_events_capture_message_edit_visibility ON im_v2.room_events;" \
  "ALTER TABLE im_v2.room_events DISABLE TRIGGER room_events_capture_message_edit_visibility;" \
  "DROP TRIGGER message_edit_visibility_immutable ON im_v2.message_edit_visibility;" \
  'CREATE OR REPLACE FUNCTION im_v2.capture_message_edit_visibility() RETURNS trigger LANGUAGE plpgsql VOLATILE AS $$ BEGIN RETURN NEW; END; $$;' \
  'CREATE OR REPLACE FUNCTION im_v2.reject_message_edit_visibility_mutation() RETURNS trigger LANGUAGE plpgsql VOLATILE AS $$ BEGIN RETURN OLD; END; $$;' \
  "DROP TABLE im_v2.resource_import_source_closures;" \
  "ALTER TABLE im_v2.resource_import_source_closures DROP CONSTRAINT resource_import_source_closures_pkey;" \
  "ALTER TABLE im_v2.resource_import_source_closures DROP CONSTRAINT resource_import_source_closures_finite_time;" \
  "DROP TRIGGER resource_import_source_closures_immutable ON im_v2.resource_import_source_closures;" \
  'CREATE OR REPLACE FUNCTION im_v2.reject_resource_import_source_closure_mutation() RETURNS trigger LANGUAGE plpgsql VOLATILE AS $$ BEGIN RETURN OLD; END; $$;' \
  "DROP TRIGGER device_revocation_events_commit_order ON im_v2.device_revocation_events;" \
  "ALTER TABLE im_v2.device_revocation_events DISABLE TRIGGER device_revocation_events_commit_order;" \
  "ALTER SEQUENCE im_v2.device_revocation_events_event_id_seq CACHE 8;" \
  "ALTER SEQUENCE im_v2.device_revocation_events_event_id_seq INCREMENT BY -1 MINVALUE -9223372036854775808;" \
  'CREATE OR REPLACE FUNCTION im_v2.serialize_device_revocation_events() RETURNS trigger LANGUAGE plpgsql VOLATILE AS $$ BEGIN RETURN NULL; END; $$;' \
  "DROP TRIGGER resource_group_avatar_operations_immutable ON im_v2.resource_group_avatar_operations;" \
  "DROP TRIGGER resource_group_avatar_closures_immutable ON im_v2.resource_group_avatar_closures;" \
  "DROP TRIGGER resource_group_avatar_operations_close_fence ON im_v2.resource_group_avatar_operations;" \
  "ALTER FUNCTION im_v2.fence_group_avatar_terminal_result() STABLE;" \
  "ALTER TABLE im_v2.resource_group_avatars DROP CONSTRAINT resource_group_avatars_media_id_fkey;" \
  "ALTER TABLE im_v2.resource_catalog DROP CONSTRAINT resource_catalog_check;" \
  "ALTER TABLE im_v2.resource_variants DROP CONSTRAINT resource_variants_variant_id_key;" \
  "ALTER TABLE im_v2.resource_storage_migrations DROP CONSTRAINT resource_storage_migrations_destination_placement_id_key;" \
  "DROP INDEX im_v2.resource_storage_migrations_active_media_idx;" \
  "DROP INDEX im_v2.resource_storage_migrations_retained_idx;" \
  "ALTER TABLE im_v2.resource_variants ALTER COLUMN variant_id DROP NOT NULL;" \
  "ALTER TABLE im_v2.resource_import_holds ALTER COLUMN sha256 DROP NOT NULL;" \
  "ALTER TABLE im_v2.resource_forward_outputs DROP CONSTRAINT resource_forward_outputs_export_id_ordinal_fkey;" \
  "ALTER TABLE im_v2.resource_upload_sessions DROP CONSTRAINT resource_upload_sessions_home_kind_home_id_actor_user_id_op_key;" \
  "ALTER TABLE im_v2.resource_upload_sessions DROP COLUMN staging_cleanup_pending CASCADE;" \
  "ALTER TABLE im_v2.resource_upload_sessions DROP COLUMN staging_cleanup_retry_at CASCADE;" \
  "ALTER TABLE im_v2.resource_upload_sessions DROP COLUMN staging_cleanup_claim_token CASCADE;" \
  "ALTER TABLE im_v2.resource_upload_sessions DROP COLUMN staging_cleanup_lease_expires_at CASCADE;" \
  "DROP INDEX im_v2.resource_upload_sessions_staging_cleanup_idx;" \
  "ALTER TABLE im_v2.resource_variants DROP CONSTRAINT resource_variants_check; ALTER TABLE im_v2.resource_variants ADD CONSTRAINT resource_variants_check CHECK(state <> 'ready' OR (byte_count > 0 AND octet_length(sha256)=32));" \
  "CREATE TABLE im_v2.direct_message_denials (obsolete integer);"
do
  drift_result="$({
    printf '%s\n' 'BEGIN;' "${drift}"
    cat "${schema_contract_query}"
    printf '%s\n' 'ROLLBACK;'
  } | psql -qAt | tr -d '[:space:]')"
  test "${drift_result}" = 'f'
done

normalize_schema() {
  awk '
    /^--/ || /^\\restrict / || /^\\unrestrict / || /^BEGIN;$/ || /^COMMIT;$/ { next }
    { sub(/[[:space:]]+$/, "") }
    /^[[:space:]]*$/ {
      if (started && !blank) print ""
      blank = 1
      next
    }
    { print; started = 1; blank = 0 }
  '
}

# Compare database-normalized DDL, not source formatting/order. A separate
# restore also verifies that every dependency in the canonical schema survives
# a normal PostgreSQL schema export/import.
dump_schema "${bootstrap_db}" > "${work_dir}/bootstrap.sql"
restore_psql < "${work_dir}/bootstrap.sql" >/dev/null
# Topology and housekeeping cursor values are required runtime state, not DDL. Preserve the
# actual value in this export/restore check instead of fabricating a new one.
dump_topology "${bootstrap_db}" > "${work_dir}/topology.sql"
restore_psql < "${work_dir}/topology.sql" >/dev/null
dump_schema "${restore_db}" > "${work_dir}/restored.sql"
normalize_schema < "${work_dir}/bootstrap.sql" > "${work_dir}/bootstrap.normalized.sql"
normalize_schema < "${work_dir}/restored.sql" > "${work_dir}/restored.normalized.sql"
diff --unified "${work_dir}/bootstrap.normalized.sql" "${work_dir}/restored.normalized.sql"

test "$(restore_psql -tA < "${schema_contract_query}" | tr -d '[:space:]')" = 't'
test "$(restore_psql -tAc 'SELECT count(*) = 1 AND bool_and(singleton AND rotation = 0) FROM im_v2.control_housekeeping_cursor' | tr -d '[:space:]')" = 't'
source "${script_dir}/test_v2_send_key_race.sh"
test_send_key_race COMMIT
test_send_key_race ROLLBACK

psql -c 'ALTER TABLE im_v2.control_housekeeping_cursor DROP CONSTRAINT control_housekeeping_cursor_rotation_check' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'ALTER TABLE im_v2.control_housekeeping_cursor ADD CONSTRAINT control_housekeeping_cursor_rotation_check CHECK (rotation >= 0)' >/dev/null
test "$(current_schema_contract)" = 't'


# Retired lease/operation/draft tables are forbidden even if an old deployment
# recreates them with plausible keys. Check each independently, then restore
# the clean schema before testing the next drift.
for retired_table in \
  room_activation_leases \
  group_room_operations group_room_creation_drafts group_room_creation_draft_members \
  direct_room_operations user_relationship_operations user_block_operations \
  room_pinned_message_operations group_announcement_operations \
  group_permission_operations group_role_operations \
  message_edit_operations message_withdrawal_operations message_reaction_operations
do
  psql -c "CREATE TABLE im_v2.${retired_table} (operation_id UUID PRIMARY KEY)" >/dev/null
  test "$(current_schema_contract)" = 'f'
  psql -c "DROP TABLE im_v2.${retired_table}" >/dev/null
  test "$(current_schema_contract)" = 't'
done

psql -c 'CREATE INDEX rooms_last_event_at_idx ON im_v2.rooms(last_event_at DESC, room_id)' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'DROP INDEX im_v2.rooms_last_event_at_idx' >/dev/null
test "$(current_schema_contract)" = 't'

psql -c 'DROP INDEX im_v2.messages_latest_visible_idx' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'CREATE INDEX messages_latest_visible_idx ON im_v2.messages(room_id)' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'DROP INDEX im_v2.messages_latest_visible_idx' >/dev/null
psql -c 'CREATE UNIQUE INDEX messages_latest_visible_idx ON im_v2.messages((((room_sequence / 64) % 4)::smallint), room_id, room_sequence DESC) WHERE withdrawn_at IS NULL' >/dev/null
test "$(current_schema_contract)" = 't'

psql -c 'DROP INDEX im_v2.messages_room_log_candidates_idx' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'CREATE INDEX messages_room_log_candidates_idx ON im_v2.messages(room_id, timeline_sequence)' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'DROP INDEX im_v2.messages_room_log_candidates_idx' >/dev/null
psql -c "CREATE UNIQUE INDEX messages_room_log_candidates_idx ON im_v2.messages((((room_sequence / 64) % 4)::smallint), room_id, room_sequence) WHERE accepted_event_storage = 'message_row'" >/dev/null
test "$(current_schema_contract)" = 't'

psql -c 'DROP INDEX im_v2.messages_visible_membership_idx' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c "CREATE INDEX messages_visible_membership_idx ON im_v2.messages(room_id, accepted_membership_revision, room_sequence DESC) WHERE accepted_event_storage = 'message_row' AND withdrawn_at IS NULL" >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'DROP INDEX im_v2.messages_visible_membership_idx' >/dev/null
psql -c "CREATE INDEX messages_visible_membership_idx ON im_v2.messages(room_id, accepted_membership_revision, room_sequence DESC) WHERE accepted_event_storage = 'message_row' AND withdrawn_at IS NULL AND NOT is_direct_message_row" >/dev/null
test "$(current_schema_contract)" = 't'

psql -c 'DROP INDEX im_v2.room_events_accepted_membership_idx' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'CREATE INDEX room_events_accepted_membership_idx ON im_v2.room_events(room_id)' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'DROP INDEX im_v2.room_events_accepted_membership_idx' >/dev/null
psql -c "CREATE INDEX room_events_accepted_membership_idx ON im_v2.room_events(room_id, committed_membership_revision, room_sequence DESC) WHERE event_type = 'message.accepted'" >/dev/null
test "$(current_schema_contract)" = 't'

psql -c 'CREATE TABLE im_v2.local_schema_migrations (migration_id TEXT PRIMARY KEY)' >/dev/null
test "$(current_schema_contract)" = 'f'
psql -c 'DROP TABLE im_v2.local_schema_migrations' >/dev/null
test "$(current_schema_contract)" = 't'

if psql < "${schema_file}" >/dev/null 2>&1; then
  printf 'canonical schema unexpectedly accepted a stale non-empty database\n' >&2
  exit 1
fi

bash "${script_dir}/check_v2_schema_readiness_tables.sh"
printf 'V2 canonical PostgreSQL bootstrap and drift check passed.\n'
