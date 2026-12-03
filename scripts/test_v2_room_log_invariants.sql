-- Run by the PostgreSQL bootstrap regression. All fixtures and helpers roll back.
BEGIN;
CREATE FUNCTION pg_temp.expect_error(statement text, expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        EXECUTE statement;
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE = expected THEN RETURN; END IF;
        RAISE;
    END;
    RAISE EXCEPTION 'expected SQLSTATE % for %', expected, statement;
END;
$$;

CREATE FUNCTION pg_temp.append_event(room uuid, seq bigint, kind text, id uuid) RETURNS void LANGUAGE sql AS $$
    INSERT INTO im_v2.room_events(event_id, room_id, room_sequence, event_type, payload, committed_membership_revision, created_at)
    VALUES(id, room, seq, kind, '{}', 1, now())
$$;
CREATE FUNCTION pg_temp.accept_send(room uuid, seq bigint, id uuid) RETURNS void LANGUAGE sql AS $$
    INSERT INTO im_v2.message_send_completions(room_id, sender_user_id, client_message_id, fingerprint_version,
        request_fingerprint, message_id, event_id, room_sequence, timeline_sequence, accepted_membership_revision, created_at)
    VALUES(room, gen_random_uuid(), gen_random_uuid(), 3, decode(repeat('ab',32),'hex'), gen_random_uuid(), id, seq, seq, 1, now())
$$;

DO $$
DECLARE
    room uuid := gen_random_uuid();
    accepted uuid := gen_random_uuid();
    body uuid := gen_random_uuid();
BEGIN
    INSERT INTO im_v2.rooms(room_id, room_shard_id, capacity_profile_id, room_sequence) VALUES(room,'local','group',8);
    -- A materialized acceptance and its receipt occupy one position, in either write order.
    PERFORM pg_temp.append_event(room,1,'message.accepted',accepted);
    PERFORM pg_temp.accept_send(room,1,accepted);
    accepted := gen_random_uuid();
    PERFORM pg_temp.accept_send(room,2,accepted);
    PERFORM pg_temp.append_event(room,2,'message.accepted',accepted);
    PERFORM pg_temp.append_event(room,3,'room.frozen',gen_random_uuid());
    PERFORM pg_temp.expect_error(format('SELECT pg_temp.accept_send(%L,3,gen_random_uuid())',room),'23505');
    PERFORM pg_temp.accept_send(room,4,gen_random_uuid());
    PERFORM pg_temp.expect_error(format('SELECT pg_temp.append_event(%L,4,''room.frozen'',gen_random_uuid())',room),'23505');
    -- A single statement can mutate both sources before the AFTER triggers run.
    PERFORM pg_temp.expect_error(format($cmd$
        WITH event AS (
            INSERT INTO im_v2.room_events(event_id,room_id,room_sequence,event_type,payload,committed_membership_revision,created_at)
            VALUES(gen_random_uuid(),%L,7,'room.frozen','{}',1,now()) RETURNING room_id,room_sequence
        )
        INSERT INTO im_v2.message_send_completions(room_id,sender_user_id,client_message_id,fingerprint_version,
            request_fingerprint,message_id,event_id,room_sequence,timeline_sequence,accepted_membership_revision,created_at)
        SELECT room_id,gen_random_uuid(),gen_random_uuid(),3,decode(repeat('ab',32),'hex'),gen_random_uuid(),
            gen_random_uuid(),room_sequence,7,1,now() FROM event
    $cmd$,room),'23505');
    IF EXISTS (SELECT FROM im_v2.room_dispatch_facts WHERE room_id=room AND room_sequence=7) THEN
        RAISE EXCEPTION 'conflicting batch left a partial CDC fact';
    END IF;

    INSERT INTO im_v2.messages(message_id,room_id,room_sequence,timeline_sequence,sender_user_id,client_message_id,
        text_body,created_at,accepted_event_storage,accepted_event_id,accepted_membership_revision)
    VALUES(body,room,5,5,gen_random_uuid(),gen_random_uuid(),'original',now(),'message_row',gen_random_uuid(),1);
    PERFORM pg_temp.expect_error(format('UPDATE im_v2.messages SET is_direct_message_row=true WHERE message_id=%L',body),'23514');
    PERFORM pg_temp.expect_error(format('UPDATE im_v2.rooms SET room_kind=''direct'' WHERE room_id=%L',room),'23514');
    UPDATE im_v2.rooms SET log_trimmed_through_room_sequence=6 WHERE room_id=room;
    SET LOCAL im_v2.retention_trim='on';
    DELETE FROM im_v2.room_events WHERE room_id=room AND room_sequence=1;
    SET LOCAL im_v2.retention_trim='off';
    PERFORM pg_temp.expect_error(format('SELECT pg_temp.append_event(%L,1,''room.frozen'',gen_random_uuid())',room),'23514');
    PERFORM pg_temp.expect_error(format('SELECT pg_temp.accept_send(%L,3,gen_random_uuid())',room),'23514');
    INSERT INTO im_v2.message_send_completions SELECT * FROM im_v2.message_send_completions
        WHERE room_id=room AND room_sequence=1 ON CONFLICT ON CONSTRAINT message_send_completions_pkey DO NOTHING;
    IF (SELECT count(*) FROM im_v2.room_dispatch_facts WHERE room_id=room AND room_sequence=1) <> 1 THEN
        RAISE EXCEPTION 'trim must preserve exactly one accepted CDC fact';
    END IF;
    -- The trim floor is exclusive. A valid append exactly at the floor still succeeds.
    PERFORM pg_temp.append_event(room,6,'room.frozen',gen_random_uuid());
    PERFORM pg_temp.expect_error(format('UPDATE im_v2.rooms SET log_trimmed_through_room_sequence=9 WHERE room_id=%L',room),'23514');
    PERFORM pg_temp.expect_error(format('UPDATE im_v2.rooms SET log_trimmed_through_room_sequence=4 WHERE room_id=%L',room),'23514');
    PERFORM pg_temp.expect_error(format('UPDATE im_v2.rooms SET room_sequence=4 WHERE room_id=%L',room),'23514');
    UPDATE im_v2.messages SET text_body='edited',content_revision=2 WHERE message_id=body;
    PERFORM pg_temp.expect_error(format('UPDATE im_v2.messages SET room_sequence=1 WHERE message_id=%L',body),'23514');
    PERFORM pg_temp.expect_error(format('INSERT INTO im_v2.messages SELECT (jsonb_populate_record(NULL::im_v2.messages,
        to_jsonb(m) || jsonb_build_object(''message_id'',gen_random_uuid(),''timeline_sequence'',7,''room_sequence'',1))).*
        FROM im_v2.messages m WHERE m.message_id=%L',body),'23514');
    -- A receipt for a missing-room rejection has no room cursor to serialize.
    INSERT INTO im_v2.message_send_completions(room_id,sender_user_id,client_message_id,fingerprint_version,
        request_fingerprint,operation_fingerprint,operation_resolved_at_ms,rejection_code,created_at)
    VALUES(gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),3,decode(repeat('ab',32),'hex'),
        decode(repeat('ab',32),'hex'),1,'roomNotFound',now());
    PERFORM pg_temp.expect_error('SELECT pg_temp.accept_send(gen_random_uuid(),1,gen_random_uuid())','23503');
