#!/usr/bin/env bash
# Sourced by the schema bootstrap test. Use its disposable restored database.
# Hold the creator open until PostgreSQL reports that the contender is blocked.
test_send_key_race() (
  set -euo pipefail
  local action="$1" room actor op connection winner loser blocked result expected gate
  IFS='|' read -r room actor op < <(restore_psql -qAtc "SELECT gen_random_uuid(), gen_random_uuid(), gen_random_uuid()")
  connection="send_key_race_${room//-/}"
  gate="${work_dir}/${connection}.fifo"
  mkfifo "$gate"
  restore_psql -qAtc "INSERT INTO im_v2.rooms(room_id,room_shard_id,capacity_profile_id) VALUES('$room','local','group')" >/dev/null
  restore_psql -qAt <"$gate" >"${gate}.winner" 2>&1 &
  winner=$!
  exec 7>"$gate"
  # An acceptance takes the previously unseen exact operation key.
  cat >&7 <<SQL
BEGIN;
INSERT INTO im_v2.message_send_completions(room_id,sender_user_id,client_message_id,fingerprint_version,request_fingerprint,message_id,event_id,room_sequence,timeline_sequence,accepted_membership_revision,created_at)
VALUES('$room','$actor','$op',3,decode(repeat('ab',32),'hex'),gen_random_uuid(),gen_random_uuid(),1,1,1,now());
SELECT 'creator_ready';
SQL
  # This marker follows the successful INSERT on the same open connection.
  local ready=0
  for ((i=0;i<100;i++)); do
    if grep -qx creator_ready "${gate}.winner"; then ready=1; break; fi
    sleep 0.05
  done
  [[ "$ready" = 1 ]] || { cat "${gate}.winner" >&2; return 1; }
  restore_psql -qAt -c "SET application_name='$connection'; SET statement_timeout='30s';
    INSERT INTO im_v2.message_send_completions(room_id,sender_user_id,client_message_id,fingerprint_version,
      request_fingerprint,operation_fingerprint,operation_resolved_at_ms,rejection_code,created_at)
    VALUES('$room','$actor','$op',3,decode(repeat('ab',32),'hex'),decode(repeat('ab',32),'hex'),1,'permissionDenied',now())
    ON CONFLICT ON CONSTRAINT message_send_completions_pkey DO NOTHING;" 7>&- >"${gate}.loser" 2>&1 &
  loser=$!
  blocked=0
  for ((i=0;i<100;i++)); do
    if [[ "$(restore_psql -qAtc "SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='$connection' AND cardinality(pg_blocking_pids(pid))>0)")" = t ]]; then blocked=1; break; fi
    sleep 0.05
  done
  printf '%s;\n' "$action" >&7
  exec 7>&-
  wait "$winner"
  if ! wait "$loser"; then cat "${gate}.loser" >&2; return 1; fi
  [[ "$blocked" = 1 ]] || { echo 'contender never waited for the competing operation key' >&2; return 1; }
  expected='accepted'
  [[ "$action" = COMMIT ]] || expected='permissionDenied'
  result=$(restore_psql -qAtc "SELECT coalesce(rejection_code,'accepted') FROM im_v2.message_send_completions
    WHERE room_id='$room' AND sender_user_id='$actor' AND client_message_id='$op'")
  [[ "$result" = "$expected" ]]
)
