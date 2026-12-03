import FluentKit
import SQLKit

extension V2SchemaReadiness {
    static func verifyRoomDispatch(sql: any SQLDatabase, schema: String) async throws {
        guard try await sql.raw("""
            SELECT (
            to_regclass(\(bind: schema + ".room_dispatch_outbox")) IS NULL
            AND EXISTS (SELECT 1 FROM pg_index i
                WHERE i.indrelid=to_regclass(\(bind: schema + ".room_dispatch_progress"))
                  AND i.indexrelid=to_regclass(\(bind: schema + ".room_dispatch_progress_pending_idx"))
                  AND i.indisvalid AND i.indisready AND i.indpred IS NOT NULL)
            AND EXISTS (SELECT 1 FROM pg_index i
                WHERE i.indrelid=to_regclass(\(bind: schema + ".rooms"))
                  AND i.indexrelid=to_regclass(\(bind: schema + ".rooms_large_dispatch_scan_idx"))
                  AND i.indisvalid AND i.indisready
                  AND pg_get_indexdef(i.indexrelid,1,true)='room_id'
                  AND pg_get_expr(i.indpred,i.indrelid)='(capacity_class = ''large''::text)')
            AND (SELECT count(*)=2 FROM information_schema.columns c
                WHERE c.table_schema=\(bind: schema) AND c.table_name='message_send_completions' AND c.is_nullable='NO'
                  AND ((c.column_name='dispatch_mentioned_user_ids' AND c.udt_name='_uuid')
                    OR (c.column_name='dispatch_mentions_everyone' AND c.udt_name='bool')))
            AND EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                WHERE t.tgrelid=to_regclass(\(bind: schema + ".room_events")) AND t.tgname='room_events_immutable'
                  AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=27 AND p.proname='reject_room_event_mutation'
                  AND p.prosrc LIKE '%room_dispatch_progress%' AND p.prosrc LIKE '%delivered_event_id%')
            AND NOT EXISTS (SELECT 1 FROM (VALUES ('source_event_id','uuid','NO'),
            ('room_id','uuid','NO'),
            ('room_sequence','int8','NO'),
            ('membership_revision','int8','NO'),
            ('created_at','timestamptz','NO'),
            ('next_attempt_at','timestamptz','NO'),
            ('claim_token','uuid','YES'),
            ('lease_expires_at','timestamptz','YES'),
            ('attempt','int4','NO'),
            ('user_id','uuid','NO'),
            ('message_id','uuid','NO'),
            ('sender_user_id','uuid','NO'),
            ('is_mention','bool','NO')) AS required(name,type,nullable)
                WHERE NOT EXISTS (SELECT 1 FROM information_schema.columns c
                    WHERE c.table_schema=\(bind: schema) AND c.table_name='account_notification_outbox' AND c.column_name=required.name
                      AND c.udt_name=required.type AND c.is_nullable=required.nullable))
            AND NOT EXISTS (SELECT 1 FROM (VALUES ('CHECK ((room_sequence > 0))'),('CHECK ((membership_revision >= 0))'),('CHECK ((attempt >= 0))'),('CHECK (isfinite(created_at))'),('CHECK (isfinite(next_attempt_at))'),('CHECK (((claim_token IS NULL) = (lease_expires_at IS NULL)))'),('PRIMARY KEY (user_id, source_event_id)'),('CHECK ((user_id <> sender_user_id))'),('CHECK (isfinite(lease_expires_at))')) AS required(definition)
                WHERE NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid=to_regclass(\(bind: schema + ".account_notification_outbox"))
                    AND c.convalidated AND NOT c.condeferrable AND pg_get_constraintdef(c.oid)=required.definition
                    AND (c.contype='c' OR EXISTS (SELECT 1 FROM pg_index i WHERE i.indexrelid=c.conindid AND i.indisvalid AND i.indisready))))
            AND EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid=to_regclass(\(bind: schema + ".account_notification_outbox"))
                AND i.indexrelid=to_regclass(\(bind: schema + ".account_notification_outbox_due_idx")) AND i.indisvalid AND i.indisready AND i.indpred IS NULL
                AND pg_get_indexdef(i.indexrelid) LIKE '%USING btree (next_attempt_at, created_at, user_id, source_event_id)')
            AND EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid=to_regclass(\(bind: schema + ".account_notification_outbox"))
                AND i.indexrelid=to_regclass(\(bind: schema + ".account_notification_outbox_room_idx")) AND i.indisvalid AND i.indisready AND i.indpred IS NULL
                AND pg_get_indexdef(i.indexrelid) LIKE '%USING btree (user_id, room_id, room_sequence)')
            AND EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid=to_regclass(\(bind: schema + ".account_notification_outbox"))
                AND i.indexrelid=to_regclass(\(bind: schema + ".account_notification_outbox_expiry_idx")) AND i.indisvalid AND i.indisready AND i.indpred IS NULL
                AND pg_get_indexdef(i.indexrelid) LIKE '%USING btree (created_at, user_id, source_event_id)')
            AND EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid=to_regclass(\(bind: schema + ".user_state_event_outbox"))
                AND c.contype='c' AND c.convalidated AND pg_get_constraintdef(c.oid) LIKE '%room_head%')
            AND EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid=to_regclass(\(bind: schema + ".user_state_event_receipts"))
                AND c.contype='c' AND c.convalidated AND pg_get_constraintdef(c.oid) LIKE '%room_head%')
            ) AS ready
            """).first(decoding: RoomDispatchReadyRow.self)?.ready == true else {
            throw V2SchemaReadinessError.unavailableTable("\(schema).room_dispatch[contract]")
        }
    }
}
private struct RoomDispatchReadyRow: Decodable { let ready: Bool }