END;
$$;

-- The public key remains the exact triple even for arbitrary or reused client UUIDs.
DO $$
DECLARE
    room uuid := gen_random_uuid();
    actor uuid := gen_random_uuid();
    op uuid := gen_random_uuid();
    entries integer;
BEGIN
    INSERT INTO im_v2.message_send_completions(room_id,sender_user_id,client_message_id,
        fingerprint_version,request_fingerprint,operation_fingerprint,operation_resolved_at_ms,rejection_code,created_at)
    SELECT r,u,op,3,decode(repeat('ab',32),'hex'),decode(repeat('ab',32),'hex'),1,'roomNotFound',now()
    FROM (VALUES(room,actor),(gen_random_uuid(),actor),(room,gen_random_uuid())) AS identities(r,u);
    IF (SELECT count(*) FROM im_v2.message_send_completions WHERE client_message_id=op) <> 3
       OR (SELECT count(*) FROM im_v2.message_send_completions
           WHERE room_id=room AND sender_user_id=actor AND client_message_id=op AND rejection_code='roomNotFound') <> 1 THEN
        RAISE EXCEPTION 'receipt namespace alias or missing durable rejection';
    END IF;
    INSERT INTO im_v2.message_send_completions SELECT * FROM im_v2.message_send_completions
        WHERE client_message_id=op ON CONFLICT ON CONSTRAINT message_send_completions_pkey DO NOTHING;
    GET DIAGNOSTICS entries=ROW_COUNT;
    IF entries <> 0 THEN RAISE EXCEPTION 'a retry recreated an operation'; END IF;
