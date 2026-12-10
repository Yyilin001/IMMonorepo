-- Atomic repeatable installation. Fresh entrypoint and explicit retained-source
-- installation may overlap; serialize their DDL per database/schema.
BEGIN;
SELECT pg_advisory_xact_lock(hashtext(current_database()),hashtext('im.realtime-change-journal-install'));
-- Install after schema.sql on every room/control database. This extension is
-- repeatable; no business nextval/max value is a consumption checkpoint.
-- These leases fence publishers on this database; routing leases on the
-- central maintenance database are intentionally a separate authority.
CREATE TABLE IF NOT EXISTS im.realtime_journal_source_identity (
 singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
 source_id uuid NOT NULL DEFAULT gen_random_uuid(),
 database_incarnation uuid NOT NULL DEFAULT gen_random_uuid()
);
INSERT INTO im.realtime_journal_source_identity(singleton) VALUES(true) ON CONFLICT DO NOTHING;
-- Rotate database_incarnation explicitly when cloning/restoring into a new
-- independent source. Never regenerate it on ordinary restart or SQL install.
CREATE TABLE IF NOT EXISTS im.realtime_journal_publisher_leases (
 partition_id integer PRIMARY KEY CHECK(partition_id BETWEEN 0 AND 255),
 host_id text CHECK(octet_length(host_id) BETWEEN 1 AND 128),
 service_id text CHECK(octet_length(service_id) BETWEEN 1 AND 128),
 process_incarnation uuid, lease_epoch bigint NOT NULL DEFAULT 0 CHECK(lease_epoch>=0),
 lease_token uuid, expires_at timestamptz NOT NULL DEFAULT '1970-01-01T00:00:00Z' CHECK(isfinite(expires_at)),
 updated_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK(isfinite(updated_at)),
 CHECK((lease_epoch=0 AND host_id IS NULL AND service_id IS NULL AND process_incarnation IS NULL AND lease_token IS NULL)
 OR(lease_epoch>0 AND host_id IS NOT NULL AND service_id IS NOT NULL AND process_incarnation IS NOT NULL AND lease_token IS NOT NULL))
);
INSERT INTO im.realtime_journal_publisher_leases(partition_id) SELECT generate_series(0,255) ON CONFLICT DO NOTHING;
CREATE TABLE IF NOT EXISTS im.realtime_journal_partitions (
 partition_id integer PRIMARY KEY CHECK (partition_id BETWEEN 0 AND 255),
 published_through bigint NOT NULL DEFAULT 0 CHECK (published_through >= 0),
 trimmed_through bigint NOT NULL DEFAULT 0 CHECK (trimmed_through BETWEEN 0 AND published_through)
);
INSERT INTO im.realtime_journal_partitions(partition_id) SELECT generate_series(0,255) ON CONFLICT DO NOTHING;
CREATE TABLE IF NOT EXISTS im.realtime_change_outbox (
 source_event_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 partition_id integer NOT NULL REFERENCES im.realtime_journal_partitions,
 topic_kind text NOT NULL, topic_id text NOT NULL, change_kind text NOT NULL,
 room_sequence bigint, room_control_version bigint, user_control_version bigint, device_id uuid,
 owner_epoch bigint, membership_room_id uuid,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS realtime_change_outbox_partition_idx ON im.realtime_change_outbox(partition_id,created_at,source_event_id);
CREATE INDEX IF NOT EXISTS realtime_change_outbox_topic_idx ON im.realtime_change_outbox(topic_kind,topic_id,created_at);
CREATE TABLE IF NOT EXISTS im.realtime_change_journal (
 partition_id integer NOT NULL REFERENCES im.realtime_journal_partitions,
 sequence bigint NOT NULL CHECK(sequence > 0), source_event_id uuid NOT NULL UNIQUE,
 topic_kind text NOT NULL, topic_id text NOT NULL, change_kind text NOT NULL,
 room_sequence bigint, room_control_version bigint, user_control_version bigint, device_id uuid,
 owner_epoch bigint, membership_room_id uuid,
 PRIMARY KEY(partition_id,sequence)
);
-- One durable publication floor per independently versioned control topic.
-- Version allocation holds the topic row lock until source transaction COMMIT:
-- a later version cannot become visible before its predecessor. Publisher
-- additionally checks exact contiguous versions before advancing this floor.
CREATE TABLE IF NOT EXISTS im.realtime_control_publication_floors (
 topic_kind text NOT NULL, topic_id text NOT NULL, published_version bigint NOT NULL CHECK(published_version>0),
 PRIMARY KEY(topic_kind,topic_id)
);
CREATE TABLE IF NOT EXISTS im.realtime_control_versions (
 topic_kind text NOT NULL, topic_id text NOT NULL, version bigint NOT NULL CHECK(version > 0),
 membership_discovery_version bigint NOT NULL DEFAULT 0, session_control_version bigint NOT NULL DEFAULT 0,
 PRIMARY KEY(topic_kind,topic_id)
);
CREATE TABLE IF NOT EXISTS im.realtime_device_control_versions (
 user_id uuid NOT NULL, device_id uuid NOT NULL, latest_change_version bigint NOT NULL CHECK(latest_change_version>0),
 updated_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY(user_id,device_id)
);
ALTER TABLE im.realtime_device_control_versions
 ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
CREATE INDEX IF NOT EXISTS realtime_device_control_versions_updated_at_idx
 ON im.realtime_device_control_versions(updated_at,user_id,device_id);
-- Low byte of FNV-1a is sufficient modulo 256; lengths remain big endian.
CREATE OR REPLACE FUNCTION im.realtime_topic_partition(kind text,id text) RETURNS integer LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE bytes bytea := decode('01','hex'); value text; encoded bytea; h integer := 37; i integer;
BEGIN
 FOREACH value IN ARRAY ARRAY[kind,id] LOOP
  encoded := convert_to(value,'UTF8'); bytes := bytes || int4send(octet_length(encoded)) || encoded;
 END LOOP;
 FOR i IN 0..octet_length(bytes)-1 LOOP h := ((h # get_byte(bytes,i)) * 179) % 256; END LOOP;
 RETURN h;
END $$;
CREATE OR REPLACE FUNCTION im.capture_realtime_change() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE r jsonb; kind text; id text; ck text; seq bigint; rv bigint; uv bigint; dev uuid; source uuid; oe bigint;
BEGIN
 -- Sequence-only sends and routine session activity/expiry extensions do not
 -- invalidate authorization. Compare typed fields before materializing JSONB.
 IF TG_TABLE_NAME='rooms' AND TG_OP='UPDATE' THEN
  IF NEW.owner_epoch IS NOT DISTINCT FROM OLD.owner_epoch
   AND NEW.membership_revision IS NOT DISTINCT FROM OLD.membership_revision
   AND NEW.group_permission_revision IS NOT DISTINCT FROM OLD.group_permission_revision
   AND NEW.frozen_at IS NOT DISTINCT FROM OLD.frozen_at THEN RETURN NULL; END IF;
 ELSIF TG_TABLE_NAME='room_memberships' AND TG_OP='UPDATE' THEN
  IF NEW.role IS NOT DISTINCT FROM OLD.role
   AND NEW.joined_revision IS NOT DISTINCT FROM OLD.joined_revision
   AND NEW.left_revision IS NOT DISTINCT FROM OLD.left_revision THEN RETURN NULL; END IF;
 ELSIF TG_TABLE_NAME='auth_devices' AND TG_OP='UPDATE' THEN
  IF NEW.revoked_at IS NOT DISTINCT FROM OLD.revoked_at
   AND COALESCE(NEW.session_expires_at >= OLD.session_expires_at, NEW.session_expires_at IS NOT DISTINCT FROM OLD.session_expires_at) THEN RETURN NULL; END IF;
 ELSIF TG_TABLE_NAME='device_refresh_sessions' AND TG_OP='UPDATE' THEN
  IF NEW.revoked_at IS NOT DISTINCT FROM OLD.revoked_at
   AND COALESCE(NEW.expires_at >= OLD.expires_at, NEW.expires_at IS NOT DISTINCT FROM OLD.expires_at) THEN RETURN NULL; END IF;
 END IF;
 IF TG_OP='DELETE' THEN r:=to_jsonb(OLD); ELSE r:=to_jsonb(NEW); END IF;
 IF TG_TABLE_NAME='rooms' THEN
  kind:='roomEvents'; id:=r->>'room_id'; ck:='room.authorization.changed';
  INSERT INTO im.realtime_control_versions(topic_kind,topic_id,version) VALUES(kind,id,1)
   ON CONFLICT(topic_kind,topic_id) DO UPDATE SET version=im.realtime_control_versions.version+1 RETURNING version INTO rv;
 ELSIF TG_TABLE_NAME='room_memberships' THEN
  -- The user topic is the durable invalidation for membership authorization.
  kind:='userSync'; id:=r->>'user_id'; ck:='membership.changed';
 ELSE
  kind:='userSync'; id:=r->>'user_id'; ck:='session.changed'; dev:=(r->>'device_id')::uuid;
 END IF;
 IF kind='userSync' THEN
  INSERT INTO im.realtime_control_versions(topic_kind,topic_id,version) VALUES(kind,id,1)
   ON CONFLICT(topic_kind,topic_id) DO UPDATE SET version=im.realtime_control_versions.version+1 RETURNING version INTO uv;
 END IF;
 IF kind='userSync' THEN
  IF TG_TABLE_NAME='room_memberships' THEN
   UPDATE im.realtime_control_versions SET membership_discovery_version=uv WHERE topic_kind=kind AND topic_id=id;
  ELSE
   UPDATE im.realtime_control_versions SET session_control_version=uv WHERE topic_kind=kind AND topic_id=id;
   INSERT INTO im.realtime_device_control_versions(user_id,device_id,latest_change_version,updated_at)
    VALUES(id::uuid,dev,uv,clock_timestamp()) ON CONFLICT(user_id,device_id) DO UPDATE SET latest_change_version=EXCLUDED.latest_change_version, updated_at=EXCLUDED.updated_at;
  END IF;
 END IF;
 IF TG_TABLE_NAME='room_memberships' THEN
  INSERT INTO im.realtime_control_versions(topic_kind,topic_id,version) VALUES('roomEvents',r->>'room_id',1)
   ON CONFLICT(topic_kind,topic_id) DO UPDATE SET version=im.realtime_control_versions.version+1 RETURNING version INTO rv;
  INSERT INTO im.realtime_change_outbox(partition_id,topic_kind,topic_id,change_kind,room_control_version,owner_epoch)
   VALUES(im.realtime_topic_partition('roomEvents',r->>'room_id'),'roomEvents',r->>'room_id','membership.changed',rv,(SELECT owner_epoch FROM im.rooms WHERE room_id=(r->>'room_id')::uuid));
 END IF;
 IF kind='roomEvents' THEN
  SELECT owner_epoch INTO oe FROM im.rooms WHERE room_id=id::uuid;
  IF rv IS NULL THEN SELECT coalesce((SELECT version FROM im.realtime_control_versions WHERE topic_kind=kind AND topic_id=id),0) INTO rv; END IF;
 END IF;
 INSERT INTO im.realtime_change_outbox(source_event_id,partition_id,topic_kind,topic_id,change_kind,room_sequence,room_control_version,user_control_version,device_id,owner_epoch,membership_room_id)
 VALUES(coalesce(source,gen_random_uuid()),im.realtime_topic_partition(kind,id),kind,id,ck,seq,rv,uv,dev,oe,CASE WHEN TG_TABLE_NAME='room_memberships' THEN (r->>'room_id')::uuid ELSE NULL END) ON CONFLICT(source_event_id) DO NOTHING;
 RETURN NULL;
END $$;
-- Message and room-log inserts are read from committed facts. Only independent
-- authorization and session changes are captured by the control journal.
DROP TRIGGER IF EXISTS realtime_journal_capture ON im.room_memberships;
CREATE TRIGGER realtime_journal_capture AFTER INSERT OR UPDATE OR DELETE ON im.room_memberships FOR EACH ROW EXECUTE FUNCTION im.capture_realtime_change();
DROP TRIGGER IF EXISTS realtime_journal_capture ON im.auth_devices;
CREATE TRIGGER realtime_journal_capture AFTER INSERT OR UPDATE OR DELETE ON im.auth_devices FOR EACH ROW EXECUTE FUNCTION im.capture_realtime_change();
DROP TRIGGER IF EXISTS realtime_journal_capture ON im.device_refresh_sessions;
CREATE TRIGGER realtime_journal_capture AFTER INSERT OR UPDATE OR DELETE ON im.device_refresh_sessions FOR EACH ROW EXECUTE FUNCTION im.capture_realtime_change();

DROP TRIGGER IF EXISTS realtime_journal_capture ON im.rooms;
CREATE TRIGGER realtime_journal_capture AFTER INSERT OR UPDATE OR DELETE ON im.rooms FOR EACH ROW EXECUTE FUNCTION im.capture_realtime_change();

-- Unlike payload journal retention, publication floors cannot be time-trimmed.
-- Their cardinality is control topics, not messages/events. A floor can retire
-- only with its permanently retired source topic and version allocator together.

COMMIT;
