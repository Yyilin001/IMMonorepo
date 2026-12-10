\set ON_ERROR_STOP on

\if :{?old_profile_id}
\else
\echo 'old_profile_id is required'
\quit 64
\endif
\if :{?new_profile_id}
\else
\echo 'new_profile_id is required'
\quit 64
\endif
\if :{?expected_rooms}
\else
\echo 'expected_rooms is required'
\quit 64
\endif

-- This is intentionally not a production capacity-profile migration. It is
-- a guarded fixture operation for a fully drained, disposable load-test data
-- set whose durable message/event state has already been cleared. Production
-- rooms retain the immutable capacity profile selected at creation time.
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('im.disposable_load_profile_rebind', 0));

CREATE TEMP TABLE disposable_profile_rebind_config ON COMMIT DROP AS
SELECT :'old_profile_id'::text AS old_profile_id,
       :'new_profile_id'::text AS new_profile_id,
       :expected_rooms::bigint AS expected_rooms;

DO $guard$
BEGIN
  IF (SELECT old_profile_id = new_profile_id
      FROM disposable_profile_rebind_config) THEN
    RAISE EXCEPTION 'old and new capacity profiles must differ';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM disposable_profile_rebind_config
    WHERE old_profile_id !~ '^loadtest-[A-Za-z0-9._-]+$'
       OR new_profile_id !~ '^loadtest-[A-Za-z0-9._-]+$'
       OR expected_rooms <= 0
  ) THEN
    RAISE EXCEPTION 'invalid disposable load profile configuration';
  END IF;
  IF (SELECT count(*)
      FROM im.rooms
      WHERE capacity_profile_id = (
        SELECT old_profile_id FROM disposable_profile_rebind_config
      )) <> (SELECT expected_rooms FROM disposable_profile_rebind_config) THEN
    RAISE EXCEPTION 'old-profile room count changed';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM im.rooms AS room
    WHERE room.capacity_profile_id = (
      SELECT old_profile_id FROM disposable_profile_rebind_config
    )
      AND (room.room_sequence <> 0 OR room.timeline_sequence <> 0)
  ) THEN
    RAISE EXCEPTION 'old-profile rooms still contain timeline state';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM im.rooms AS room
    LEFT JOIN im.room_admission AS admission USING (room_id)
    WHERE room.capacity_profile_id = (
      SELECT old_profile_id FROM disposable_profile_rebind_config
    )
      AND admission.room_id IS NULL
  ) THEN
    RAISE EXCEPTION 'old-profile room admission ledger is incomplete';
  END IF;
END
$guard$;

UPDATE im.rooms
SET capacity_profile_id = (
  SELECT new_profile_id FROM disposable_profile_rebind_config
)
WHERE capacity_profile_id = (
  SELECT old_profile_id FROM disposable_profile_rebind_config
);

DO $verify$
BEGIN
  IF (SELECT count(*)
      FROM im.rooms
      WHERE capacity_profile_id = (
        SELECT new_profile_id FROM disposable_profile_rebind_config
      )) < (SELECT expected_rooms FROM disposable_profile_rebind_config) THEN
    RAISE EXCEPTION 'not every disposable room was rebound';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM im.rooms AS room
    LEFT JOIN im.room_admission AS admission USING (room_id)
    WHERE room.capacity_profile_id = (
      SELECT new_profile_id FROM disposable_profile_rebind_config
    )
      AND admission.room_id IS NULL
  ) THEN
    RAISE EXCEPTION 'rebound room admission ledger is incomplete';
  END IF;
END
$verify$;

COMMIT;

SELECT capacity_profile_id, count(*) AS rooms,
       count(DISTINCT room_shard_id) AS shards
FROM im.rooms
WHERE capacity_profile_id IN (:'old_profile_id', :'new_profile_id')
GROUP BY capacity_profile_id
ORDER BY capacity_profile_id;