END;
$$;

-- Paginate overlapping sequence bands across a wrap and interleave a non-send event.
DO $$
DECLARE
    room uuid := gen_random_uuid();
    positions bigint[] := ARRAY[63,64,127,128,191,192,255,256,319,320]::bigint[];
    seq bigint;
    next_page bigint[];
BEGIN
    INSERT INTO im_v2.rooms(room_id,room_shard_id,capacity_profile_id,room_sequence)
        VALUES(room,'local','group',321);
    FOREACH seq IN ARRAY positions LOOP
        IF seq = 255 THEN
            PERFORM pg_temp.append_event(room,seq,'room.frozen',gen_random_uuid());
        ELSE
            PERFORM pg_temp.accept_send(room,seq,gen_random_uuid());
        END IF;
    END LOOP;
    SELECT array_agg(room_sequence ORDER BY room_sequence) INTO next_page
        FROM im_v2.room_dispatch_facts WHERE room_id=room;
    IF next_page IS DISTINCT FROM positions THEN
        RAISE EXCEPTION 'room dispatch positions missing or repeated across sequence bands';
    END IF;
    SELECT array_agg(room_sequence ORDER BY room_sequence) INTO next_page FROM (
        SELECT room_sequence FROM im_v2.room_dispatch_facts
        WHERE room_id=room AND room_sequence>192 ORDER BY room_sequence LIMIT 3
    ) page;
    IF next_page IS DISTINCT FROM ARRAY[255,256,319]::bigint[] THEN
        RAISE EXCEPTION 'incorrect dispatch page across sequence bands';
    END IF;
    IF (SELECT event_id FROM im_v2.room_dispatch_head(room)) IS DISTINCT FROM
       (SELECT event_id FROM im_v2.room_dispatch_facts WHERE room_id=room AND room_sequence=320) THEN
        RAISE EXCEPTION 'snapshot head missed the newest receipt after wrap';
    END IF;
    PERFORM pg_temp.append_event(room,321,'room.frozen',gen_random_uuid());
    IF (SELECT room_sequence FROM im_v2.room_dispatch_head(room)) IS DISTINCT FROM 321::bigint
       OR EXISTS (SELECT FROM im_v2.room_dispatch_head(gen_random_uuid())) THEN
        RAISE EXCEPTION 'unexpected snapshot head for an event or an empty room';
    END IF;
    PERFORM pg_temp.expect_error(format('SELECT pg_temp.accept_send(%L,256,gen_random_uuid())',room),'23505');
    PERFORM pg_temp.expect_error(format('SELECT pg_temp.accept_send(%L,255,gen_random_uuid())',room),'23505');
    PERFORM pg_temp.expect_error(format('SELECT pg_temp.append_event(%L,320,''room.frozen'',gen_random_uuid())',room),'23505');
END;
$$;

-- Body log pages cross bands in room order, while sender heads include both storage kinds.
DO $$
DECLARE
    room uuid := gen_random_uuid();
    actor uuid := gen_random_uuid();
    peer uuid := gen_random_uuid();
    page bigint[];
BEGIN
    INSERT INTO im_v2.rooms(room_id,room_shard_id,capacity_profile_id,room_sequence)
        VALUES(room,'local','group',321);
    PERFORM pg_temp.append_event(room,321,'message.accepted',gen_random_uuid());
    INSERT INTO im_v2.messages(message_id,room_id,room_sequence,timeline_sequence,sender_user_id,client_message_id,
        text_body,created_at,accepted_event_storage,accepted_event_id,accepted_membership_revision,withdrawn_at,withdrawn_by_user_id)
    SELECT gen_random_uuid(),room,s,s,CASE WHEN s=320 THEN peer ELSE actor END,gen_random_uuid(),'body',now(),
        CASE WHEN s=321 THEN 'room_event' ELSE 'message_row' END,
        CASE WHEN s<>321 THEN gen_random_uuid() END, CASE WHEN s<>321 THEN 1 END,
        CASE WHEN s=256 THEN now() END, CASE WHEN s=256 THEN actor END
    FROM unnest(ARRAY[63,64,128,192,255,256,319,320,321]) AS entries(s);
    SELECT array_agg(room_sequence ORDER BY room_sequence) INTO page
        FROM im_v2.room_log_message_page(room,192,3);
    IF page IS DISTINCT FROM ARRAY[255,256,319]::bigint[]
       OR EXISTS (SELECT FROM im_v2.room_log_message_page(room,320,3)) THEN
        RAISE EXCEPTION 'incorrect body log page across sequence bands';
    END IF;
    -- The timeline includes withdrawn rows and both storage kinds. The cursor is exclusive.
    SELECT array_agg(timeline_sequence ORDER BY timeline_sequence) INTO page
        FROM im_v2.room_timeline_page(room,192,3);
    IF page IS DISTINCT FROM ARRAY[255,256,319]::bigint[] OR
        EXISTS (SELECT FROM im_v2.room_timeline_page(room,321,3)) OR
        EXISTS (SELECT FROM im_v2.room_timeline_page(room,0,0)) THEN
        RAISE EXCEPTION 'timeline pagination changed across a band wrap or withdrawal';
    END IF;
    -- Different room-log positions do not relax timeline uniqueness.
    PERFORM pg_temp.expect_error(format($cmd$
        INSERT INTO im_v2.messages(message_id,room_id,room_sequence,timeline_sequence,sender_user_id,
            client_message_id,text_body,created_at,accepted_event_storage,accepted_event_id,accepted_membership_revision)
        VALUES(gen_random_uuid(),%L,65,256,gen_random_uuid(),gen_random_uuid(),'dup',now(),'message_row',gen_random_uuid(),1)
    $cmd$,room),'23505');
    IF im_v2.latest_sender_room_sequence(room,actor) IS DISTINCT FROM 321::bigint
       OR im_v2.latest_sender_room_sequence(room,peer) IS DISTINCT FROM 320::bigint
       OR im_v2.latest_sender_room_sequence(room,gen_random_uuid()) IS NOT NULL THEN
        RAISE EXCEPTION 'incorrect sender head across sequence bands';
    END IF;
END;
$$;

-- A subtransaction owns the room rows even though their xmin differs from
-- the top-level XID. Revalidation must terminate and cover every room.
SAVEPOINT mixed_room_batch;
DO $$
DECLARE
    direct_room uuid := gen_random_uuid();
    group_room uuid := gen_random_uuid();
BEGIN
    INSERT INTO im_v2.rooms(room_id,room_kind,room_shard_id,capacity_profile_id,room_sequence,log_trimmed_through_room_sequence)
    VALUES (direct_room,'direct','local','standard',5,0),(group_room,'group','local','standard',5,4);
    INSERT INTO im_v2.messages(message_id,room_id,room_sequence,timeline_sequence,sender_user_id,client_message_id,
        text_body,created_at,accepted_event_storage,accepted_event_id,accepted_membership_revision,is_direct_message_row)
    SELECT gen_random_uuid(),id,4,1,gen_random_uuid(),gen_random_uuid(),'body',now(),'message_row',gen_random_uuid(),1,direct
    FROM (VALUES (direct_room,true),(group_room,false)) v(id,direct);
    -- Only the group violates the scope check. Both original flags must survive.
    PERFORM pg_temp.expect_error(format('UPDATE im_v2.messages SET is_direct_message_row=true WHERE room_id IN (%L,%L)',
        direct_room,group_room),'23514');
    -- Only the group is below its floor. The receipt insert must roll back both rooms.
    PERFORM pg_temp.expect_error(format($cmd$
        INSERT INTO im_v2.message_send_completions(room_id,sender_user_id,client_message_id,fingerprint_version,
            request_fingerprint,message_id,event_id,room_sequence,timeline_sequence,accepted_membership_revision,created_at)
        SELECT id,gen_random_uuid(),gen_random_uuid(),3,decode(repeat('ab',32),'hex'),
            gen_random_uuid(),gen_random_uuid(),2,2,1,now() FROM (VALUES (%L::uuid),(%L::uuid)) v(id)
    $cmd$,direct_room,group_room),'23514');
    IF EXISTS (SELECT FROM im_v2.message_send_completions WHERE room_id IN (direct_room,group_room))
       OR (SELECT count(*) FROM im_v2.messages WHERE room_id IN (direct_room,group_room)
           AND is_direct_message_row = (room_id = direct_room)) <> 2 THEN
        RAISE EXCEPTION 'mixed-room batch left partial state';
    END IF;
END;
$$;
RELEASE SAVEPOINT mixed_room_batch;

DO $$
DECLARE
    room uuid := gen_random_uuid();
    message uuid := gen_random_uuid();
    state uuid := gen_random_uuid();
    payload_v1 jsonb := jsonb_build_object('event_type','message.accepted','room_id',upper(room::text),
        'message_id',upper(message::text),'message_revision',1,'room_sequence',2,'timeline_sequence',1,
        'server_created_at_ms',1234,'sender_user_id',gen_random_uuid(),'text','hello','entities','[]'::jsonb,
        'media_ids','[]'::jsonb,'media_presentations','[]'::jsonb,'mention_user_ids','[]'::jsonb,'mentions_everyone',false);
    field text;
    bad jsonb;
BEGIN
    INSERT INTO im_v2.message_projection_states(state_id,room_id,message_id,message_revision,
        origin_event_id,is_withdrawn,payload_schema_version,payload,created_at)
    VALUES(state,room,message,1,gen_random_uuid(),false,1,payload_v1,now());
    FOR field IN SELECT jsonb_object_keys(payload_v1) LOOP
        FOREACH bad IN ARRAY ARRAY[payload_v1 - field, jsonb_set(payload_v1,ARRAY[field],'null')] LOOP
            PERFORM pg_temp.expect_error(format('UPDATE im_v2.message_projection_states SET payload=%L WHERE state_id=%L',bad,state),'23514');
        END LOOP;
    END LOOP;
    FOR bad IN SELECT v FROM (VALUES ('{}'::jsonb), ('[]'::jsonb), (payload_v1 || '{"room_id":"wrong"}'),
        (payload_v1 || '{"message_revision":"1"}'), (payload_v1 || '{"message_revision":2}'),
        (payload_v1 || '{"room_sequence":1.5}'), (payload_v1 || '{"timeline_sequence":0}'),
        (payload_v1 || '{"server_created_at_ms":9223372036854775808}'), (payload_v1 || '{"entities":{}}'),
        (payload_v1 || '{"is_withdrawn":"false"}'), (payload_v1 || '{"is_withdrawn":true}')) AS invalid(v)
    LOOP
        PERFORM pg_temp.expect_error(format('UPDATE im_v2.message_projection_states SET payload=%L WHERE state_id=%L',bad,state),'23514');
    END LOOP;
    UPDATE im_v2.message_projection_states SET is_withdrawn=true,
        payload=payload_v1 || '{"is_withdrawn":true,"text":"[removed]"}' WHERE state_id=state;
END;
$$;
ROLLBACK;
