// GENERATED FILE — DO NOT EDIT DIRECTLY.
// Source: IM/sql/schema.sql + IM/sql/schema_contract.sql
// Regenerate with: python3 scripts/sync_schema_contract.py

struct SchemaContractCheck: Sendable {
    let tag: String
    let sqlTemplate: String
}

enum SchemaContractChecks {
    static let currentSchemaID = "im-current-102"
    static let requiredTables: [String] = [
        "schema_contract", "account_disables", "account_edge_client_rate_limits", "account_favorite_assets", "account_favorite_snapshots", "account_notification_deliveries",
        "account_notification_outbox", "account_operation_receipts", "account_password_authentication_audit", "account_password_credentials", "account_password_login_rate_limits", "account_preference_revisions",
        "auth_devices", "author_presentation_change_head", "author_presentation_control_changes", "content_review_cases", "content_review_decisions", "content_review_findings",
        "content_review_jobs", "control_housekeeping_cursor", "device_access_tokens", "device_credential_operations", "device_refresh_sessions", "device_refresh_token_history",
        "device_registration_cancellations", "device_registration_rate_limits", "device_revocation_capabilities", "device_revocation_events", "device_room_progress", "device_session_operations",
        "device_snapshot_resets", "device_sync_cursors", "direct_room_operation_handoffs", "direct_room_pairs", "durable_work_replay_audit", "forward_plan_operations",
        "forward_preparation_rejections", "forward_work_replay_audit", "gateway_worker_cursors", "group_announcements", "group_creation_operations", "group_creation_owner_receipts",
        "group_creation_pages", "group_invitation_control_commands", "group_invite_creation_recovery", "group_invite_directory", "group_invite_links", "group_join_quota_aliases",
        "group_join_quota_intents", "group_join_requests", "group_join_submission_receipts", "group_role_permissions", "group_role_policies", "group_room_creation_intent_members",
        "group_room_creation_intent_pages", "group_room_creation_intents", "group_rooms", "media_objects", "media_purge_outbox", "media_scan_outbox",
        "message_content_versions", "message_edit_visibility", "message_forward_delivery_jobs", "message_forward_export_receipts", "message_forward_exports", "message_forward_inbox",
        "message_forward_inbox_media", "message_forward_media_imports", "message_forward_operations", "message_media_references", "message_mentions", "message_mutation_receipts",
        "message_projection_state_values", "message_projection_states", "message_send_completions", "message_send_completions_archive", "messages", "moderation_audit_entries",
        "moderation_operations", "policy_authorization_changes", "policy_authorization_outbox", "policy_authorization_scopes", "policy_owner_deployment", "profile_operation_receipts",
        "profile_security_invalidation_outbox", "public_identity_lookup_rate_limits", "public_profile_update_outbox", "public_user_profiles", "push_device_endpoints", "push_device_intents",
        "read_receipt_operations", "read_receipt_preference_propagation_outbox", "realtime_device_control_versions", "realtime_partition_leases", "remote_device_revocation_baselines", "remote_device_revocation_receipts",
        "resource_blob_placements", "resource_catalog", "resource_forward_outputs", "resource_group_avatar_closures", "resource_group_avatar_operations", "resource_group_avatars",
        "resource_import_holds", "resource_import_source_closures", "resource_imports", "resource_storage_migrations", "resource_upload_sessions", "resource_variants",
        "revoked_device_projection_tombstones", "room_admission", "room_core_writer", "room_dispatch_cdc_checkpoint", "room_dispatch_facts", "room_dispatch_progress",
        "room_events", "room_member_mutes", "room_member_nicknames", "room_membership_operations", "room_memberships", "room_operation_admissions",
        "room_operation_receipts", "room_pinned_messages", "room_read_receipts", "room_recovery_topology", "room_timeline_activities", "rooms",
        "social_block_revisions", "social_relationship_revisions", "special_account_message_audit", "special_account_message_operations", "special_accounts", "stranger_message_windows",
        "support_conversation_sessions", "sync_receipts", "sync_snapshot_artifacts", "sync_snapshot_pages", "sync_tokens", "user_add_preferences",
        "user_blocks", "user_contact_aliases", "user_direct_send_policy_versions", "user_live_activity_preferences", "user_live_presence_leases", "user_projection_checkpoints",
        "user_projection_effects", "user_projection_ready", "user_projection_versions", "user_read_receipt_preferences", "user_relationships", "user_room_preferences",
        "user_state_event_outbox", "user_state_event_receipts", "user_stranger_message_preferences", "user_sync_log", "user_sync_retention", "user_sync_sequences",
        "user_sync_wake_outbox",
    ]

    static let checks: [SchemaContractCheck] = [
        .init(
            tag: "user_projection_ready[independent-consumer]",
            sqlTemplate: #"""
                SELECT EXISTS(SELECT 1 FROM information_schema.columns
                    WHERE table_schema='{{schema}}' AND table_name='user_projection_ready'
                      AND column_name='revision' AND data_type='bigint' AND is_nullable='NO')
                  AND EXISTS(SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
                    WHERE n.nspname='{{schema}}' AND p.proname='enqueue_user_projection_v8'
                      AND p.proconfig @> ARRAY['enable_seqscan=off','jit=off']
                      AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='0ff70a81f821565afb83927a8f69a3bcfb9d042123948159a65e20b1646d4434') AS ok
                """#
        ),
        .init(
            tag: "room_dispatch[contract]",
            sqlTemplate: #"""
                SELECT (
                to_regclass('{{schema}}.room_dispatch_outbox') IS NULL
                AND EXISTS (SELECT 1 FROM pg_index i
                    WHERE i.indrelid=to_regclass('{{schema}}.room_dispatch_progress')
                      AND i.indexrelid=to_regclass('{{schema}}.room_dispatch_progress_pending_idx')
                      AND i.indisvalid AND i.indisready AND i.indpred IS NOT NULL)
                AND EXISTS (SELECT 1 FROM pg_index i
                    WHERE i.indrelid=to_regclass('{{schema}}.rooms')
                      AND i.indexrelid=to_regclass('{{schema}}.rooms_large_dispatch_scan_idx')
                      AND i.indisvalid AND i.indisready
                      AND pg_get_indexdef(i.indexrelid,1,true)='room_id'
                      AND pg_get_expr(i.indpred,i.indrelid)='(capacity_class = ''large''::text)')
                AND (SELECT count(*)=2 FROM information_schema.columns c
                    WHERE c.table_schema='{{schema}}' AND c.table_name='message_send_completions' AND c.is_nullable='NO'
                      AND ((c.column_name='dispatch_mentioned_user_ids' AND c.udt_name='_uuid')
                        OR (c.column_name='dispatch_mentions_everyone' AND c.udt_name='bool')))
                AND EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgrelid=to_regclass('{{schema}}.room_events') AND t.tgname='room_events_immutable'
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
                        WHERE c.table_schema='{{schema}}' AND c.table_name='account_notification_outbox' AND c.column_name=required.name
                          AND c.udt_name=required.type AND c.is_nullable=required.nullable))
                AND NOT EXISTS (SELECT 1 FROM (VALUES ('CHECK ((room_sequence > 0))'),('CHECK ((membership_revision >= 0))'),('CHECK ((attempt >= 0))'),('CHECK (isfinite(created_at))'),('CHECK (isfinite(next_attempt_at))'),('CHECK (((claim_token IS NULL) = (lease_expires_at IS NULL)))'),('PRIMARY KEY (user_id, source_event_id)'),('CHECK ((user_id <> sender_user_id))'),('CHECK (isfinite(lease_expires_at))')) AS required(definition)
                    WHERE NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid=to_regclass('{{schema}}.account_notification_outbox')
                        AND c.convalidated AND NOT c.condeferrable AND pg_get_constraintdef(c.oid)=required.definition
                        AND (c.contype='c' OR EXISTS (SELECT 1 FROM pg_index i WHERE i.indexrelid=c.conindid AND i.indisvalid AND i.indisready))))
                AND EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid=to_regclass('{{schema}}.account_notification_outbox')
                    AND i.indexrelid=to_regclass('{{schema}}.account_notification_outbox_due_idx') AND i.indisvalid AND i.indisready AND i.indpred IS NULL
                    AND pg_get_indexdef(i.indexrelid) LIKE '%USING btree (next_attempt_at, created_at, user_id, source_event_id)')
                AND EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid=to_regclass('{{schema}}.account_notification_outbox')
                    AND i.indexrelid=to_regclass('{{schema}}.account_notification_outbox_room_idx') AND i.indisvalid AND i.indisready AND i.indpred IS NULL
                    AND pg_get_indexdef(i.indexrelid) LIKE '%USING btree (user_id, room_id, room_sequence)')
                AND EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid=to_regclass('{{schema}}.account_notification_outbox')
                    AND i.indexrelid=to_regclass('{{schema}}.account_notification_outbox_expiry_idx') AND i.indisvalid AND i.indisready AND i.indpred IS NULL
                    AND pg_get_indexdef(i.indexrelid) LIKE '%USING btree (created_at, user_id, source_event_id)')
                AND NOT EXISTS (SELECT 1 FROM (VALUES ('user_id','uuid','NO'),
                ('source_event_id','uuid','NO'),
                ('device_id','uuid','NO'),
                ('endpoint_generation','uuid','NO'),
                ('status','text','NO'),
                ('delivered_at','timestamptz','NO')) AS required(name,type,nullable)
                    WHERE NOT EXISTS (SELECT 1 FROM information_schema.columns c
                        WHERE c.table_schema='{{schema}}' AND c.table_name='account_notification_deliveries' AND c.column_name=required.name
                          AND c.udt_name=required.type AND c.is_nullable=required.nullable))
                AND EXISTS (SELECT 1 FROM information_schema.columns c
                    WHERE c.table_schema='{{schema}}' AND c.table_name='push_device_endpoints' AND c.column_name='pull_secret_digest'
                      AND c.udt_name='bytea' AND c.is_nullable='YES')
                AND EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid=to_regclass('{{schema}}.user_state_event_outbox')
                    AND c.contype='c' AND c.convalidated AND pg_get_constraintdef(c.oid) LIKE '%room_head%')
                AND EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid=to_regclass('{{schema}}.user_state_event_receipts')
                    AND c.contype='c' AND c.convalidated AND pg_get_constraintdef(c.oid) LIKE '%room_head%')
                ) AS ok
                """#
        ),
        .init(
            tag: "public_profile_update_outbox.publication",
            sqlTemplate: #"""
                SELECT (
                    (SELECT array_agg(attname::text ORDER BY attnum) = ARRAY['publication_sequence','source_event_id','source_user_id','revision','created_at']
                        FROM pg_attribute WHERE attrelid=to_regclass('{{schema}}.public_profile_update_outbox') AND attnum>0 AND NOT attisdropped)
                    AND (SELECT count(*)=5 FROM pg_attribute WHERE attrelid=to_regclass('{{schema}}.public_profile_update_outbox')
                        AND attnum>0 AND NOT attisdropped AND attnotnull
                        AND ((attname IN ('publication_sequence','revision') AND atttypid='bigint'::regtype)
                          OR (attname IN ('source_event_id','source_user_id') AND atttypid='uuid'::regtype)
                          OR (attname='created_at' AND atttypid='timestamptz'::regtype)))
                    AND (SELECT count(*)=8 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.profile_security_invalidation_outbox')
                        AND convalidated AND NOT condeferrable AND pg_get_constraintdef(oid) IN
                        ('PRIMARY KEY (source_event_id)','CHECK ((revision > 0))','CHECK ((retry_count >= 0))',
                         'CHECK ((profile_state = ANY (ARRAY[''deleted''::text, ''suspended''::text, ''hidden''::text])))',
                         'CHECK ((state = ANY (ARRAY[''pending''::text, ''claimed''::text, ''completed''::text])))',
                         'CHECK (((state = ''claimed''::text) = (claim_token IS NOT NULL)))',
                         'CHECK (((state = ''claimed''::text) = (lease_expires_at IS NOT NULL)))',
                         'CHECK (((state = ''completed''::text) = (completed_at IS NOT NULL)))'))
                    AND (SELECT array_agg(attname::text ORDER BY attnum) = ARRAY['source_event_id','source_user_id','revision','profile_state','profile_updated_at','state','claim_token','lease_expires_at','enumeration_checkpoint','retry_count','created_at','completed_at']
                        FROM pg_attribute WHERE attrelid=to_regclass('{{schema}}.profile_security_invalidation_outbox') AND attnum>0 AND NOT attisdropped)
                    AND (SELECT count(*)=12 FROM pg_attribute WHERE attrelid=to_regclass('{{schema}}.profile_security_invalidation_outbox')
                        AND attnum>0 AND NOT attisdropped
                        AND attnotnull = (attname IN ('source_event_id','source_user_id','revision','profile_state','profile_updated_at','state','retry_count','created_at'))
                        AND ((attname IN ('source_event_id','source_user_id','claim_token','enumeration_checkpoint') AND atttypid='uuid'::regtype)
                          OR (attname IN ('revision','retry_count') AND atttypid='bigint'::regtype)
                          OR (attname IN ('profile_state','state') AND atttypid='text'::regtype)
                          OR (attname IN ('profile_updated_at','lease_expires_at','created_at','completed_at') AND atttypid='timestamptz'::regtype)))
                    AND (SELECT count(*)=2 FROM pg_index WHERE indrelid=to_regclass('{{schema}}.profile_security_invalidation_outbox')
                        AND indisvalid AND indisready AND replace(pg_get_indexdef(indexrelid),'{{schema}}.','im.') IN
                          ('CREATE INDEX profile_security_invalidation_claim_idx ON im.profile_security_invalidation_outbox USING btree (state, lease_expires_at, created_at) WHERE (state <> ''completed''::text)',
                           'CREATE INDEX profile_security_invalidation_cleanup_idx ON im.profile_security_invalidation_outbox USING btree (completed_at, source_event_id) WHERE (state = ''completed''::text)'))
                    AND EXISTS (SELECT 1 FROM pg_index WHERE indrelid=to_regclass('{{schema}}.public_profile_update_outbox')
                        AND indisvalid AND indisready AND replace(pg_get_indexdef(indexrelid),'{{schema}}.','im.') =
                          'CREATE INDEX public_profile_update_cleanup_idx ON im.public_profile_update_outbox USING btree (created_at, publication_sequence)')
                    AND EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid=to_regclass('{{schema}}.public_profile_update_outbox')
                        AND attname='publication_sequence' AND atttypid='bigint'::regtype AND attnotnull AND NOT attisdropped)
                    AND EXISTS (SELECT 1 FROM pg_constraint c JOIN pg_index i ON i.indexrelid=c.conindid
                        WHERE c.conrelid=to_regclass('{{schema}}.public_profile_update_outbox') AND c.contype='u'
                          AND pg_get_constraintdef(c.oid)='UNIQUE (publication_sequence)' AND i.indisvalid AND i.indisready)
                    AND (SELECT count(*)=2 FROM pg_attribute WHERE attrelid=to_regclass('{{schema}}.author_presentation_change_head')
                        AND attnum>0 AND NOT attisdropped AND attnotnull
                        AND ((attname='singleton' AND atttypid='boolean'::regtype) OR (attname='sequence' AND atttypid='bigint'::regtype)))
                    AND (SELECT count(*)=3 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.author_presentation_change_head')
                        AND pg_get_constraintdef(oid) IN ('PRIMARY KEY (singleton)','CHECK (singleton)','CHECK ((sequence >= 0))'))
                    AND EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                        WHERE t.tgrelid=to_regclass('{{schema}}.public_profile_update_outbox') AND t.tgname='public_profile_update_sequence'
                          AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=7 AND t.tgqual IS NULL
                          AND p.pronamespace=to_regnamespace('{{schema}}') AND p.proname='sequence_public_profile_update'
                          AND p.pronargs=0 AND p.prorettype='trigger'::regtype AND NOT p.prosecdef
                          AND p.proconfig=ARRAY['search_path=pg_catalog, {{schema}}']
                          AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='1f3a50676f367fda1d4c86b74181ffed5545b580c75955f39e74e0e4f26d87cd')
                    AND EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                        WHERE t.tgrelid=to_regclass('{{schema}}.group_join_requests') AND t.tgname='group_join_review_authority'
                          AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=29 AND t.tgqual IS NULL
                          AND NOT t.tgdeferrable AND NOT t.tginitdeferred AND t.tgattr=''::int2vector
                          AND p.pronamespace=to_regnamespace('{{schema}}') AND p.proname='advance_group_join_review_authority'
                          AND p.pronargs=0 AND p.prorettype='trigger'::regtype AND p.provolatile='v' AND NOT p.prosecdef
                          AND p.proconfig=ARRAY['search_path=pg_catalog, {{schema}}']
                          AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='e4b511833176d91162bd58ac572d456a6b45a97c7518d31694530e5860c86d24')
                    AND (SELECT count(*)=6 FROM pg_attribute WHERE attrelid=to_regclass('{{schema}}.author_presentation_control_changes')
                        AND attnum>0 AND NOT attisdropped AND attnotnull
                        AND ((attname IN ('publication_sequence','revision') AND atttypid='bigint'::regtype)
                          OR (attname IN ('owner_user_id','target_user_id') AND atttypid='uuid'::regtype)
                          OR (attname='kind' AND atttypid='text'::regtype)
                          OR (attname='created_at' AND atttypid='timestamptz'::regtype)))
                    AND (SELECT count(*)=6 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.author_presentation_control_changes')
                        AND convalidated AND NOT condeferrable AND pg_get_constraintdef(oid) IN
                        ('PRIMARY KEY (publication_sequence)','CHECK ((publication_sequence > 0))','CHECK ((revision > 0))',
                         'CHECK (isfinite(created_at))','CHECK ((owner_user_id <> target_user_id))',
                         'CHECK ((kind = ANY (ARRAY[''contact_alias''::text, ''relationship''::text, ''user_block''::text])))'))
                    AND EXISTS (SELECT 1 FROM pg_index WHERE indrelid=to_regclass('{{schema}}.author_presentation_control_changes')
                        AND indisvalid AND indisready AND replace(pg_get_indexdef(indexrelid),'{{schema}}.','im.') =
                          'CREATE INDEX author_presentation_control_changes_cleanup_idx ON im.author_presentation_control_changes USING btree (created_at, publication_sequence)')
                    AND (SELECT count(*)=3 FROM (VALUES
                        ('user_contact_aliases','contact_alias_presentation_change','capture_contact_alias_presentation_change','dbade31ad5281c8350bfeb1361ffb244cca22be5fd919a948c8a7d0a1ce89663'),
                        ('social_relationship_revisions','relationship_presentation_change','capture_social_presentation_change','3530c50829d93ca27c77458a303636021f6c6b360f4024d82796b759dcd2d0a5'),
                        ('social_block_revisions','user_block_presentation_change','capture_social_presentation_change','3530c50829d93ca27c77458a303636021f6c6b360f4024d82796b759dcd2d0a5')
                        ) expected(table_name,trigger_name,function_name,body_hash)
                        JOIN pg_trigger t ON t.tgrelid=to_regclass('{{schema}}.'||expected.table_name) AND t.tgname=expected.trigger_name
                        JOIN pg_proc p ON p.oid=t.tgfoid
                        WHERE t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=21 AND t.tgqual IS NULL
                          AND t.tgdeferrable AND t.tginitdeferred AND t.tgattr=''::int2vector
                          AND p.pronamespace=to_regnamespace('{{schema}}') AND p.proname=expected.function_name
                          AND p.pronargs=0 AND p.prorettype='trigger'::regtype AND p.provolatile='v' AND NOT p.prosecdef
                          AND p.proconfig=ARRAY['search_path=pg_catalog, {{schema}}']
                          AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')=expected.body_hash)
                    AND EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace=to_regnamespace('{{schema}}')
                        AND p.proname='append_author_presentation_control_change'
                        AND p.proargtypes=ARRAY['text'::regtype,'uuid'::regtype,'uuid'::regtype,'bigint'::regtype]::oidvector
                        AND p.prorettype='void'::regtype AND p.provolatile='v' AND NOT p.prosecdef
                        AND p.proconfig=ARRAY['search_path=pg_catalog, {{schema}}']
                        AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='1b5a8cf836aceab3ae591fcabca12ac2f76d788aff2c88a358da305a750a1d19')
                ) AS ok
                """#
        ),
        .init(
            tag: "account_password_login_rate_limits.index",
            sqlTemplate: #"""
                SELECT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='{{schema}}'
                    AND indexname='account_password_login_rate_limits_cleanup_idx'
                    AND indexdef LIKE '%USING btree (updated_at, account_handle)') AS ok
                """#
        ),
        .init(
            tag: "device_revocation_events.commit_order",
            sqlTemplate: #"""
                SELECT EXISTS (
                    SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
                    JOIN pg_language l ON l.oid = p.prolang
                    WHERE t.tgrelid = to_regclass('{{schema}}.device_revocation_events')
                      AND t.tgname = 'device_revocation_events_commit_order'
                      AND t.tgtype = 6 AND t.tgenabled = 'O' AND NOT t.tgisinternal
                      AND t.tgqual IS NULL AND t.tgnargs = 0
                      AND p.pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = '{{schema}}')
                      AND p.proname = 'serialize_device_revocation_events'
                      AND p.provolatile = 'v' AND NOT p.prosecdef AND l.lanname = 'plpgsql'
                      AND encode(sha256(convert_to(p.prosrc, 'UTF8')), 'hex') = 'e07c509b2a449890909eb9b8ba54622f477857fa3d49b949de7bc6b09726a107'
                ) AND EXISTS (
                    SELECT 1 FROM pg_attribute a JOIN pg_depend d
                      ON d.refobjid = a.attrelid AND d.refobjsubid = a.attnum
                     AND d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass AND d.deptype = 'i'
                    JOIN pg_sequence s ON s.seqrelid = d.objid
                    WHERE a.attrelid = to_regclass('{{schema}}.device_revocation_events')
                      AND a.attname = 'event_id' AND a.attidentity = 'a' AND a.attnotnull
                      AND s.seqincrement = 1 AND s.seqcache = 1 AND NOT s.seqcycle
                ) AS ok
                """#
        ),
        .init(
            tag: "message_edit_visibility.retained_audience",
            sqlTemplate: #"""
                SELECT (SELECT count(*) = 5 FROM information_schema.columns
                    WHERE table_schema = '{{schema}}' AND table_name = 'message_edit_visibility'
                      AND (column_name, udt_name, is_nullable) IN (
                        ('message_id','uuid','NO'), ('message_revision','int8','NO'), ('room_id','uuid','NO'),
                        ('room_sequence','int8','NO'), ('committed_membership_revision','int8','NO')))
                AND (SELECT count(*) = 5 FROM pg_constraint
                    WHERE conrelid = to_regclass('{{schema}}.message_edit_visibility')
                      AND convalidated AND NOT condeferrable AND pg_get_constraintdef(oid) IN (
                        'PRIMARY KEY (message_id, message_revision)', 'UNIQUE (room_id, room_sequence)',
                        'CHECK ((message_revision > 1))', 'CHECK ((room_sequence > 0))',
                        'CHECK ((committed_membership_revision >= 0))'))
                AND EXISTS (SELECT 1 FROM pg_index WHERE indrelid = to_regclass('{{schema}}.message_edit_visibility')
                    AND indisvalid AND indisready AND replace(pg_get_indexdef(indexrelid), '{{schema}}.', 'im.') =
                      'CREATE INDEX message_edit_visibility_latest_idx ON im.message_edit_visibility USING btree (message_id, room_sequence DESC) INCLUDE (message_revision, room_id, committed_membership_revision)')
                AND EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
                    WHERE t.tgrelid = to_regclass('{{schema}}.room_events')
                      AND t.tgname = 'room_events_capture_message_edit_visibility' AND t.tgtype = 5
                      AND t.tgenabled = 'O' AND NOT t.tgisinternal AND t.tgnargs = 0
                      AND replace(pg_get_triggerdef(t.oid), '{{schema}}.', 'im.') =
                        'CREATE TRIGGER room_events_capture_message_edit_visibility AFTER INSERT ON im.room_events FOR EACH ROW WHEN ((new.event_type = ''message.edited''::text)) EXECUTE FUNCTION im.capture_message_edit_visibility()'
                      AND p.pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = '{{schema}}')
                      AND p.proname = 'capture_message_edit_visibility' AND p.provolatile = 'v'
                      AND encode(sha256(convert_to(replace(p.prosrc, '{{schema}}.', 'im.'), 'UTF8')), 'hex') =
                        '9a65af68788b14feada5f134995fd383f989c7fb1d19ab26cb98bee55c78a2ef')
                AND EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
                    WHERE t.tgrelid = to_regclass('{{schema}}.message_edit_visibility')
                      AND t.tgname = 'message_edit_visibility_immutable' AND t.tgtype = 27
                      AND t.tgenabled = 'O' AND NOT t.tgisinternal AND t.tgqual IS NULL AND t.tgnargs = 0
                      AND p.pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = '{{schema}}')
                      AND p.proname = 'reject_message_edit_visibility_mutation' AND p.provolatile = 'v'
                      AND encode(sha256(convert_to(replace(p.prosrc, '{{schema}}.', 'im.'), 'UTF8')), 'hex') =
                        'a52c164473945fe31a93463e3d9597a62aa6af6815b22d434075b0db6aa33892') AS ok
                """#
        ),
        .init(
            tag: "room_operation_admissions.contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS(SELECT 1 FROM (VALUES ('domain','text'),('actor_user_id','uuid'),('operation_id','uuid'),('room_id','uuid'),('kind','text'),('admission','jsonb')) expected(name,type)
                    LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}' AND actual.table_name='room_operation_admissions'
                    AND actual.column_name=expected.name AND actual.udt_name=expected.type WHERE actual.column_name IS NULL)
                    AND EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgrelid=to_regclass('{{schema}}.room_operation_admissions') AND t.tgname='room_operation_admissions_immutable'
                    AND t.tgtype=27 AND t.tgenabled='O' AND NOT t.tgisinternal AND p.proname='reject_immutable_row_mutation'
                    AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}')
                    AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='d7a6f3c16b0dd6796d614d00d3141b1cd262d384420b8e8782063fefa7abdd41') AS ok
                """#
        ),
        .init(
            tag: "room_operation_receipts.contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS(SELECT 1 FROM (VALUES ('domain','text'),('actor_user_id','uuid'),('operation_id','uuid'),('room_id','uuid'),('kind','text'),('receipt','jsonb')) expected(name,type)
                    LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}' AND actual.table_name='room_operation_receipts'
                    AND actual.column_name=expected.name AND actual.udt_name=expected.type WHERE actual.column_name IS NULL)
                    AND EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgrelid=to_regclass('{{schema}}.room_operation_receipts') AND t.tgname='room_operation_receipts_immutable'
                    AND t.tgtype=27 AND t.tgenabled='O' AND NOT t.tgisinternal AND p.proname='reject_immutable_row_mutation'
                    AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}')
                    AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='d7a6f3c16b0dd6796d614d00d3141b1cd262d384420b8e8782063fefa7abdd41') AS ok
                """#
        ),
        .init(
            tag: "account_operation_receipts.contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS(SELECT 1 FROM (VALUES ('domain','text'),('actor_user_id','uuid'),('operation_id','uuid'),('kind','text'),('receipt','jsonb')) expected(name,type)
                LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}' AND actual.table_name='account_operation_receipts'
                AND actual.column_name=expected.name AND actual.udt_name=expected.type WHERE actual.column_name IS NULL)
                AND EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid WHERE t.tgrelid=to_regclass('{{schema}}.account_operation_receipts')
                AND t.tgname='account_operation_receipts_immutable' AND t.tgtype=27 AND t.tgenabled='O' AND NOT t.tgisinternal
                AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}') AND p.proname='reject_immutable_row_mutation'
                AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='d7a6f3c16b0dd6796d614d00d3141b1cd262d384420b8e8782063fefa7abdd41') AS ok
                """#
        ),
        .init(
            tag: "group_creation_owner_receipts.proof_contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS(SELECT 1 FROM (VALUES ('actor_user_id','uuid'),('operation_id','uuid'),('receipt','jsonb')) expected(name,type)
                  LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}' AND actual.table_name='group_creation_owner_receipts'
                  AND actual.column_name=expected.name AND actual.udt_name=expected.type WHERE actual.column_name IS NULL)
                  AND EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                  WHERE t.tgrelid=to_regclass('{{schema}}.group_creation_owner_receipts') AND t.tgname='group_creation_owner_receipts_immutable'
                  AND t.tgtype=27 AND t.tgenabled='O' AND NOT t.tgisinternal
                  AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}')
                  AND p.proname='reject_immutable_row_mutation'
                  AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='d7a6f3c16b0dd6796d614d00d3141b1cd262d384420b8e8782063fefa7abdd41') AS ok
                """#
        ),
        .init(
            tag: "group_creation_operations.phase_contract",
            sqlTemplate: #"""
                SELECT EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                WHERE t.tgrelid=to_regclass('{{schema}}.group_creation_operations') AND t.tgname='group_creation_operations_immutable' AND t.tgtype=27 AND t.tgenabled='O' AND NOT t.tgisinternal
                AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}') AND p.proname='protect_group_creation_operation'
                AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='a354748ea0cce1272b71677a31b7283e65afb16e7c85e6de2718c16f87068906') AS ok
                """#
        ),
        .init(
            tag: "group_creation_pages.phase_contract",
            sqlTemplate: #"""
                SELECT EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                WHERE t.tgrelid=to_regclass('{{schema}}.group_creation_pages') AND t.tgname='group_creation_pages_immutable' AND t.tgtype=27 AND t.tgenabled='O' AND NOT t.tgisinternal
                AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}') AND p.proname='protect_group_creation_page'
                AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='a45bfee14a604073a9ebe957298d8d89095a05ed74f05d44688b086ffb8f6252') AS ok
                """#
        ),
        .init(
            tag: "direct_room_operation_handoffs.phase_contract",
            sqlTemplate: #"""
                SELECT EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                WHERE t.tgrelid=to_regclass('{{schema}}.direct_room_operation_handoffs') AND t.tgname='direct_room_handoff_protected' AND t.tgtype=27 AND t.tgenabled='O' AND NOT t.tgisinternal
                AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}') AND p.proname='protect_direct_room_handoff'
                AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='a07b99dcb5c8a8d36a42df5cee4e59a868a5516e889d8ab6668b2ee2c56a80cd') AS ok
                """#
        ),
        .init(
            tag: "group_invitation_control_commands.operation_contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS(SELECT 1 FROM (VALUES ('actor_user_id','uuid'),('operation_id','uuid'),('command','jsonb')) expected(name,type)
                LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}' AND actual.table_name='group_invitation_control_commands'
                AND actual.column_name=expected.name AND actual.udt_name=expected.type WHERE actual.column_name IS NULL)
                AND EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid WHERE t.tgrelid=to_regclass('{{schema}}.group_invitation_control_commands')
                AND t.tgname='group_invitation_command_immutable' AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=27
                AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}') AND p.proname='reject_immutable_row_mutation'
                AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='d7a6f3c16b0dd6796d614d00d3141b1cd262d384420b8e8782063fefa7abdd41') AS ok
                """#
        ),
        .init(
            tag: "remote_device_revocation_baselines.operation_contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS(SELECT 1 FROM (VALUES ('actor_user_id','uuid'),('current_device_id','uuid'),('baseline','jsonb')) expected(name,type)
                LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}' AND actual.table_name='remote_device_revocation_baselines'
                AND actual.column_name=expected.name AND actual.udt_name=expected.type AND actual.is_nullable='NO' WHERE actual.column_name IS NULL)
                AND EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.remote_device_revocation_baselines') AND contype='p' AND convalidated AND NOT condeferrable
                    AND pg_get_constraintdef(oid)='PRIMARY KEY (baseline_id)')
                AND EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.remote_device_revocation_baselines') AND contype='c' AND convalidated
                    AND position('jsonb_typeof' in pg_get_constraintdef(oid))>0 AND position('octet_length' in pg_get_constraintdef(oid))>0
                    AND position('32768' in pg_get_constraintdef(oid))>0)
                AND EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid WHERE t.tgrelid=to_regclass('{{schema}}.remote_device_revocation_baselines')
                AND t.tgname='remote_device_revocation_baseline_immutable' AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=27
                AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}') AND p.proname='guard_remote_device_revocation_metadata'
                AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='8764df0a3c45f5764d149d8db4cef3da8574a4c02c09eceea36731999106090e') AS ok
                """#
        ),
        .init(
            tag: "remote_device_revocation_receipts.operation_contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS(SELECT 1 FROM (VALUES ('actor_user_id','uuid'),('current_device_id','uuid'),('receipt','jsonb')) expected(name,type)
                LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}' AND actual.table_name='remote_device_revocation_receipts'
                AND actual.column_name=expected.name AND actual.udt_name=expected.type AND actual.is_nullable='NO' WHERE actual.column_name IS NULL)
                AND EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.remote_device_revocation_receipts') AND contype='p' AND convalidated AND NOT condeferrable
                    AND pg_get_constraintdef(oid)='PRIMARY KEY (actor_user_id, operation_id)')
                AND EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.remote_device_revocation_receipts') AND contype='c' AND convalidated
                    AND position('jsonb_typeof' in pg_get_constraintdef(oid))>0 AND position('octet_length' in pg_get_constraintdef(oid))>0
                    AND position('65536' in pg_get_constraintdef(oid))>0)
                AND EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid WHERE t.tgrelid=to_regclass('{{schema}}.remote_device_revocation_receipts')
                AND t.tgname='remote_device_revocation_receipt_immutable' AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=27
                AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}') AND p.proname='guard_remote_device_revocation_metadata'
                AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='8764df0a3c45f5764d149d8db4cef3da8574a4c02c09eceea36731999106090e') AS ok
                """#
        ),
        .init(
            tag: "remote_device_revocation_baselines.expiry_contract",
            sqlTemplate: #"""
                SELECT (SELECT count(*)=2 FROM information_schema.columns WHERE table_schema='{{schema}}'
                  AND table_name='remote_device_revocation_baselines' AND is_nullable='NO'
                  AND (column_name,udt_name) IN (('baseline_id','uuid'),('expires_at','timestamptz')))
                AND EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='{{schema}}'
                  AND table_name='remote_device_revocation_receipts' AND column_name='operation_id' AND udt_name='uuid' AND is_nullable='NO')
                AND EXISTS(SELECT 1 FROM pg_index i JOIN pg_class idx ON idx.oid=i.indexrelid JOIN pg_am am ON am.oid=idx.relam
                  WHERE i.indrelid=to_regclass('{{schema}}.remote_device_revocation_baselines') AND idx.relname='remote_device_revocation_baseline_expiry_idx'
                  AND am.amname='btree' AND i.indisvalid AND i.indisready AND i.indpred IS NULL AND i.indexprs IS NULL
                  AND pg_get_indexdef(i.indexrelid,1,TRUE)='expires_at') AS ok
                """#
        ),
        .init(
            tag: "user_live_presence_leases.publication_contract",
            sqlTemplate: #"""
                SELECT EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='{{schema}}'
                AND table_name='user_live_presence_leases' AND column_name='publication_suppressed'
                AND udt_name='bool' AND is_nullable='NO' AND column_default='true') AS ok
                """#
        ),
        .init(
            tag: "forward_plan_operations.contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS (SELECT 1 FROM (VALUES ('actor_user_id','uuid'),('operation_id','uuid'),
                    ('command_json','jsonb'),('progress_json','jsonb'),('resolved_json','jsonb'),('next_action_at','timestamptz')) expected(name,type)
                    LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}'
                        AND actual.table_name='forward_plan_operations' AND actual.column_name=expected.name AND actual.udt_name=expected.type
                    WHERE actual.column_name IS NULL)
                    AND EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid=to_regclass('{{schema}}.forward_plan_operations')
                        AND tgname='forward_plan_operations_original' AND tgenabled='O' AND NOT tgisinternal AND tgtype=27)
                    AND EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                        WHERE t.tgrelid=to_regclass('{{schema}}.forward_plan_operations') AND t.tgname='forward_plan_operations_original'
                        AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}')
                        AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='51b66dc9cf338f109a7d2ab484425a5ce0df88b2741d5e5de7a4d6594c4b9afb')
                    AND EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid=to_regclass('{{schema}}.forward_preparation_rejections')
                        AND tgname='forward_preparation_rejections_immutable' AND tgenabled='O' AND NOT tgisinternal AND tgtype=27) AS ok
                """#
        ),
        .init(
            tag: "rooms.lifecycle",
            sqlTemplate: #"""
                SELECT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='{{schema}}'
                    AND table_name='rooms' AND column_name='dissolved_at' AND udt_name='timestamptz' AND is_nullable='YES')
                  AND EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.rooms')
                    AND conname='rooms_dissolved_check' AND convalidated)
                  AND EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid=to_regclass('{{schema}}.rooms')
                    AND tgname='rooms_dissolution_immutable' AND tgenabled='O' AND NOT tgisinternal AND tgtype=19)
                  AND (SELECT count(*)=2 FROM pg_constraint WHERE conrelid IN
                    (to_regclass('{{schema}}.room_operation_admissions'),to_regclass('{{schema}}.room_operation_receipts'))
                    AND contype='c' AND convalidated AND pg_get_constraintdef(oid) LIKE '%groupOwnership%groupDissolution%') AS ok
                """#
        ),
        .init(
            tag: "message_send_completions.contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS (
                    SELECT 1 FROM (VALUES ('operation_fingerprint','bytea'),('operation_resolved_at_ms','int8'),('rejection_code','text'),('submission_deadline','timestamptz')) expected(name,type)
                    LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}'
                        AND actual.table_name='message_send_completions' AND actual.column_name=expected.name
                        AND actual.udt_name=expected.type
                    WHERE actual.column_name IS NULL)
                  AND (SELECT count(*) = 5 FROM information_schema.columns
                    WHERE table_schema='{{schema}}' AND table_name='message_send_completions' AND is_nullable='YES'
                      AND column_name IN ('message_id','event_id','room_sequence','timeline_sequence','accepted_membership_revision'))
                  AND (SELECT count(*) = 3 FROM pg_constraint
                    WHERE conrelid=to_regclass('{{schema}}.message_send_completions') AND convalidated AND NOT condeferrable
                      AND conname IN ('message_send_completions_result_check','message_send_completions_rejection_code_check','message_send_completions_submission_deadline_finite'))
                  AND to_regclass('{{schema}}.message_send_operation_receipts') IS NULL
                  AND to_regclass('{{schema}}.messages_room_sender_client_key') IS NULL
                  AND EXISTS (SELECT 1 FROM pg_constraint c JOIN pg_index i ON i.indexrelid=c.conindid
                    WHERE c.conrelid=to_regclass('{{schema}}.message_send_completions') AND c.contype='p'
                      AND c.convalidated AND NOT c.condeferrable AND i.indisvalid AND i.indisready
                      AND pg_get_constraintdef(c.oid)='PRIMARY KEY (room_id, sender_user_id, client_message_id)')
                  AND EXISTS (SELECT 1 FROM pg_index i
                      WHERE i.indrelid=to_regclass('{{schema}}.message_send_completions')
                        AND i.indexrelid=to_regclass('{{schema}}.message_send_completions_dispatch_sequence_idx')
                        AND i.indisunique AND i.indisvalid AND i.indisready AND i.indnkeyatts=3 AND i.indnatts=3
                        AND pg_get_indexdef(i.indexrelid,1,true)='((room_sequence / 64 % 4::bigint)::smallint)'
                        AND pg_get_indexdef(i.indexrelid,2,true)='room_id'
                        AND pg_get_indexdef(i.indexrelid,3,true)='room_sequence'
                        AND pg_get_expr(i.indpred,i.indrelid)='(rejection_code IS NULL)')
                  AND to_regclass('{{schema}}.message_send_completions_archival_idx') IS NOT NULL
                  AND EXISTS (SELECT 1 FROM pg_class c JOIN pg_partitioned_table pt ON pt.partrelid=c.oid
                      WHERE c.oid=to_regclass('{{schema}}.message_send_completions_archive') AND c.relkind='p' AND pt.partstrat='r')
                  AND to_regprocedure('{{schema}}.ensure_send_completion_archive_partition(timestamp with time zone)') IS NOT NULL
                  AND to_regprocedure('{{schema}}.drop_expired_send_completion_archive_partitions(timestamp with time zone)') IS NOT NULL
                  AND to_regprocedure('{{schema}}.room_dispatch_head(uuid)') IS NOT NULL
                  AND EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid=to_regclass('{{schema}}.message_send_completions')
                    AND tgname='message_send_completions_immutable' AND tgenabled='O' AND NOT tgisinternal AND tgtype=27) AS ok
                """#
        ),
        .init(
            tag: "message_mutation_receipts.contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS (
                    SELECT 1 FROM (VALUES ('actor_user_id','uuid'),('operation_id','uuid'),
                        ('room_id','uuid'),('message_id','uuid'),('kind','text'),('fingerprint_version','int2'),
                        ('request_fingerprint','bytea'),('receipt','jsonb'),('resolved_at','timestamptz')) expected(name,type)
                    LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}'
                        AND actual.table_name='message_mutation_receipts' AND actual.column_name=expected.name
                        AND actual.udt_name=expected.type AND actual.is_nullable='NO'
                    WHERE actual.column_name IS NULL)
                  AND EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid=to_regclass('{{schema}}.message_mutation_receipts')
                    AND tgname='message_mutation_receipts_immutable' AND tgenabled='O' AND NOT tgisinternal AND tgtype=27) AS ok
                """#
        ),
        .init(
            tag: "account_favorite_snapshots.contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS (
                    SELECT FROM (VALUES
                      ('account_favorite_snapshots','account_id','uuid','NO'), ('account_favorite_snapshots','favorite_id','uuid','NO'),
                      ('account_favorite_snapshots','saved_at_ms','int8','YES'), ('account_favorite_snapshots','payload','bytea','YES'),
                      ('account_favorite_assets','account_id','uuid','NO'), ('account_favorite_assets','favorite_id','uuid','NO'),
                      ('account_favorite_assets','ordinal','int2','NO'), ('account_favorite_assets','media_id','uuid','NO')
                    ) expected(t,c,typ,nullable)
                    WHERE NOT EXISTS (SELECT FROM information_schema.columns
                      WHERE table_schema='{{schema}}' AND (table_name,column_name,udt_name,is_nullable)=(t,c,typ,nullable)))
                AND NOT EXISTS (
                    SELECT FROM (VALUES
                      ('account_favorite_snapshots','PRIMARY KEY (account_id, favorite_id)'),
                      ('account_favorite_assets','PRIMARY KEY (account_id, favorite_id, ordinal)'),
                      ('account_favorite_snapshots','FOREIGN KEY (account_id) REFERENCES ' || '{{schema}}' || '.public_user_profiles(user_id) ON DELETE CASCADE'),
                      ('account_favorite_assets','FOREIGN KEY (account_id, favorite_id) REFERENCES ' || '{{schema}}' || '.account_favorite_snapshots(account_id, favorite_id) ON DELETE CASCADE'),
                      ('account_favorite_assets','FOREIGN KEY (media_id) REFERENCES ' || '{{schema}}' || '.media_objects(media_id)')
                    ) expected(t,ddl)
                    WHERE NOT EXISTS (SELECT FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}' || '.' || t)
                      AND convalidated AND pg_get_constraintdef(oid)=ddl))
                AND EXISTS (SELECT FROM pg_indexes WHERE schemaname='{{schema}}' AND tablename='account_favorite_snapshots'
                  AND indexname='account_favorite_snapshots_page' AND indexdef LIKE '%USING btree (account_id, saved_at_ms DESC, favorite_id DESC) WHERE (payload IS NOT NULL)')
                AND EXISTS (SELECT FROM pg_trigger tg JOIN pg_proc f ON f.oid=tg.tgfoid
                  WHERE tg.tgrelid=to_regclass('{{schema}}' || '.public_user_profiles') AND tg.tgname='clear_deleted_account_favorites'
                    AND NOT tg.tgisinternal AND tg.tgenabled='O' AND tg.tgtype=17 AND f.proname='delete_account_favorite_snapshots')
                AND EXISTS (SELECT FROM pg_indexes WHERE schemaname='{{schema}}' AND tablename='account_favorite_assets'
                  AND indexname='account_favorite_assets_media' AND indexdef LIKE '%USING btree (media_id, account_id)') AS ok
                """#
        ),
        .init(
            tag: "profile_operation_receipts.contract",
            sqlTemplate: #"""
                SELECT NOT EXISTS (
                    SELECT 1 FROM (VALUES
                        ('profile_operation_receipts','domain','text','NO'),
                        ('profile_operation_receipts','identity_key','text','NO'),
                        ('profile_operation_receipts','actor_user_id','uuid','NO'),
                        ('profile_operation_receipts','operation_id','uuid','NO'),
                        ('profile_operation_receipts','scope_id','uuid','YES'),
                        ('profile_operation_receipts','kind','text','YES'),
                        ('profile_operation_receipts','fingerprint_version','int2','NO'),
                        ('profile_operation_receipts','request_fingerprint','bytea','NO'),
                        ('profile_operation_receipts','outcome_kind','text','YES'),
                        ('profile_operation_receipts','result_revision','int8','YES'),
                        ('profile_operation_receipts','receipt','jsonb','NO'),
                        ('profile_operation_receipts','created_at','timestamptz','NO'),
                        ('user_room_preferences','revision','int8','NO')) AS expected(table_name,column_name,udt_name,is_nullable)
                    LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}'
                        AND (actual.table_name,actual.column_name,actual.udt_name,actual.is_nullable)=
                            (expected.table_name,expected.column_name,expected.udt_name,expected.is_nullable)
                    WHERE actual.column_name IS NULL)
                  AND EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid=to_regclass('{{schema}}.profile_operation_receipts')
                    AND tgname='profile_operation_receipts_immutable' AND tgenabled='O' AND NOT tgisinternal AND tgtype=27)
                  AND EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conrelid=to_regclass('{{schema}}.profile_operation_receipts')
                      AND conname='profile_operation_receipts_domain_check' AND convalidated
                      AND pg_get_constraintdef(oid) LIKE '%result_revision IS NOT NULL%')
                  AND EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conrelid=to_regclass('{{schema}}.profile_operation_receipts')
                      AND contype='u' AND convalidated AND pg_get_constraintdef(oid)='UNIQUE (domain, identity_key)') AS ok
                """#
        ),
        .init(
            tag: "resource_upload_sessions[lifecycle-contract]",
            sqlTemplate: #"""
                SELECT NOT EXISTS (
                    SELECT 1 FROM (VALUES
                      ('resource_group_avatar_closures','actor_user_id','uuid','NO'),
                      ('resource_group_avatar_closures','operation_id','uuid','NO'),
                      ('resource_group_avatar_closures','room_id','uuid','NO'),
                      ('resource_group_avatar_closures','requested_media_id','uuid','YES'),
                      ('resource_group_avatar_closures','expected_revision','int8','NO'),
                      ('resource_group_avatar_closures','closed_at','timestamptz','NO'),
                      ('resource_group_avatars','room_id','uuid','NO'),
                      ('resource_group_avatars','media_id','uuid','YES'),
                      ('resource_group_avatars','revision','int8','NO'),
                      ('resource_group_avatars','updated_by_user_id','uuid','NO'),
                      ('resource_group_avatars','updated_at','timestamptz','NO'),
                      ('resource_group_avatar_operations','actor_user_id','uuid','NO'),
                      ('resource_group_avatar_operations','operation_id','uuid','NO'),
                      ('resource_group_avatar_operations','room_id','uuid','NO'),
                      ('resource_group_avatar_operations','requested_media_id','uuid','YES'),
                      ('resource_group_avatar_operations','expected_revision','int8','NO'),
                      ('resource_group_avatar_operations','resulting_revision','int8','NO'),
                      ('resource_group_avatar_operations','room_sequence','int8','NO'),
                      ('resource_group_avatar_operations','event_id','uuid','NO'),
                      ('resource_group_avatar_operations','created_at','timestamptz','NO'),
                      ('resource_catalog','media_id','uuid','NO'),
                      ('message_media_references','room_id','uuid','NO'),
                      ('message_media_references','room_sequence','int8','NO'),
                      ('resource_catalog','home_kind','text','NO'),
                      ('resource_catalog','home_id','uuid','NO'),
                      ('resource_catalog','usage_kind','text','NO'),
                      ('resource_catalog','generation','int8','NO'),
                      ('resource_catalog','display_name','text','NO'),
                      ('resource_catalog','pixel_width','int4','YES'),
                      ('resource_catalog','pixel_height','int4','YES'),
                      ('resource_catalog','duration_ms','int8','YES'),
                      ('resource_forward_outputs','export_id','uuid','NO'),
                      ('resource_forward_outputs','ordinal','int4','NO'),
                      ('resource_forward_outputs','target_media_id','uuid','NO'),
                      ('resource_forward_outputs','reference_json','jsonb','NO'),
                      ('resource_forward_outputs','byte_count','int8','NO'),
                      ('resource_forward_outputs','sha256','bytea','NO'),
                      ('resource_upload_sessions','session_id','uuid','NO'),
                      ('resource_upload_sessions','media_id','uuid','NO'),
                      ('resource_upload_sessions','home_kind','text','NO'),
                      ('resource_upload_sessions','home_id','uuid','NO'),
                      ('resource_upload_sessions','actor_user_id','uuid','NO'),
                      ('resource_upload_sessions','device_id','uuid','NO'),
                      ('resource_upload_sessions','operation_id','uuid','NO'),
                      ('resource_upload_sessions','request_json','jsonb','NO'),
                      ('resource_upload_sessions','generation','int8','NO'),
                      ('resource_upload_sessions','storage_binding_id','text','NO'),
                      ('resource_upload_sessions','storage_configuration_revision','int4','NO'),
                      ('resource_upload_sessions','placement_json','jsonb','NO'),
                      ('resource_upload_sessions','staging_cleanup_pending','bool','NO'),
                      ('resource_upload_sessions','staging_cleanup_retry_at','timestamptz','NO'),
                      ('resource_upload_sessions','staging_cleanup_claim_token','uuid','YES'),
                      ('resource_upload_sessions','staging_cleanup_lease_expires_at','timestamptz','YES'),
                      ('resource_blob_placements','reference_json','jsonb','NO'),
                      ('resource_blob_placements','byte_count','int8','NO'),
                      ('resource_blob_placements','sha256','bytea','NO'),
                      ('resource_variants','reference_json','jsonb','NO'),
                      ('resource_variants','variant_id','uuid','NO'),
                      ('resource_storage_migrations','operation_id','uuid','NO'),
                      ('resource_storage_migrations','media_id','uuid','NO'),
                      ('resource_storage_migrations','generation','int8','NO'),
                      ('resource_storage_migrations','variant_id','uuid','YES'),
                      ('resource_storage_migrations','request_json','jsonb','NO'),
                      ('resource_storage_migrations','source_json','jsonb','NO'),
                      ('resource_storage_migrations','destination_json','jsonb','NO'),
                      ('resource_storage_migrations','destination_placement_id','uuid','NO'),
                      ('resource_storage_migrations','byte_count','int8','NO'),
                      ('resource_storage_migrations','sha256','bytea','NO'),
                      ('resource_storage_migrations','source_released_at','timestamptz','YES'),
                      ('resource_storage_migrations','state','text','NO'),
                      ('resource_storage_migrations','claim_token','uuid','YES'),
                      ('resource_storage_migrations','lease_expires_at','timestamptz','YES'),
                      ('resource_storage_migrations','attempt_count','int8','NO'),
                      ('resource_storage_migrations','retry_at','timestamptz','NO'),
                      ('resource_storage_migrations','switched_at','timestamptz','YES'),
                      ('resource_storage_migrations','created_at','timestamptz','NO'),
                      ('resource_storage_migrations','updated_at','timestamptz','NO'),
                      ('resource_imports','home_json','jsonb','NO'),
                      ('resource_imports','request_json','jsonb','NO'),
                      ('resource_imports','target_media_id','uuid','NO'),
                      ('resource_imports','source_released_at','timestamptz','YES'),
                      ('resource_import_holds','reference_json','jsonb','NO'),
                      ('resource_import_holds','request_json','jsonb','NO'),
                      ('resource_import_holds','byte_count','int8','NO'),
                      ('resource_import_holds','sha256','bytea','NO'),
                      ('resource_import_holds','content_type','text','NO'),
                      ('resource_import_source_closures','actor_user_id','uuid','NO'),
                      ('resource_import_source_closures','operation_id','uuid','NO'),
                      ('resource_import_source_closures','closed_at','timestamptz','NO')
                    ) expected(table_name,column_name,udt_name,is_nullable)
                    LEFT JOIN information_schema.columns actual
                      ON actual.table_schema = '{{schema}}' AND actual.table_name=expected.table_name
                      AND actual.column_name=expected.column_name AND actual.udt_name=expected.udt_name
                      AND actual.is_nullable=expected.is_nullable
                    WHERE actual.column_name IS NULL
                ) AND NOT EXISTS (
                    SELECT 1 FROM (VALUES
                      ('resource_group_avatar_closures','PRIMARY KEY (actor_user_id, operation_id)'),
                      ('resource_group_avatar_closures','CHECK ((expected_revision >= 0))'),
                      ('resource_group_avatar_closures','CHECK (isfinite(closed_at))'),
                      ('resource_group_avatars','PRIMARY KEY (room_id)'),
                      ('resource_group_avatars','FOREIGN KEY (room_id) REFERENCES im.group_rooms(room_id)'),
                      ('resource_group_avatars','FOREIGN KEY (media_id) REFERENCES im.media_objects(media_id)'),
                      ('resource_group_avatars','CHECK ((revision > 0))'),
                      ('resource_group_avatar_operations','PRIMARY KEY (actor_user_id, operation_id)'),
                      ('resource_group_avatar_operations','UNIQUE (event_id)'),
                      ('resource_group_avatar_operations','CHECK ((expected_revision >= 0))'),
                      ('resource_group_avatar_operations','CHECK ((resulting_revision > 0))'),
                      ('resource_group_avatar_operations','CHECK ((room_sequence > 0))'),
                      ('resource_catalog','PRIMARY KEY (media_id)'),
                      ('resource_catalog','CHECK ((generation > 0))'),
                      ('resource_catalog','CHECK (((duration_ms >= 1) AND (duration_ms <= ''2678400000''::bigint)))'),
                      ('resource_catalog','CHECK ((((pixel_width IS NULL) AND (pixel_height IS NULL)) OR ((pixel_width IS NOT NULL) AND (pixel_height IS NOT NULL) AND ((pixel_width >= 1) AND (pixel_width <= 16384)) AND ((pixel_height >= 1) AND (pixel_height <= 16384)) AND (((pixel_width)::bigint * pixel_height) <= 40000000))))'),
                      ('resource_catalog','FOREIGN KEY (media_id) REFERENCES im.media_objects(media_id)'),
                      ('resource_catalog','CHECK ((((usage_kind = ''user_avatar''::text) AND (home_kind = ''account''::text)) OR ((usage_kind = ANY (ARRAY[''message_attachment''::text, ''group_avatar''::text])) AND (home_kind = ''room''::text))))'),
                      ('resource_forward_outputs','PRIMARY KEY (export_id, ordinal)'),
                      ('resource_forward_outputs','UNIQUE (target_media_id)'),
                      ('resource_forward_outputs','FOREIGN KEY (target_media_id) REFERENCES im.media_objects(media_id)'),
                      ('resource_forward_outputs','FOREIGN KEY (export_id, ordinal) REFERENCES im.message_forward_media_imports(export_id, ordinal)'),
                      ('resource_forward_outputs','CHECK ((byte_count > 0))'),
                      ('resource_forward_outputs','CHECK ((octet_length(sha256) = 32))'),
                      ('resource_upload_sessions','PRIMARY KEY (session_id)'),
                      ('resource_upload_sessions','UNIQUE (media_id)'),
                      ('resource_upload_sessions','UNIQUE (home_kind, home_id, actor_user_id, operation_id)'),
                      ('resource_upload_sessions','CHECK ((generation > 0))'),
                      ('resource_upload_sessions','CHECK ((storage_configuration_revision > 0))'),
                      ('resource_upload_sessions','CHECK (((NOT staging_cleanup_pending) OR (state = ''completed''::text)))'),
                      ('resource_upload_sessions','CHECK (((staging_cleanup_claim_token IS NULL) = (staging_cleanup_lease_expires_at IS NULL)))'),
                      ('resource_upload_sessions','CHECK ((staging_cleanup_pending OR (staging_cleanup_claim_token IS NULL)))'),
                      ('resource_blob_placements','PRIMARY KEY (placement_id)'),
                      ('resource_blob_placements','UNIQUE (media_id, generation)'),
                      ('resource_blob_placements','CHECK ((octet_length(sha256) = 32))'),
                      ('resource_blob_placements','CHECK ((byte_count > 0))'),
                      ('resource_variants','PRIMARY KEY (media_id, generation, recipe, recipe_version, size)'),
                      ('resource_variants','UNIQUE (variant_id)'),
                      ('resource_storage_migrations','PRIMARY KEY (operation_id)'),
                      ('resource_storage_migrations','UNIQUE (destination_placement_id)'),
                      ('resource_storage_migrations','FOREIGN KEY (media_id) REFERENCES im.media_objects(media_id)'),
                      ('resource_storage_migrations','CHECK ((generation > 0))'),
                      ('resource_storage_migrations','CHECK ((byte_count > 0))'),
                      ('resource_storage_migrations','CHECK ((octet_length(sha256) = 32))'),
                      ('resource_storage_migrations','CHECK (((state = ''copying''::text) = (claim_token IS NOT NULL)))'),
                      ('resource_storage_migrations','CHECK (((state = ''copying''::text) = (lease_expires_at IS NOT NULL)))'),
                      ('resource_storage_migrations','CHECK (((state = ''switched''::text) = (switched_at IS NOT NULL)))'),
                      ('resource_storage_migrations','CHECK (((source_released_at IS NULL) OR ((state = ''switched''::text) AND isfinite(source_released_at))))'),
                      ('resource_variants','CHECK (((state <> ''ready''::text) OR ((byte_count IS NOT NULL) AND (sha256 IS NOT NULL) AND (byte_count > 0) AND (octet_length(sha256) = 32))))'),
                      ('resource_imports','PRIMARY KEY (actor_user_id, operation_id)'),
                      ('resource_imports','CHECK (((source_released_at IS NULL) OR ((state = ANY (ARRAY[''processing''::text, ''ready''::text, ''cancelled''::text, ''failed''::text])) AND isfinite(source_released_at))))'),
                      ('resource_import_holds','PRIMARY KEY (actor_user_id, operation_id)'),
                      ('resource_import_holds','CHECK ((byte_count > 0))'),
                      ('resource_import_holds','CHECK ((octet_length(sha256) = 32))'),
                      ('resource_import_holds','CHECK (((length(content_type) >= 1) AND (length(content_type) <= 127)))'),
                      ('resource_import_source_closures','PRIMARY KEY (actor_user_id, operation_id)'),
                      ('resource_import_source_closures','CHECK (isfinite(closed_at))')
                    ) expected(table_name,definition)
                    WHERE NOT EXISTS (SELECT 1 FROM pg_constraint c
                      WHERE c.conrelid=to_regclass('{{schema}}.' || expected.table_name)
                      AND c.convalidated AND NOT c.condeferrable AND replace(pg_get_constraintdef(c.oid),'{{schema}}.','im.')=expected.definition)
                ) AND EXISTS (
                    SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgrelid=to_regclass('{{schema}}.resource_group_avatar_operations')
                      AND t.tgname='resource_group_avatar_operations_immutable' AND t.tgenabled='O'
                      AND NOT t.tgisinternal AND t.tgtype=27 AND t.tgqual IS NULL
                      AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}')
                      AND p.proname='reject_immutable_row_mutation'
                      AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='d7a6f3c16b0dd6796d614d00d3141b1cd262d384420b8e8782063fefa7abdd41'
                )
                AND (SELECT count(*)=3 FROM pg_index
                    WHERE indrelid=to_regclass('{{schema}}.resource_storage_migrations') AND indisvalid AND indisready
                      AND replace(pg_get_indexdef(indexrelid),'{{schema}}.','im.') IN (
                        'CREATE UNIQUE INDEX resource_storage_migrations_active_media_idx ON im.resource_storage_migrations USING btree (media_id) WHERE (state = ANY (ARRAY[''pending''::text, ''copying''::text]))',
                        'CREATE INDEX resource_storage_migrations_recovery_idx ON im.resource_storage_migrations USING btree (updated_at, operation_id) WHERE (state = ANY (ARRAY[''pending''::text, ''copying''::text]))',
                        'CREATE INDEX resource_storage_migrations_retained_idx ON im.resource_storage_migrations USING btree (media_id) WHERE (source_released_at IS NULL)'))
                AND EXISTS (SELECT 1 FROM pg_index
                    WHERE indrelid=to_regclass('{{schema}}.resource_upload_sessions') AND indisvalid AND indisready
                      AND replace(pg_get_indexdef(indexrelid),'{{schema}}.','im.') =
                        'CREATE INDEX resource_upload_sessions_staging_cleanup_idx ON im.resource_upload_sessions USING btree (staging_cleanup_retry_at, session_id) WHERE staging_cleanup_pending')
                AND EXISTS (SELECT 1 FROM pg_index
                    WHERE indrelid=to_regclass('{{schema}}.resource_imports') AND indisvalid AND indisready
                      AND replace(pg_get_indexdef(indexrelid),'{{schema}}.','im.') =
                        'CREATE INDEX resource_imports_pending_idx ON im.resource_imports USING btree (updated_at, operation_id) WHERE ((state = ANY (ARRAY[''pending''::text, ''copying''::text, ''processing''::text])) OR (source_released_at IS NULL))')
                AND EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgrelid=to_regclass('{{schema}}.resource_import_source_closures')
                      AND t.tgname='resource_import_source_closures_immutable' AND t.tgenabled='O'
                      AND NOT t.tgisinternal AND t.tgtype=27 AND t.tgqual IS NULL
                      AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}')
                      AND p.proname='reject_immutable_row_mutation'
                      AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='d7a6f3c16b0dd6796d614d00d3141b1cd262d384420b8e8782063fefa7abdd41')
                AS ok
                """#
        ),
        .init(
            tag: "message_media_references[directory-contract]",
            sqlTemplate: #"""
                SELECT EXISTS (
                    SELECT 1 FROM pg_index
                    WHERE indrelid=to_regclass('{{schema}}.message_media_references') AND indisvalid AND indisready
                      AND replace(pg_get_indexdef(indexrelid),'{{schema}}.','im.') =
                        'CREATE INDEX message_media_references_room_directory_idx ON im.message_media_references USING btree (room_id, room_sequence DESC, ordinal DESC, media_id DESC) WHERE (revoked_at IS NULL)'
                )
                AND EXISTS (
                    SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgrelid=to_regclass('{{schema}}.message_media_references') AND t.tgname='message_media_references_room_position'
                      AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=23 AND t.tgqual IS NULL
                      AND (SELECT array_agg(a.attname::text ORDER BY k.ordinal)
                           FROM unnest(t.tgattr::smallint[]) WITH ORDINALITY k(attnum,ordinal)
                           JOIN pg_attribute a ON a.attrelid=t.tgrelid AND a.attnum=k.attnum)
                          = ARRAY['message_id','room_id','room_sequence']
                      AND p.pronamespace=to_regnamespace('{{schema}}') AND p.proname='bind_message_media_room_position'
                      AND p.pronargs=0 AND p.prorettype='trigger'::regtype AND p.provolatile='v' AND NOT p.prosecdef
                      AND p.proconfig=ARRAY['search_path=pg_catalog, {{schema}}']
                      AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='526dccb14e2302ebade599a7fd8baa3b8e7afe2e1d4fcf96a1363935175a8120'
                )
                AS ok
                """#
        ),
        .init(
            tag: "resource_group_avatar_closures[terminal-contract]",
            sqlTemplate: #"""
                SELECT current_setting('transaction_isolation') = 'read committed'
                AND NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.resource_group_avatar_closures') AND contype='f')
                AND NOT EXISTS(
                    SELECT 1 FROM (VALUES
                        ('resource_group_avatar_operations','resource_group_avatar_operations_close_fence'),
                        ('resource_group_avatar_closures','resource_group_avatar_closures_commit_fence')
                    ) expected(table_name,trigger_name)
                    WHERE NOT EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                        WHERE t.tgrelid=to_regclass('{{schema}}.' || expected.table_name) AND t.tgname=expected.trigger_name
                          AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=7 AND t.tgqual IS NULL
                          AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}')
                          AND p.proname='fence_group_avatar_terminal_result' AND p.provolatile='v'
                          AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='9ab4abcb633b9cf6db55d72a4ac200db0d59dce6488c9cf411dc36760db991d5')
                ) AND EXISTS(
                    SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgrelid=to_regclass('{{schema}}.resource_group_avatar_closures')
                      AND t.tgname='resource_group_avatar_closures_immutable' AND t.tgenabled='O'
                      AND NOT t.tgisinternal AND t.tgtype=27 AND t.tgqual IS NULL
                      AND p.pronamespace=(SELECT oid FROM pg_namespace WHERE nspname='{{schema}}')
                      AND p.proname='reject_immutable_row_mutation'
                      AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'),'UTF8')),'hex')='d7a6f3c16b0dd6796d614d00d3141b1cd262d384420b8e8782063fefa7abdd41'
                ) AS ok
                """#
        ),
        .init(
            tag: "message_send_completions[query-recovery]",
            sqlTemplate: #"""
                SELECT current_setting('transaction_isolation') = 'read committed'
                AND NOT EXISTS (
                    SELECT 1 FROM pg_trigger t
                    WHERE t.tgrelid = to_regclass('{{schema}}.message_send_completions')
                      AND t.tgname = 'message_send_completion_close_fence'
                ) AS ok
                """#
        ),
        .init(
            tag: "control_housekeeping_cursor[rotation]",
            sqlTemplate: #"""
                SELECT (SELECT count(*) = 2 FROM information_schema.columns
                    WHERE table_schema = '{{schema}}' AND table_name = 'control_housekeeping_cursor'
                      AND is_nullable = 'NO' AND ((column_name = 'singleton' AND udt_name = 'bool')
                        OR (column_name = 'rotation' AND udt_name = 'int8')))
                  AND (SELECT count(*) = 3 FROM pg_constraint
                    WHERE conrelid = to_regclass('{{schema}}.control_housekeeping_cursor') AND convalidated AND NOT condeferrable
                      AND pg_get_constraintdef(oid) IN ('PRIMARY KEY (singleton)', 'CHECK (singleton)', 'CHECK ((rotation >= 0))'))
                  AND (SELECT count(*) = 1 AND bool_and(singleton AND rotation >= 0 AND rotation < {{housekeeping_rotation_period}})
                    FROM {{schema}}.control_housekeeping_cursor) AS ok
                """#
        ),
        .init(
            tag: "user_state_event_outbox[source-room]",
            sqlTemplate: #"""
                SELECT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = '{{schema}}'
                    AND table_name = 'user_state_event_outbox' AND column_name = 'source_room_id'
                    AND udt_name = 'uuid' AND is_nullable = 'YES')
                AND EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = to_regclass('{{schema}}.user_state_event_outbox')
                    AND conname = 'user_state_event_outbox_room_binding' AND convalidated)
                AND to_regclass('{{schema}}.user_state_event_outbox_source_room_idx') IS NOT NULL
                AND to_regclass('{{schema}}.user_state_event_outbox_user_head_idx') IS NOT NULL AS ok
                """#
        ),
        .init(
            tag: "device_room_progress[device-cursor]",
            sqlTemplate: #"""
                SELECT (SELECT count(*) = 4 FROM pg_attribute
                    WHERE attrelid = to_regclass('{{schema}}.device_room_progress')
                      AND attnum > 0 AND NOT attisdropped AND attnotnull
                      AND ((attname IN ('user_id','device_id','room_id') AND atttypid = 'uuid'::regtype)
                        OR (attname = 'applied_through' AND atttypid = 'bigint'::regtype)))
                AND EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid = to_regclass('{{schema}}.device_room_progress')
                    AND contype = 'p' AND pg_get_constraintdef(oid) = 'PRIMARY KEY (user_id, device_id, room_id)')
                AND EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid = to_regclass('{{schema}}.device_room_progress')
                    AND contype = 'c' AND pg_get_constraintdef(oid) = 'CHECK ((applied_through >= 0))') AS ok
                """#
        ),
        .init(
            tag: "schema_contract[im-current-102]",
            sqlTemplate: #"""
                SELECT
                    COALESCE((
                        SELECT column_default = '''im-current-102''::text'
                        FROM information_schema.columns
                        WHERE table_schema = '{{schema}}'
                          AND table_name = 'schema_contract'
                          AND column_name = 'schema_id'
                          AND is_nullable = 'NO'
                    ), FALSE)
                    AND EXISTS (
                        SELECT 1
                        FROM pg_constraint AS constraint_record
                        JOIN pg_class AS relation
                          ON relation.oid = constraint_record.conrelid
                        JOIN pg_namespace AS namespace
                          ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}'
                          AND relation.relname = 'schema_contract'
                          AND constraint_record.contype = 'c'
                          AND pg_get_constraintdef(constraint_record.oid)
                              LIKE '%im-current-102%'
                    ) AND EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}' AND table_name = 'auth_devices'
                          AND column_name = 'session_expires_at' AND udt_name = 'timestamptz' AND is_nullable = 'NO'
                    ) AND (
                        SELECT count(*) = 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}'
                          AND table_name = 'user_read_receipt_preferences'
                          AND column_name = 'preference_revision' AND udt_name = 'int8' AND is_nullable = 'NO'
                    ) AND EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}' AND table_name = 'user_state_event_receipts'
                          AND column_name = 'projection_payload' AND udt_name = 'bytea' AND is_nullable = 'YES'
                    ) AND EXISTS (
                        SELECT 1 FROM pg_constraint
                        WHERE conrelid = to_regclass('{{schema}}.user_state_event_receipts')
                          AND conname = 'user_state_event_receipts_projection_payload_check' AND convalidated
                          AND pg_get_constraintdef(oid) = 'CHECK (((projection_payload IS NULL) OR (octet_length(projection_payload) > 0)))'
                    ) AND EXISTS (
                        SELECT 1 FROM pg_constraint
                        WHERE conrelid = to_regclass('{{schema}}.user_state_event_receipts')
                          AND conname = 'user_state_event_receipts_projection_required_check' AND convalidated
                          AND pg_get_constraintdef(oid) = 'CHECK (((projection_payload IS NOT NULL) OR (projection_kind = ''room_head''::text)))'
                    ) AND EXISTS (
                        SELECT 1 FROM pg_constraint
                        WHERE conrelid = to_regclass('{{schema}}.auth_devices')
                          AND conname = 'auth_devices_session_expiry_finite' AND convalidated
                          AND pg_get_constraintdef(oid) = 'CHECK (isfinite(session_expires_at))'
                    ) AS ok
                """#
        ),
        .init(
            tag: "account_password_credentials[lifecycle]",
            sqlTemplate: #"""
                SELECT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = '{{schema}}' AND table_name = 'account_password_credentials'
                      AND column_name = 'credential_revision' AND udt_name = 'int8' AND is_nullable = 'NO')
                  AND EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = '{{schema}}' AND table_name = 'account_password_credentials'
                      AND column_name = 'recovery_code_hmac' AND udt_name = 'text' AND is_nullable = 'YES') AS ok
                """#
        ),
        .init(
            tag: "rooms[activity-contract]",
            sqlTemplate: #"""
                SELECT
                    EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}' AND table_name = 'rooms'
                          AND column_name = 'last_event_at' AND udt_name = 'timestamptz'
                          AND is_nullable = 'NO'
                    )
                    AND NOT EXISTS (
                        SELECT 1 FROM pg_class AS index_record
                        JOIN pg_namespace AS namespace ON namespace.oid = index_record.relnamespace
                        WHERE namespace.nspname = '{{schema}}'
                          AND index_record.relname = 'rooms_last_event_at_idx'
                          AND index_record.relkind = 'i'
                    )
                    AND EXISTS (
                        SELECT 1 FROM pg_trigger AS trigger_record
                        JOIN pg_class AS relation ON relation.oid = trigger_record.tgrelid
                        JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}'
                          AND relation.relname = 'rooms'
                          AND trigger_record.tgname = 'rooms_touch_last_event_at'
                          AND trigger_record.tgenabled = 'O' AND trigger_record.tgtype = 23
                          AND NOT trigger_record.tgisinternal
                    )
                    AND EXISTS (
                        SELECT 1 FROM pg_index AS definition
                        JOIN pg_class AS index_record ON index_record.oid = definition.indexrelid
                        JOIN pg_class AS relation ON relation.oid = definition.indrelid
                        JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}' AND relation.relname = 'messages'
                          AND index_record.relname = 'messages_latest_visible_idx'
                          AND definition.indisunique AND definition.indisvalid AND definition.indisready
                          AND definition.indnkeyatts=3 AND definition.indnatts=3
                          AND pg_get_indexdef(definition.indexrelid,1,true)='((room_sequence / 64 % 4::bigint)::smallint)'
                          AND pg_get_indexdef(definition.indexrelid,2,true)='room_id'
                          AND pg_get_indexdef(definition.indexrelid,3,true)='room_sequence' AND (definition.indoption[2] & 1)=1
                          AND pg_get_expr(definition.indpred,definition.indrelid)='(withdrawn_at IS NULL)'
                    )
                    AND EXISTS (
                        SELECT 1 FROM pg_index AS definition
                        JOIN pg_class AS index_record ON index_record.oid = definition.indexrelid
                        JOIN pg_class AS relation ON relation.oid = definition.indrelid
                        JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}' AND relation.relname = 'messages'
                          AND index_record.relname = 'messages_room_log_candidates_idx'
                          AND definition.indisunique AND definition.indisvalid AND definition.indisready
                          AND definition.indnkeyatts=3 AND definition.indnatts=3
                          AND pg_get_indexdef(definition.indexrelid,1,true)='((room_sequence / 64 % 4::bigint)::smallint)'
                          AND pg_get_indexdef(definition.indexrelid,2,true)='room_id'
                          AND pg_get_indexdef(definition.indexrelid,3,true)='room_sequence'
                          AND pg_get_expr(definition.indpred,definition.indrelid)='(accepted_event_storage = ''message_row''::text)'
                    )
                    AND EXISTS (
                        SELECT 1 FROM pg_index AS definition
                        JOIN pg_class AS index_record ON index_record.oid = definition.indexrelid
                        JOIN pg_class AS relation ON relation.oid = definition.indrelid
                        JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}' AND relation.relname = 'messages'
                          AND index_record.relname = 'messages_visible_membership_idx'
                          AND EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = relation.oid AND a.attname = 'is_direct_message_row' AND a.attnotnull AND NOT a.attisdropped)
                          AND definition.indisvalid AND definition.indisready
                          AND pg_get_indexdef(definition.indexrelid) LIKE '%USING btree (room_id, accepted_membership_revision, room_sequence DESC) WHERE ((accepted_event_storage = ''message_row''::text) AND (withdrawn_at IS NULL) AND (NOT is_direct_message_row))'
                    )
                    AND EXISTS (
                        SELECT 1 FROM pg_index AS definition
                        JOIN pg_class AS index_record ON index_record.oid = definition.indexrelid
                        JOIN pg_class AS relation ON relation.oid = definition.indrelid
                        JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}' AND relation.relname = 'room_events'
                          AND index_record.relname = 'room_events_accepted_membership_idx'
                          AND definition.indisvalid AND definition.indisready
                          AND pg_get_indexdef(definition.indexrelid) LIKE '%USING btree (room_id, committed_membership_revision, room_sequence DESC) WHERE (event_type = ''message.accepted''::text)'
                    )
                    AND EXISTS (
                        SELECT 1 FROM pg_index AS definition
                        JOIN pg_class AS index_record ON index_record.oid=definition.indexrelid
                        JOIN pg_namespace AS namespace ON namespace.oid=index_record.relnamespace
                        WHERE namespace.nspname = '{{schema}}'
                          AND index_record.relname='messages_room_sender_sequence_idx'
                          AND definition.indrelid=to_regclass('{{schema}}' || '.messages')
                          AND definition.indisvalid AND definition.indisready AND definition.indpred IS NULL
                          AND definition.indnkeyatts=4 AND definition.indnatts=4
                          AND pg_get_indexdef(definition.indexrelid,1,true)='((room_sequence / 64 % 4::bigint)::smallint)'
                          AND pg_get_indexdef(definition.indexrelid,2,true)='room_id'
                          AND pg_get_indexdef(definition.indexrelid,3,true)='sender_user_id'
                          AND pg_get_indexdef(definition.indexrelid,4,true)='room_sequence' AND (definition.indoption[3] & 1)=1
                          AND to_regprocedure('{{schema}}' || '.latest_sender_room_sequence(uuid,uuid)') IS NOT NULL
                          AND to_regprocedure('{{schema}}' || '.room_log_message_page(uuid,bigint,bigint)') IS NOT NULL
                    )
                    -- 公共内容统一从房间日志恢复，当前结构不再提供旧投递选择列。
                    AND NOT EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}' AND table_name IN ('rooms', 'message_send_completions')
                          AND column_name = 'delivery_authority'
                    )
                    AND NOT EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}'
                          AND table_name = 'room_admission'
                          AND column_name NOT IN ('room_id', 'eligible_member_count')
                    )
                    AND (
                        SELECT count(*) = 2
                        FROM information_schema.columns
                        WHERE table_schema = '{{schema}}'
                          AND table_name = 'room_admission'
                          AND (column_name, udt_name, is_nullable) IN (
                              ('room_id', 'uuid', 'NO'),
                              ('eligible_member_count', 'int8', 'NO')
                          )
                    )
                    -- 保留裁剪的下界也必须存在：缺了它，客户端无法判断历史是否被裁剪过，
                    -- 也就无法避免"静默少几条"。
                    AND EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}' AND table_name = 'rooms'
                          AND column_name = 'log_trimmed_through_room_sequence' AND udt_name = 'int8'
                          AND is_nullable = 'NO'
                    ) AS ok
                """#
        ),
        .init(
            tag: "device_registration_cancellations[proof-bound]",
            sqlTemplate: #"""
                SELECT ((SELECT count(*) = 9 AND bool_and(is_nullable = CASE WHEN column_name IN ('user_id','session_created_at','session_expires_at','cancelled_at') THEN 'YES' ELSE 'NO' END)
                 FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'device_registration_cancellations'
                 AND (column_name, udt_name) IN (('request_digest','text'),('device_id','uuid'),('operation_id','uuid'),('issue_before','timestamptz'),('created_at','timestamptz'),('cancelled_at','timestamptz'),('user_id','uuid'),('session_created_at','timestamptz'),('session_expires_at','timestamptz')))
                 AND (SELECT count(*) = 5 FROM pg_constraint WHERE conrelid=to_regclass('{{schema}}.device_registration_cancellations')
                 AND convalidated AND NOT condeferrable AND (conname,pg_get_constraintdef(oid)) IN (
                ('device_registration_cancellations_pkey','PRIMARY KEY (request_digest)'),
                ('registration_cancellation_binding','CHECK ((((user_id IS NULL) AND (session_created_at IS NULL) AND (session_expires_at IS NULL) AND (cancelled_at IS NOT NULL)) OR ((user_id IS NOT NULL) AND (session_created_at IS NOT NULL) AND (session_expires_at IS NOT NULL) AND isfinite(session_created_at) AND isfinite(session_expires_at) AND (session_expires_at > session_created_at))))'),
                ('registration_cancellation_device','FOREIGN KEY (user_id, device_id) REFERENCES {{schema}}.auth_devices(user_id, device_id) ON DELETE RESTRICT'),
                ('registration_cancellation_digest','CHECK ((request_digest ~ ''^[0-9a-f]{64}$''::text))'),
                ('registration_cancellation_times','CHECK ((isfinite(created_at) AND isfinite(issue_before) AND (issue_before > created_at) AND (issue_before <= (created_at + ''1 day''::interval)) AND ((cancelled_at IS NULL) OR isfinite(cancelled_at))))')))
                 AND EXISTS (SELECT 1 FROM pg_index WHERE indrelid=to_regclass('{{schema}}.device_registration_cancellations')
                 AND indisvalid AND indisready AND indisunique AND indnkeyatts=1
                 AND pg_get_indexdef(indexrelid,1,false)='device_id' AND pg_get_expr(indpred,indrelid)='(user_id IS NOT NULL)')) AS ok
                """#
        ),
        .init(
            tag: "device_credential_operations[revocation-result]",
            sqlTemplate: #"""
                SELECT ((
                    SELECT count(*) = 2 AND bool_and(is_nullable = 'NO') FROM information_schema.columns
                    WHERE table_schema = '{{schema}}' AND table_name = 'device_credential_operations'
                      AND (column_name, udt_name) IN (('encrypted_revocation_credential','text'), ('revocation_credential_expires_at','timestamptz'))
                ) AND EXISTS (
                    SELECT 1 FROM pg_constraint WHERE conrelid = to_regclass('{{schema}}.device_credential_operations')
                      AND conname = 'device_credential_operations_revocation_result_check' AND convalidated
                      AND pg_get_constraintdef(oid) = 'CHECK (((encrypted_revocation_credential <> ''''::text) AND isfinite(revocation_credential_expires_at)))'
                )
                ) AS ok
                """#
        ),
        .init(
            tag: "device_revocation_capabilities[session-bound]",
            sqlTemplate: #"""
                SELECT ((
                SELECT count(*) = 6 AND bool_and(is_nullable = 'NO')
                FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'device_revocation_capabilities'
                AND (column_name, udt_name) IN (('device_id','uuid'), ('user_id','uuid'), ('credential_digest','text'),
                ('session_created_at','timestamptz'), ('session_expires_at','timestamptz'), ('expires_at','timestamptz')))
                AND (SELECT count(*) = 5 FROM pg_constraint WHERE conrelid = to_regclass('{{schema}}.device_revocation_capabilities')
                AND convalidated AND NOT condeferrable AND (conname, pg_get_constraintdef(oid)) IN (
                ('device_revocation_capabilities_pkey','PRIMARY KEY (device_id)'),
                ('device_revocation_capabilities_credential_digest_key','UNIQUE (credential_digest)'),
                ('device_revocation_capability_device','FOREIGN KEY (user_id, device_id) REFERENCES {{schema}}.auth_devices(user_id, device_id) ON DELETE CASCADE'),
                ('device_revocation_capability_digest','CHECK ((credential_digest ~ ''^[0-9a-f]{64}$''::text))'),
                ('device_revocation_capability_expiry','CHECK ((isfinite(session_created_at) AND isfinite(session_expires_at) AND isfinite(expires_at) AND (session_expires_at > session_created_at) AND (expires_at = (session_expires_at + ''00:10:00''::interval))))')))
                ) AS ok
                """#
        ),
        .init(
            tag: "group_invite_creation_recovery[claim-state]",
            sqlTemplate: #"""
                SELECT ((
                 SELECT count(*) = 10 AND bool_and(is_nullable = CASE WHEN column_name IN ('claim_token','lease_expires_at','last_error_code','completed_at') THEN 'YES' ELSE 'NO' END)
                 FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'group_invite_creation_recovery'
                 AND (column_name, udt_name) IN (('actor_user_id','uuid'), ('operation_id','uuid'), ('state','text'), ('attempt_count','int8'), ('next_attempt_at','timestamptz'), ('claim_token','uuid'), ('lease_expires_at','timestamptz'), ('last_error_code','text'), ('updated_at','timestamptz'), ('completed_at','timestamptz'))
                ) AND EXISTS (
                 SELECT 1 FROM pg_constraint c JOIN pg_index i ON i.indexrelid = c.conindid
                 WHERE c.conrelid = to_regclass('{{schema}}.group_invite_creation_recovery') AND c.contype = 'p'
                 AND c.convalidated AND NOT c.condeferrable AND i.indisvalid AND i.indisready AND i.indisunique
                 AND pg_get_constraintdef(c.oid) = 'PRIMARY KEY (actor_user_id, operation_id)'
                ) AND EXISTS (
                 SELECT 1 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.group_invite_creation_recovery')
                 AND c.contype = 'f' AND c.convalidated AND NOT c.condeferrable
                 AND c.confrelid = to_regclass('{{schema}}.group_invite_directory') AND c.confdeltype = 'r'
                 AND cardinality(c.conkey) = 2 AND cardinality(c.confkey) = 2
                 AND c.conkey[1] = (SELECT attnum FROM pg_attribute WHERE attrelid = c.conrelid AND attname = 'actor_user_id')
                 AND c.conkey[2] = (SELECT attnum FROM pg_attribute WHERE attrelid = c.conrelid AND attname = 'operation_id')
                 AND c.confkey[1] = (SELECT attnum FROM pg_attribute WHERE attrelid = c.confrelid AND attname = 'actor_user_id')
                 AND c.confkey[2] = (SELECT attnum FROM pg_attribute WHERE attrelid = c.confrelid AND attname = 'operation_id')
                ) AND (
                 SELECT count(*) = 7 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.group_invite_creation_recovery')
                 AND c.contype = 'c' AND c.convalidated AND (c.conname, pg_get_constraintdef(c.oid)) IN (
                 ('group_invite_creation_recovery_state_check','CHECK ((state = ANY (ARRAY[''pending''::text, ''claimed''::text, ''completed''::text, ''paused''::text])))'),
                 ('group_invite_creation_recovery_attempt_check','CHECK (((attempt_count >= 0) AND (attempt_count <= 1000)))'),
                 ('group_invite_creation_recovery_claim_check','CHECK (((state = ''claimed''::text) = (claim_token IS NOT NULL)))'),
                 ('group_invite_creation_recovery_lease_check','CHECK (((state = ''claimed''::text) = (lease_expires_at IS NOT NULL)))'),
                 ('group_invite_creation_recovery_completed_check','CHECK (((state = ''completed''::text) = (completed_at IS NOT NULL)))'),
                 ('group_invite_creation_recovery_paused_check','CHECK (((state <> ''paused''::text) OR (last_error_code IS NOT NULL)))'),
                 ('group_invite_creation_recovery_error_check','CHECK ((last_error_code = ANY (ARRAY[''dependency_unavailable''::text, ''owner_changed''::text, ''rate_limited''::text, ''permission_denied''::text, ''creation_expired''::text, ''conflicting_evidence''::text])))'))
                ) AND (
                 SELECT count(*) = 2 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam
                 WHERE i.indrelid = to_regclass('{{schema}}.group_invite_creation_recovery') AND i.indisvalid AND i.indisready AND i.indnkeyatts = 3 AND a.amname = 'btree'
                 AND pg_get_indexdef(i.indexrelid, 2, false) = 'actor_user_id' AND pg_get_indexdef(i.indexrelid, 3, false) = 'operation_id'
                 AND ((c.relname = 'group_invite_creation_recovery_pending_idx' AND pg_get_indexdef(i.indexrelid, 1, false) = 'next_attempt_at' AND pg_get_expr(i.indpred, i.indrelid) = '(state = ''pending''::text)')
                 OR (c.relname = 'group_invite_creation_recovery_lease_idx' AND pg_get_indexdef(i.indexrelid, 1, false) = 'lease_expires_at' AND pg_get_expr(i.indpred, i.indrelid) = '(state = ''claimed''::text)'))
                )) AS ok
                """#
        ),
        .init(
            tag: "group_invite_links[control-identity]",
            sqlTemplate: #"""
                SELECT NOT EXISTS (
                 SELECT 1 FROM pg_constraint c
                 WHERE c.conrelid IN (to_regclass('{{schema}}.group_invite_links'), to_regclass('{{schema}}.group_join_requests'))
                 AND c.contype = 'f' AND c.confrelid IN (to_regclass('{{schema}}.public_user_profiles'), to_regclass('{{schema}}.account_disables'))
                ) AS ok
                """#
        ),
        .init(
            tag: "group_invite_directory[intent-binding]",
            sqlTemplate: #"""
                SELECT ((
                 SELECT count(*) = 11 AND bool_and(is_nullable = CASE WHEN column_name = 'ready_at' THEN 'YES' ELSE 'NO' END)
                 FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'group_invite_directory'
                 AND (column_name, udt_name) IN (('actor_user_id','uuid'), ('operation_id','uuid'), ('invite_id','uuid'), ('room_id','uuid'), ('token_digest','bytea'), ('requested_lifetime_seconds','int8'), ('maximum_approved_uses','int8'), ('created_at','timestamptz'), ('expires_at','timestamptz'), ('state','text'), ('ready_at','timestamptz'))
                ) AND (
                 SELECT count(*) = 3 FROM pg_constraint c JOIN pg_index i ON i.indexrelid = c.conindid
                 WHERE c.conrelid = to_regclass('{{schema}}.group_invite_directory') AND c.contype IN ('p','u')
                 AND c.convalidated AND NOT c.condeferrable AND i.indisvalid AND i.indisready AND i.indisunique
                 AND pg_get_constraintdef(c.oid) IN ('PRIMARY KEY (actor_user_id, operation_id)', 'UNIQUE (token_digest)', 'UNIQUE (invite_id)')
                ) AND (
                 SELECT count(*) = 6 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.group_invite_directory')
                 AND c.contype = 'c' AND c.convalidated AND (c.conname, pg_get_constraintdef(c.oid)) IN (
                 ('group_invite_directory_digest_check', 'CHECK ((octet_length(token_digest) = 32))'),
                 ('group_invite_directory_lifetime_check', 'CHECK ((requested_lifetime_seconds > 0))'),
                 ('group_invite_directory_uses_check', 'CHECK ((maximum_approved_uses > 0))'),
                 ('group_invite_directory_expiry_check', 'CHECK ((expires_at > created_at))'),
                 ('group_invite_directory_state_check', 'CHECK ((state = ANY (ARRAY[''prepared''::text, ''ready''::text])))'),
                 ('group_invite_directory_ready_check', 'CHECK (((state = ''ready''::text) = (ready_at IS NOT NULL)))'))
                ) AND NOT EXISTS (
                 SELECT 1 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.group_invite_directory') AND c.contype = 'f'
                ) AND EXISTS (
                 SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
                 JOIN pg_namespace n ON n.oid = p.pronamespace JOIN pg_language l ON l.oid = p.prolang
                 WHERE t.tgrelid = to_regclass('{{schema}}.group_invite_directory') AND t.tgname = 'group_invite_directory_immutable'
                 AND t.tgtype = 27 AND t.tgenabled = 'O' AND NOT t.tgisinternal
                 AND n.nspname = '{{schema}}' AND p.proname = 'reject_group_invite_directory_mutation'
                 AND l.lanname = 'plpgsql' AND NOT p.prosecdef AND p.prorettype = 'trigger'::regtype
                 AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}.','im.'), 'UTF8')), 'hex') = '78d6c9ce33c4fd0d518390cfdf76215068648c55f1510e32aab9a941ba43ea15'
                )) AS ok
                """#
        ),
        .init(
            tag: "group_join_requests[decision-operation]",
            sqlTemplate: #"""
                SELECT EXISTS (
                    SELECT 1 FROM pg_constraint c
                    JOIN pg_index i ON i.indexrelid = c.conindid
                    WHERE c.conrelid = to_regclass('{{schema}}.group_join_requests')
                      AND c.contype = 'u' AND c.convalidated AND NOT c.condeferrable
                      AND i.indisvalid AND i.indisready AND i.indisunique
                      AND pg_get_constraintdef(c.oid) = 'UNIQUE (decided_by_user_id, decision_operation_id)'
                ) AS ok
                """#
        ),
        .init(
            tag: "group_join_quota_intents[reservation-contract]",
            sqlTemplate: #"""
                SELECT ((SELECT count(*) = 19 FROM information_schema.columns
                 WHERE table_schema = '{{schema}}' AND table_name = 'group_join_quota_intents'
                 AND (column_name,udt_name,is_nullable,COALESCE(column_default,'')) IN (('applicant_user_id','uuid','NO',''),
                ('operation_id','uuid','NO',''),
                ('request_id','uuid','NO',''),
                ('room_id','uuid','NO',''),
                ('invite_id','uuid','NO',''),
                ('token_digest','bytea','NO',''),
                ('note','text','YES',''),
                ('maximum_pending_per_invite','int8','NO',''),
                ('generation','int8','NO',''),
                ('phase','text','NO',''),
                ('outcome','text','YES',''),
                ('target_request_id','uuid','YES',''),
                ('created_at','timestamptz','NO',''),
                ('attempt_created_at','timestamptz','NO',''),
                ('updated_at','timestamptz','NO',''),
                ('next_check_at','timestamptz','NO',''),
                ('lease_token','uuid','YES',''),
                ('lease_until','timestamptz','YES',''),
                ('attempt_count','int8','NO','0')))
                 AND (SELECT count(*) = 14 FROM pg_constraint WHERE conrelid = to_regclass('{{schema}}.group_join_quota_intents') AND convalidated AND NOT condeferrable
                 AND (conname,pg_get_constraintdef(oid)) IN (('group_join_quota_intents_attempt_count_check','CHECK ((attempt_count >= 0))'),
                ('group_join_quota_intents_attempt_created_at_check','CHECK (isfinite(attempt_created_at))'),
                ('group_join_quota_intents_created_at_check','CHECK (isfinite(created_at))'),
                ('group_join_quota_intents_generation_check','CHECK ((generation > 0))'),
                ('group_join_quota_intents_maximum_pending_per_invite_check','CHECK ((maximum_pending_per_invite > 0))'),
                ('group_join_quota_intents_next_check_at_check','CHECK (isfinite(next_check_at))'),
                ('group_join_quota_intents_note_check','CHECK (((note IS NULL) OR ((octet_length(note) >= 1) AND (octet_length(note) <= 500))))'),
                ('group_join_quota_intents_phase_check','CHECK ((phase = ANY (ARRAY[''held''::text, ''tracking''::text, ''denied''::text, ''terminal''::text])))'),
                ('group_join_quota_intents_pkey','PRIMARY KEY (applicant_user_id, operation_id)'),
                ('group_join_quota_intents_request_id_key','UNIQUE (request_id)'),
                ('group_join_quota_intents_token_digest_check','CHECK ((octet_length(token_digest) = 32))'),
                ('group_join_quota_intents_updated_at_check','CHECK (isfinite(updated_at))'),
                ('group_join_quota_lease_check','CHECK ((((lease_token IS NULL) AND (lease_until IS NULL)) OR ((lease_token IS NOT NULL) AND (lease_until IS NOT NULL) AND isfinite(lease_until) AND (phase = ANY (ARRAY[''held''::text, ''tracking''::text])))))'),
                ('group_join_quota_outcome_check','CHECK ((((phase = ''held''::text) AND (outcome IS NULL) AND (target_request_id IS NULL)) OR ((phase = ''tracking''::text) AND (outcome IS NOT NULL) AND (outcome = ''pending''::text) AND (target_request_id IS NOT NULL)) OR ((phase = ''denied''::text) AND (outcome IS NOT NULL) AND (outcome = ANY (ARRAY[''unavailable''::text, ''rate_limited''::text, ''permission_denied''::text])) AND (target_request_id IS NULL)) OR ((phase = ''terminal''::text) AND (outcome IS NOT NULL) AND (((outcome = ANY (ARRAY[''approved''::text, ''rejected''::text, ''cancelled''::text])) AND (target_request_id IS NOT NULL)) OR ((outcome = ''already_member''::text) AND (target_request_id IS NULL))))))')))
                 AND (SELECT count(*) = 5 FROM pg_index WHERE indrelid = to_regclass('{{schema}}.group_join_quota_intents') AND indisvalid AND indisready
                 AND pg_get_indexdef(indexrelid) IN ('CREATE UNIQUE INDEX group_join_quota_intents_pkey ON {{schema}}.group_join_quota_intents USING btree (applicant_user_id, operation_id)',
                'CREATE UNIQUE INDEX group_join_quota_intents_request_id_key ON {{schema}}.group_join_quota_intents USING btree (request_id)',
                'CREATE UNIQUE INDEX group_join_quota_active_invite_idx ON {{schema}}.group_join_quota_intents USING btree (applicant_user_id, invite_id) WHERE (phase = ANY (ARRAY[''held''::text, ''tracking''::text]))',
                'CREATE INDEX group_join_quota_recovery_idx ON {{schema}}.group_join_quota_intents USING btree (next_check_at, applicant_user_id, operation_id) WHERE (phase = ANY (ARRAY[''held''::text, ''tracking''::text]))',
                'CREATE INDEX group_join_quota_terminal_invite_idx ON {{schema}}.group_join_quota_intents USING btree (applicant_user_id, invite_id, created_at DESC) WHERE ((phase = ''terminal''::text) AND (outcome = ANY (ARRAY[''approved''::text, ''rejected''::text])))'))) AS ok
                """#
        ),
        .init(
            tag: "group_join_submission_receipts[admission-receipt]",
            sqlTemplate: #"""
                SELECT ((SELECT count(*) = 14 FROM information_schema.columns
                 WHERE table_schema = '{{schema}}' AND table_name = 'group_join_submission_receipts'
                 AND (column_name,udt_name,is_nullable,COALESCE(column_default,'')) IN (('applicant_user_id','uuid','NO',''),
                ('operation_id','uuid','NO',''),
                ('generation','int8','NO',''),
                ('request_id','uuid','NO',''),
                ('room_id','uuid','NO',''),
                ('invite_id','uuid','NO',''),
                ('token_digest','bytea','NO',''),
                ('note','text','YES',''),
                ('maximum_pending_per_invite','int8','NO',''),
                ('intent_created_at','timestamptz','NO',''),
                ('attempt_created_at','timestamptz','NO',''),
                ('disposition','text','NO',''),
                ('target_request_id','uuid','YES',''),
                ('recorded_at','timestamptz','NO','')))
                 AND (SELECT count(*) = 11 FROM pg_constraint WHERE conrelid = to_regclass('{{schema}}.group_join_submission_receipts') AND convalidated AND NOT condeferrable
                 AND (conname,pg_get_constraintdef(oid)) IN (('group_join_receipt_room_fkey','FOREIGN KEY (room_id) REFERENCES {{schema}}.rooms(room_id)'),
                ('group_join_receipt_target_fkey','FOREIGN KEY (target_request_id) REFERENCES {{schema}}.group_join_requests(request_id)'),
                ('group_join_submission_receipt_result_check','CHECK ((((disposition = ''request''::text) AND (target_request_id IS NOT NULL)) OR ((disposition = ANY (ARRAY[''already_member''::text, ''unavailable''::text, ''rate_limited''::text, ''permission_denied''::text])) AND (target_request_id IS NULL))))'),
                ('group_join_submission_receipts_attempt_created_at_check','CHECK (isfinite(attempt_created_at))'),
                ('group_join_submission_receipts_generation_check','CHECK ((generation > 0))'),
                ('group_join_submission_receipts_intent_created_at_check','CHECK (isfinite(intent_created_at))'),
                ('group_join_submission_receipts_maximum_pending_per_invite_check','CHECK ((maximum_pending_per_invite > 0))'),
                ('group_join_submission_receipts_note_check','CHECK (((note IS NULL) OR ((octet_length(note) >= 1) AND (octet_length(note) <= 500))))'),
                ('group_join_submission_receipts_pkey','PRIMARY KEY (applicant_user_id, operation_id, generation)'),
                ('group_join_submission_receipts_recorded_at_check','CHECK (isfinite(recorded_at))'),
                ('group_join_submission_receipts_token_digest_check','CHECK ((octet_length(token_digest) = 32))')))
                 AND (SELECT count(*) = 1 FROM pg_index WHERE indrelid = to_regclass('{{schema}}.group_join_submission_receipts') AND indisvalid AND indisready
                 AND pg_get_indexdef(indexrelid) IN ('CREATE UNIQUE INDEX group_join_submission_receipts_pkey ON {{schema}}.group_join_submission_receipts USING btree (applicant_user_id, operation_id, generation)'))) AS ok
                """#
        ),
        .init(
            tag: "group_join_quota_aliases[operation-binding]",
            sqlTemplate: #"""
                SELECT ((SELECT count(*) = 8 FROM information_schema.columns
                 WHERE table_schema = '{{schema}}' AND table_name = 'group_join_quota_aliases'
                 AND (column_name,udt_name,is_nullable,COALESCE(column_default,'')) IN (('applicant_user_id','uuid','NO',''),
                ('operation_id','uuid','NO',''),
                ('canonical_operation_id','uuid','NO',''),
                ('room_id','uuid','NO',''),
                ('invite_id','uuid','NO',''),
                ('token_digest','bytea','NO',''),
                ('note','text','YES',''),
                ('created_at','timestamptz','NO','')))
                 AND (SELECT count(*) = 6 FROM pg_constraint WHERE conrelid = to_regclass('{{schema}}.group_join_quota_aliases') AND convalidated AND NOT condeferrable
                 AND (conname,pg_get_constraintdef(oid)) IN (('group_join_quota_aliases_applicant_user_id_canonical_opera_fkey','FOREIGN KEY (applicant_user_id, canonical_operation_id) REFERENCES {{schema}}.group_join_quota_intents(applicant_user_id, operation_id)'),
                ('group_join_quota_aliases_check','CHECK ((operation_id <> canonical_operation_id))'),
                ('group_join_quota_aliases_created_at_check','CHECK (isfinite(created_at))'),
                ('group_join_quota_aliases_note_check','CHECK (((note IS NULL) OR ((octet_length(note) >= 1) AND (octet_length(note) <= 500))))'),
                ('group_join_quota_aliases_pkey','PRIMARY KEY (applicant_user_id, operation_id)'),
                ('group_join_quota_aliases_token_digest_check','CHECK ((octet_length(token_digest) = 32))')))
                 AND (SELECT count(*) = 1 FROM pg_index WHERE indrelid = to_regclass('{{schema}}.group_join_quota_aliases') AND indisvalid AND indisready
                 AND pg_get_indexdef(indexrelid) IN ('CREATE UNIQUE INDEX group_join_quota_aliases_pkey ON {{schema}}.group_join_quota_aliases USING btree (applicant_user_id, operation_id)'))) AS ok
                """#
        ),
        .init(
            tag: "group_join_requests[cancellation]",
            sqlTemplate: #"""
                SELECT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam
                 WHERE i.indrelid = to_regclass('{{schema}}.group_join_requests')
                 AND i.indexrelid = to_regclass('{{schema}}.group_join_requests_applicant_history_idx')
                 AND i.indisvalid AND i.indisready AND i.indnkeyatts = 5 AND a.amname = 'btree' AND i.indpred IS NULL
                 AND pg_get_indexdef(i.indexrelid, 1, false) = 'invite_id'
                 AND pg_get_indexdef(i.indexrelid, 2, false) = 'applicant_user_id'
                 AND pg_get_indexdef(i.indexrelid, 3, false) = '((state <> ''cancelled''::text))'
                 AND pg_get_indexdef(i.indexrelid, 4, false) = 'created_at'
                 AND pg_get_indexdef(i.indexrelid, 5, false) = 'request_id'
                 AND i.indoption::text = '0 0 3 3 3') AND ((SELECT count(*) = 2 FROM pg_constraint
                 WHERE conrelid = to_regclass('{{schema}}.group_join_requests') AND convalidated AND NOT condeferrable
                 AND (conname, pg_get_constraintdef(oid)) IN (('group_join_requests_decision_check', 'CHECK ((((state = ''cancelled''::text) AND (decision_operation_id IS NULL) AND (decided_by_user_id = applicant_user_id) AND (decided_by_user_id IS NOT NULL) AND (approval_membership_revision IS NULL) AND (decided_at IS NOT NULL)) OR ((state = ''pending''::text) AND (decision_operation_id IS NULL) AND (decided_by_user_id IS NULL) AND (approval_membership_revision IS NULL) AND (decided_at IS NULL)) OR ((state = ''approved''::text) AND (decision_operation_id IS NOT NULL) AND (decided_by_user_id IS NOT NULL) AND (approval_membership_revision IS NOT NULL) AND (decided_at IS NOT NULL)) OR ((state = ''rejected''::text) AND (decision_operation_id IS NOT NULL) AND (decided_by_user_id IS NOT NULL) AND (approval_membership_revision IS NULL) AND (decided_at IS NOT NULL))))'),
                ('group_join_requests_state_check', 'CHECK ((state = ANY (ARRAY[''pending''::text, ''approved''::text, ''rejected''::text, ''cancelled''::text])))')))
                 AND EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam
                 WHERE i.indrelid = to_regclass('{{schema}}.group_join_requests')
                 AND i.indexrelid = to_regclass('{{schema}}.group_join_requests_invite_id_applicant_user_id_key')
                 AND i.indisvalid AND i.indisready AND i.indisunique AND i.indnkeyatts = 2 AND a.amname = 'btree'
                 AND pg_get_indexdef(i.indexrelid, 1, false) = 'invite_id'
                 AND pg_get_indexdef(i.indexrelid, 2, false) = 'applicant_user_id'
                 AND pg_get_expr(i.indpred, i.indrelid) = '(state <> ''cancelled''::text)')) AS ok
                """#
        ),
        .init(
            tag: "push_device_intents[versioned-intent]",
            sqlTemplate: #"""
                SELECT ((
                 SELECT count(*) = 6 AND count(*) FILTER (WHERE is_nullable = 'NO') = 5
                 AND count(*) FILTER (WHERE column_name = 'intent_digest' AND is_nullable = 'YES') = 1
                 FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'push_device_intents'
                 AND (column_name, udt_name) IN (('device_id','uuid'), ('session_epoch','int8'), ('session_claim_id','uuid'), ('intent_revision','int8'), ('intent_digest','bytea'), ('updated_at','timestamptz'))
                ) AND EXISTS (
                 SELECT 1 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.push_device_intents')
                 AND c.contype = 'p' AND pg_get_constraintdef(c.oid) = 'PRIMARY KEY (device_id)'
                ) AND (
                 SELECT count(*) = 3 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.push_device_intents')
                 AND c.contype = 'c' AND c.convalidated AND (c.conname, pg_get_constraintdef(c.oid)) IN (
                 ('push_device_intents_session_epoch_check', 'CHECK ((session_epoch > 0))'),
                 ('push_device_intents_intent_revision_check', 'CHECK ((intent_revision >= 0))'),
                 ('push_device_intents_digest_check', 'CHECK ((((intent_revision = 0) AND (intent_digest IS NULL)) OR ((intent_revision > 0) AND (intent_digest IS NOT NULL) AND (octet_length(intent_digest) = 32))))'))
                ) AND EXISTS (
                 SELECT 1 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.push_device_intents')
                 AND c.contype = 'f' AND c.convalidated AND c.confrelid = to_regclass('{{schema}}.auth_devices')
                 AND c.confdeltype = 'r' AND cardinality(c.conkey) = 1 AND cardinality(c.confkey) = 1
                 AND c.conkey[1] = (SELECT attnum FROM pg_attribute WHERE attrelid = c.conrelid AND attname = 'device_id')
                 AND c.confkey[1] = (SELECT attnum FROM pg_attribute WHERE attrelid = c.confrelid AND attname = 'device_id')
                )) AS ok
                """#
        ),
        .init(
            tag: "group_role_policies[current-policy]",
            sqlTemplate: #"""
                SELECT ((
                 SELECT count(*) = 2 AND count(*) FILTER (WHERE is_nullable = 'NO') = 2
                 FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'group_role_policies'
                 AND (column_name, udt_name) IN (('room_id','uuid'), ('role','text'))
                ) AND EXISTS (
                 SELECT 1 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.group_role_policies')
                 AND c.contype = 'p' AND pg_get_constraintdef(c.oid) = 'PRIMARY KEY (room_id, role)'
                ) AND EXISTS (
                 SELECT 1 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.group_role_policies')
                 AND c.conname = 'group_role_policies_role_check' AND c.convalidated AND c.contype = 'c'
                 AND pg_get_constraintdef(c.oid) = 'CHECK ((role = ANY (ARRAY[''admin''::text, ''member''::text])))'
                ) AND EXISTS (
                 SELECT 1 FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}.group_role_policies')
                 AND c.contype = 'f' AND c.convalidated AND c.confrelid = to_regclass('{{schema}}.rooms')
                 AND c.confdeltype = 'r' AND cardinality(c.conkey) = 1
                 AND c.conkey[1] = (SELECT attnum FROM pg_attribute WHERE attrelid = c.conrelid AND attname = 'room_id')
                )) AS ok
                """#
        ),
        .init(
            tag: "forward_work_replay_audit[replay-contract]",
            sqlTemplate: #"""
                SELECT ((
                SELECT count(*) = 9 AND count(*) FILTER (WHERE is_nullable = 'NO') = 8
                FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'forward_work_replay_audit'
                AND (column_name, udt_name) IN (('operation_id','uuid'), ('operator_principal','text'), ('shard_id','text'),
                ('target_kind','text'), ('export_id','uuid'), ('ordinal','int4'), ('reason_code','text'), ('requested_at','timestamptz'), ('outcome','text'))
                ) AND EXISTS (
                SELECT 1 FROM pg_trigger t JOIN pg_class r ON r.oid = t.tgrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                WHERE n.nspname = '{{schema}}' AND r.relname = 'forward_work_replay_audit'
                AND t.tgname = 'forward_work_replay_audit_immutable' AND t.tgtype = 27 AND t.tgenabled = 'O' AND NOT t.tgisinternal
                AND t.tgfoid = to_regprocedure('{{schema}}.reject_forward_replay_audit_mutation()')
                ) AND EXISTS (
                SELECT 1 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                WHERE n.nspname = '{{schema}}' AND r.relname = 'forward_work_replay_audit'
                AND c.conname = 'forward_work_replay_audit_target_check' AND c.convalidated AND c.contype = 'c'
                AND pg_get_constraintdef(c.oid) = 'CHECK ((((target_kind = ''delivery''::text) AND (ordinal IS NULL)) OR ((target_kind = ''media''::text) AND (ordinal IS NOT NULL) AND ((ordinal >= 0) AND (ordinal <= 9)))))'
                ) AND EXISTS (
                SELECT 1 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                WHERE n.nspname = '{{schema}}' AND r.relname = 'forward_work_replay_audit'
                AND c.contype = 'p' AND pg_get_constraintdef(c.oid) = 'PRIMARY KEY (operation_id)'
                )) AS ok
                """#
        ),
        .init(
            tag: "message_forward_delivery_jobs[delivery-contract]",
            sqlTemplate: #"""
                SELECT (
                (
                 SELECT count(*) = 8 AND count(*) FILTER (WHERE is_nullable = 'NO') = 4
                 FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'message_forward_delivery_jobs'
                 AND (column_name, udt_name) IN (('export_id','uuid'), ('state','text'), ('claim_token','uuid'), ('lease_expires_at','timestamptz'),
                 ('next_attempt_at','timestamptz'), ('retry_count','int8'), ('created_at','timestamptz'), ('completed_at','timestamptz'))
                ) AND EXISTS (
                 SELECT 1 FROM pg_trigger t JOIN pg_class r ON r.oid = t.tgrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                 WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_delivery_jobs'
                 AND t.tgname = 'message_forward_delivery_jobs_immutable' AND t.tgtype = 27 AND t.tgenabled = 'O' AND NOT t.tgisinternal
                ) AND EXISTS (
                 SELECT 1 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                 WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_delivery_jobs'
                 AND c.conname = 'message_forward_delivery_jobs_shape_check' AND c.convalidated AND c.contype = 'c'
                ) AND (
                 SELECT count(*) = 2 FROM pg_indexes WHERE schemaname = '{{schema}}' AND tablename = 'message_forward_delivery_jobs'
                 AND ((indexname = 'message_forward_delivery_jobs_ready_idx' AND indexdef LIKE '%USING btree (next_attempt_at, created_at, export_id) WHERE (state = ''pending''::text)')
                 OR (indexname = 'message_forward_delivery_jobs_lease_idx' AND indexdef LIKE '%USING btree (lease_expires_at, export_id) WHERE (state = ''claimed''::text)'))
                ) AND EXISTS (
                 SELECT 1 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                 WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_delivery_jobs'
                 AND c.conname = 'message_forward_delivery_jobs_export_id_fkey' AND c.convalidated AND c.contype = 'f'
                 AND pg_get_constraintdef(c.oid) = format('FOREIGN KEY (export_id) REFERENCES %s(export_id) ON DELETE RESTRICT', to_regclass('{{schema}}.message_forward_exports'))
                )
                ) AS ok
                """#
        ),
        .init(
            tag: "message_forward_export_receipts[terminal-contract]",
            sqlTemplate: #"""
                SELECT (
                (
                    SELECT count(*) = 7 AND count(*) FILTER (WHERE is_nullable = 'NO') = 4
                    FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'message_forward_export_receipts'
                      AND (column_name, udt_name) IN (
                        ('export_id','uuid'), ('payload_digest','bytea'), ('state','text'), ('result_message_id','uuid'),
                        ('result_room_sequence','int8'), ('error_code','text'), ('recorded_at','timestamptz')
                      )
                ) AND EXISTS (
                    SELECT 1 FROM pg_trigger t JOIN pg_class r ON r.oid = t.tgrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                    WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_export_receipts'
                      AND t.tgname = 'message_forward_export_receipts_immutable' AND t.tgtype = 27 AND t.tgenabled = 'O' AND NOT t.tgisinternal
                ) AND EXISTS (
                    SELECT 1 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                    WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_export_receipts'
                      AND c.conname = 'message_forward_export_receipts_shape_check' AND c.convalidated AND c.contype = 'c'
                ) AND EXISTS (
                    SELECT 1 FROM pg_indexes WHERE schemaname = '{{schema}}' AND tablename = 'message_forward_export_receipts'
                      AND indexname = 'message_forward_export_receipts_pkey'
                      AND indexdef LIKE 'CREATE UNIQUE INDEX %USING btree (export_id)'
                ) AND EXISTS (
                    SELECT 1 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                    WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_export_receipts'
                      AND c.conname = 'message_forward_export_receipts_export_id_fkey' AND c.convalidated AND c.contype = 'f'
                      AND pg_get_constraintdef(c.oid) = format('FOREIGN KEY (export_id) REFERENCES %s(export_id) ON DELETE RESTRICT', to_regclass('{{schema}}.message_forward_exports'))
                )
                ) AS ok
                """#
        ),
        .init(
            tag: "message_forward_media_imports[verified-object]",
            sqlTemplate: #"""
                SELECT (
                (
                    SELECT count(*) = 13 AND count(*) FILTER (WHERE is_nullable = 'NO') = 7
                    FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'message_forward_media_imports'
                      AND (column_name, udt_name) IN (
                        ('export_id','uuid'), ('ordinal','int4'), ('target_media_id','uuid'), ('target_upload_session_id','uuid'),
                        ('state','text'), ('copied_digest','bytea'), ('copied_at','timestamptz'), ('claim_token','uuid'),
                        ('lease_expires_at','timestamptz'), ('next_attempt_at','timestamptz'), ('retry_count','int8'),
                        ('created_at','timestamptz'), ('completed_at','timestamptz')
                      )
                ) AND EXISTS (
                    SELECT 1 FROM pg_trigger t JOIN pg_class r ON r.oid = t.tgrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                    WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_media_imports'
                      AND t.tgname = 'message_forward_media_imports_immutable' AND t.tgtype = 27 AND t.tgenabled = 'O' AND NOT t.tgisinternal
                ) AND EXISTS (
                    SELECT 1 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                    WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_media_imports'
                      AND c.conname = 'message_forward_media_imports_shape_check' AND c.convalidated AND c.contype = 'c'
                ) AND EXISTS (
                    SELECT 1 FROM pg_indexes WHERE schemaname = '{{schema}}'
                      AND indexname = 'message_forward_media_imports_target_media_id_key'
                      AND indexdef LIKE 'CREATE UNIQUE INDEX %USING btree (target_media_id)'
                )
                ) AS ok
                """#
        ),
        .init(
            tag: "message_forward_inbox[durable-import]",
            sqlTemplate: #"""
                SELECT NOT EXISTS (
                    SELECT 1 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid
                    JOIN pg_namespace n ON n.oid = r.relnamespace
                    JOIN pg_attribute a ON a.attrelid = r.oid AND a.attnum = ANY(c.conkey)
                    WHERE n.nspname = '{{schema}}' AND r.relname = 'messages'
                      AND c.contype = 'f' AND a.attname = 'forwarded_from_message_id'
                ) AND (
                (
                    SELECT count(*) = 18 AND count(*) FILTER (WHERE is_nullable = 'NO') = 11
                      AND count(*) FILTER (WHERE column_name IN ('payload', 'payload_compacted_at') AND is_nullable = 'YES') = 2
                    FROM information_schema.columns WHERE table_schema = '{{schema}}' AND table_name = 'message_forward_inbox'
                      AND (column_name, udt_name) IN (
                        ('export_id','uuid'), ('actor_user_id','uuid'), ('operation_id','uuid'), ('source_message_id','uuid'),
                        ('target_room_id','uuid'), ('target_client_message_id','uuid'), ('target_shard_id','text'), ('target_epoch','int8'), ('payload','bytea'), ('payload_digest','bytea'),
                        ('state','text'), ('result_message_id','uuid'), ('result_room_sequence','int8'), ('error_code','text'),
                        ('created_at','timestamptz'), ('accepted_at','timestamptz'), ('completed_at','timestamptz'), ('payload_compacted_at','timestamptz')
                      )
                ) AND (
                    SELECT count(*) = 6 FROM information_schema.columns
                    WHERE table_schema = '{{schema}}' AND table_name = 'message_forward_inbox_media'
                      AND (column_name, udt_name) IN (('export_id','uuid'), ('ordinal','int4'), ('source_media_id','uuid'), ('target_media_id','uuid'), ('object_digest','bytea'), ('state','text'))
                ) AND (
                    SELECT count(*) = 2 FROM pg_trigger t JOIN pg_class r ON r.oid = t.tgrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                    WHERE n.nspname = '{{schema}}' AND t.tgenabled = 'O' AND t.tgtype = 27 AND NOT t.tgisinternal
                      AND (r.relname, t.tgname) IN (('message_forward_inbox','message_forward_inbox_immutable'), ('message_forward_inbox_media','message_forward_inbox_media_immutable'))
                ) AND (
                    SELECT count(*) = 4 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                    WHERE n.nspname = '{{schema}}' AND c.convalidated AND c.contype = 'c'
                      AND (r.relname, c.conname) IN (('message_forward_inbox','message_forward_inbox_outcome_check'), ('message_forward_inbox','message_forward_inbox_owner_check'), ('message_forward_inbox','message_forward_inbox_compaction_check'), ('message_forward_inbox_media','message_forward_inbox_media_ready_check'))
                ) AND (
                    SELECT count(*) = 4 FROM pg_indexes WHERE schemaname = '{{schema}}' AND (
                        (indexname = 'message_forward_inbox_pair_key' AND indexdef LIKE 'CREATE UNIQUE INDEX %USING btree (actor_user_id, operation_id, source_message_id, target_room_id)')
                        OR (indexname = 'message_forward_inbox_client_key' AND indexdef LIKE 'CREATE UNIQUE INDEX %USING btree (actor_user_id, target_client_message_id)')
                        OR (indexname = 'message_forward_inbox_media_target_media_id_key' AND indexdef LIKE 'CREATE UNIQUE INDEX %USING btree (target_media_id)')
                        OR (indexname = 'message_forward_inbox_compaction_idx' AND indexdef LIKE '%USING btree (completed_at, export_id) WHERE%payload IS NOT NULL%')
                    )
                )
                ) AS ok
                """#
        ),
        .init(
            tag: "message_forward_exports[immutable-export]",
            sqlTemplate: #"""
                SELECT (EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}' AND table_name = 'rooms'
                          AND column_name = 'owner_epoch' AND data_type = 'bigint' AND is_nullable = 'NO'
                    ) AND (
                        SELECT count(*) = 18 AND count(*) FILTER (WHERE is_nullable = 'NO') = 15
                        AND count(*) FILTER (WHERE column_name IN ('payload', 'delivery_completed_at', 'payload_compacted_at') AND is_nullable = 'YES') = 3
                        FROM information_schema.columns
                        WHERE table_schema = '{{schema}}' AND table_name = 'message_forward_exports'
                          AND (column_name, udt_name) IN (
                            ('export_id', 'uuid'), ('actor_user_id', 'uuid'), ('operation_id', 'uuid'),
                            ('source_room_id', 'uuid'), ('source_message_id', 'uuid'), ('source_content_revision', 'int8'),
                            ('source_shard_id', 'text'), ('source_epoch', 'int8'), ('target_room_id', 'uuid'),
                            ('target_client_message_id', 'uuid'), ('target_shard_id', 'text'), ('target_epoch', 'int8'),
                            ('payload', 'bytea'), ('payload_digest', 'bytea'), ('media_ids', '_uuid'), ('created_at', 'timestamptz'),
                            ('delivery_completed_at', 'timestamptz'), ('payload_compacted_at', 'timestamptz')
                          )
                    ) AND EXISTS (
                        SELECT 1 FROM pg_trigger t
                        JOIN pg_class r ON r.oid = t.tgrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                        WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_exports'
                          AND t.tgname = 'message_forward_exports_immutable' AND t.tgenabled = 'O'
                          AND t.tgtype = 27 AND NOT t.tgisinternal
                    ) AND EXISTS (
                        SELECT 1 FROM pg_indexes
                        WHERE schemaname = '{{schema}}' AND tablename = 'message_forward_exports'
                          AND indexname = 'message_forward_exports_media_idx'
                          AND indexdef LIKE '%USING gin (media_ids)'
                    ) AND EXISTS (
                        SELECT 1 FROM pg_constraint c JOIN pg_class r ON r.oid = c.conrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                        WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_exports'
                          AND c.conname = 'message_forward_exports_compaction_check' AND c.convalidated AND c.contype = 'c'
                    ) AND EXISTS (
                        SELECT 1 FROM pg_indexes WHERE schemaname = '{{schema}}' AND indexname = 'message_forward_exports_compaction_idx'
                          AND indexdef LIKE '%USING btree (delivery_completed_at, export_id) WHERE%payload IS NOT NULL%'
                    ) AND EXISTS (
                        SELECT 1 FROM pg_trigger t JOIN pg_class r ON r.oid = t.tgrelid JOIN pg_namespace n ON n.oid = r.relnamespace
                        WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_delivery_jobs'
                          AND t.tgname = 'message_forward_delivery_compaction_ready' AND t.tgenabled = 'O'
                          AND t.tgtype = 21 AND NOT t.tgisinternal
                    ) AND EXISTS (
                        SELECT 1 FROM pg_indexes
                        WHERE schemaname = '{{schema}}' AND tablename = 'message_forward_exports'
                          AND indexname = 'message_forward_exports_pair_key'
                          AND indexdef LIKE 'CREATE UNIQUE INDEX %USING btree (actor_user_id, operation_id, source_message_id, target_room_id)'
                    )) AS ok
                """#
        ),
        .init(
            tag: "message_forward_operations[source-revision]",
            sqlTemplate: #"""
                SELECT EXISTS (
                    SELECT 1 FROM information_schema.columns
                    WHERE table_schema = '{{schema}}'
                      AND table_name = 'message_forward_operations'
                      AND column_name = 'source_content_revision' AND data_type = 'bigint'
                ) AND EXISTS (
                    SELECT 1 FROM information_schema.columns
                    WHERE table_schema = '{{schema}}' AND table_name = 'message_forward_operations'
                      AND column_name = 'source_room_id' AND data_type = 'uuid'
                ) AND EXISTS (
                    SELECT 1 FROM pg_trigger t
                    JOIN pg_class r ON r.oid = t.tgrelid
                    JOIN pg_namespace n ON n.oid = r.relnamespace
                    WHERE n.nspname = '{{schema}}' AND r.relname = 'message_forward_operations'
                      AND t.tgname = 'message_forward_operations_identity_immutable'
                      AND t.tgenabled <> 'D' AND NOT t.tgisinternal
                ) AND (
                    SELECT count(*) = 1
                    FROM pg_constraint AS constraint_record
                    JOIN pg_class AS relation ON relation.oid = constraint_record.conrelid
                    JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
                    WHERE namespace.nspname = '{{schema}}'
                      AND (relation.relname, constraint_record.conname) IN (
                          ('message_send_completions', 'message_send_completions_fingerprint_version_check')
                      )
                      AND constraint_record.convalidated
                      AND pg_get_expr(constraint_record.conbin, constraint_record.conrelid)
                          = '(fingerprint_version = 3)'
                ) AS ok
                """#
        ),
        .init(
            tag: "room_events[message-version-audience]",
            sqlTemplate: #"""
                SELECT EXISTS (
                    SELECT 1 FROM pg_index i
                    JOIN pg_class r ON r.oid = i.indexrelid
                    JOIN pg_namespace n ON n.oid = r.relnamespace
                    WHERE n.nspname = '{{schema}}' AND r.relname = 'room_events_message_edit_revision_idx'
                      AND i.indrelid = to_regclass('{{schema}}.room_events')
                      AND i.indisunique AND i.indisvalid AND i.indisready AND i.indnkeyatts = 3
                      AND pg_get_indexdef(i.indexrelid, 1, false) = 'room_id'
                      AND pg_get_indexdef(i.indexrelid, 2, false) = 'message_id'
                      AND pg_get_indexdef(i.indexrelid, 3, false) = 'message_revision'
                      AND pg_get_expr(i.indpred, i.indrelid) = '(event_type = ''message.edited''::text)'
                ) AS ok
                """#
        ),
        .init(
            tag: "device_refresh_token_history[family-reuse]",
            sqlTemplate: #"""
                SELECT
                    COUNT(*) FILTER (
                        WHERE column_name IN (
                            'user_id', 'device_id', 'family_generation',
                            'refresh_hmac', 'consumed_at', 'expires_at'
                        )
                    ) = 6
                    AND to_regclass(
                        '{{schema}}.device_refresh_token_history_device_hmac_idx'
                    ) IS NOT NULL
                    AND to_regclass(
                        '{{schema}}.device_refresh_token_history_expiry_idx'
                    ) IS NOT NULL AS ok
                FROM information_schema.columns
                WHERE table_schema = '{{schema}}'
                  AND table_name = 'device_refresh_token_history'
                """#
        ),
        .init(
            tag: "group_invite_links[approval-contract]",
            sqlTemplate: #"""
                SELECT
                    EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}'
                          AND table_name = 'group_invite_links'
                          AND column_name = 'token_digest'
                          AND is_nullable = 'NO'
                    )
                    AND EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}'
                          AND table_name = 'group_join_requests'
                          AND column_name = 'approval_membership_revision'
                          AND is_nullable = 'YES'
                    )
                    AND EXISTS (
                        SELECT 1
                        FROM pg_constraint AS constraint_record
                        JOIN pg_class AS relation ON relation.oid = constraint_record.conrelid
                        JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}'
                          AND relation.relname = 'group_join_requests'
                          AND constraint_record.conname = 'group_join_requests_invite_room_fkey'
                          AND constraint_record.contype = 'f'
                          AND constraint_record.convalidated
                    )
                    AND to_regclass('{{schema}}.group_invite_links_room_active_idx') IS NOT NULL
                    AND to_regclass('{{schema}}.group_join_requests_room_pending_idx') IS NOT NULL
                    AND to_regclass('{{schema}}.group_join_requests_applicant_pending_idx') IS NOT NULL
                    AS ok
                """#
        ),
        .init(
            tag: "message_projection_states[room-event-storage]",
            sqlTemplate: #"""
                SELECT
                    EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}'
                          AND table_name = 'message_projection_states'
                          AND column_name = 'payload_storage'
                          AND is_nullable = 'NO'
                    )
                    AND EXISTS (
                        SELECT 1 FROM information_schema.columns
                        WHERE table_schema = '{{schema}}'
                          AND table_name = 'message_projection_states'
                          AND column_name = 'payload'
                          AND is_nullable = 'YES'
                    )
                    AND EXISTS (
                        SELECT 1
                        FROM pg_constraint AS constraint_record
                        JOIN pg_class AS relation
                          ON relation.oid = constraint_record.conrelid
                        JOIN pg_namespace AS namespace
                          ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}'
                          AND relation.relname = 'message_projection_states'
                          AND constraint_record.conname =
                              'message_projection_states_payload_storage_check'
                          AND constraint_record.convalidated
                    )
                    AND EXISTS (
                        SELECT 1
                        FROM pg_trigger AS trigger_record
                        JOIN pg_class AS relation
                          ON relation.oid = trigger_record.tgrelid
                        JOIN pg_namespace AS namespace
                          ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}'
                          AND relation.relname = 'room_events'
                          AND trigger_record.tgname = 'room_events_immutable'
                          AND trigger_record.tgenabled <> 'D'
                          AND NOT trigger_record.tgisinternal
                    ) AS ok
                """#
        ),
        .init(
            tag: "messages[direct-event-source]",
            sqlTemplate: #"""
                SELECT
                    COUNT(*) FILTER (
                        WHERE column_name IN (
                            'accepted_event_id',
                            'accepted_event_storage',
                            'accepted_membership_revision'
                        )
                    ) = 3
                    AND EXISTS (
                        SELECT 1
                        FROM pg_constraint AS constraint_record
                        JOIN pg_class AS relation
                          ON relation.oid = constraint_record.conrelid
                        JOIN pg_namespace AS namespace
                          ON namespace.oid = relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}'
                          AND relation.relname = 'messages'
                          AND constraint_record.conname =
                              'messages_accepted_event_storage_check'
                          AND constraint_record.convalidated
                    )
                    AND EXISTS (
                        SELECT FROM pg_constraint c
                        WHERE c.conrelid = to_regclass('{{schema}}' || '.room_events') AND c.conname = 'room_events_room_position_key'
                          AND c.convalidated AND pg_get_constraintdef(c.oid) = 'UNIQUE (room_id, room_sequence)'
                    )
                    AND EXISTS (
                        SELECT FROM pg_constraint c
                        WHERE c.conrelid = to_regclass('{{schema}}' || '.messages') AND c.conname = 'messages_accepted_event_storage_check'
                          AND c.convalidated AND pg_get_constraintdef(c.oid) LIKE '%(accepted_membership_revision IS NOT NULL)%'
                    )
                    AND (SELECT count(*) = 2 FROM pg_constraint c
                        WHERE c.conrelid = to_regclass('{{schema}}' || '.message_send_completions') AND c.convalidated
                          AND ((c.conname = 'message_send_completions_dispatch_route_check'
                                AND pg_get_constraintdef(c.oid) = 'CHECK (((group_capacity_class IS NULL) OR (direct_recipient_user_id IS NULL)))')
                            OR (c.conname = 'message_send_completions_mentions_check'
                                AND pg_get_constraintdef(c.oid) LIKE '%array_ndims(dispatch_mentioned_user_ids) = 1%array_lower(dispatch_mentioned_user_ids, 1) = 1%cardinality(dispatch_mentioned_user_ids) <= 20%array_position(dispatch_mentioned_user_ids, NULL::uuid) IS NULL%')))
                    AND EXISTS (SELECT FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}' || '.rooms')
                        AND c.conname = 'rooms_log_trimmed_through_check' AND c.convalidated
                        AND pg_get_constraintdef(c.oid) = 'CHECK (((log_trimmed_through_room_sequence >= 0) AND (log_trimmed_through_room_sequence <= room_sequence)))')
                    AND EXISTS (SELECT FROM pg_trigger t JOIN pg_proc f ON f.oid = t.tgfoid
                        WHERE t.tgrelid = to_regclass('{{schema}}' || '.rooms') AND t.tgname = 'rooms_touch_last_event_at'
                          AND t.tgenabled = 'O' AND t.tgtype = 23 AND f.proname = 'touch_room_last_event_at'
                          AND f.prosrc LIKE '%NEW.log_trimmed_through_room_sequence < OLD.log_trimmed_through_room_sequence%'
                          AND f.prosrc LIKE '%NEW.room_kind IS DISTINCT FROM OLD.room_kind%')
                    AND EXISTS (SELECT FROM pg_constraint c WHERE c.conrelid = to_regclass('{{schema}}' || '.message_projection_states')
                        AND c.conname = 'message_projection_states_inline_payload_check' AND c.convalidated
                        AND pg_get_constraintdef(c.oid) LIKE '%payload_storage <> ''inline''%octet_length(payload) > 0%')
                    AND (SELECT count(*) = 4 FROM pg_trigger t JOIN pg_proc f ON f.oid = t.tgfoid
                        WHERE ((t.tgrelid = to_regclass('{{schema}}' || '.messages')
                                AND ((t.tgname = 'messages_log_position_insert' AND t.tgtype = 4)
                                  OR (t.tgname = 'messages_log_position_update' AND t.tgtype = 16 AND t.tgoldtable = 'old_positions')))
                            OR (t.tgrelid = to_regclass('{{schema}}' || '.room_events')
                                AND t.tgname = 'room_events_log_position_insert' AND t.tgtype = 4)
                            OR (t.tgrelid = to_regclass('{{schema}}' || '.message_send_completions')
                                AND t.tgname = 'completions_log_position_insert' AND t.tgtype = 4))
                          AND f.proname = 'check_room_log_positions' AND t.tgenabled = 'O' AND t.tgnewtable = 'new_positions'
                          AND f.prosrc LIKE '%n.room_sequence < r.log_trimmed_through_room_sequence%'
                          AND f.prosrc LIKE '%n.is_direct_message_row <> (r.room_kind = ''direct'' AND n.accepted_event_storage = ''message_row'')%'
                          AND f.prosrc LIKE '%e.event_type <> ''message.accepted''%' AND f.prosrc LIKE '%c.rejection_code IS NULL%')
                    AND EXISTS (
                        SELECT 1
                        FROM pg_index AS index_record
                        JOIN pg_class AS index_relation
                          ON index_relation.oid = index_record.indexrelid
                        JOIN pg_namespace AS namespace
                          ON namespace.oid = index_relation.relnamespace
                        WHERE namespace.nspname = '{{schema}}'
                          AND index_relation.relname =
                              'messages_room_timeline_sequence_key'
                          AND index_record.indisvalid AND index_record.indisready AND index_record.indisunique AND index_record.indpred IS NULL
                          AND index_record.indnkeyatts=3 AND index_record.indnatts=3 AND index_record.indrelid=to_regclass('{{schema}}.messages')
                          AND pg_get_indexdef(index_record.indexrelid,1,true)='((timeline_sequence / 64 % 4::bigint)::smallint)'
                          AND pg_get_indexdef(index_record.indexrelid,2,true)='room_id' AND pg_get_indexdef(index_record.indexrelid,3,true)='timeline_sequence'
                    ) AS ok
                FROM information_schema.columns
                WHERE table_schema = '{{schema}}'
                  AND table_name = 'messages'
                """#
        ),
        .init(
            tag: "user_sync_log[statement-projection-triggers]",
            sqlTemplate: #"""
                SELECT COUNT(*) = 3
                    AND COUNT(*) FILTER (
                        WHERE trigger_record.tgname IN (
                            'user_sync_log_projection_effect_v4',
                            'user_sync_log_snapshot_v8_projection',
                            'user_sync_log_enqueue_wake'
                        )
                    ) = 3 AS ok
                FROM pg_trigger AS trigger_record
                JOIN pg_class AS relation
                  ON relation.oid = trigger_record.tgrelid
                JOIN pg_namespace AS namespace
                  ON namespace.oid = relation.relnamespace
                WHERE namespace.nspname = '{{schema}}'
                  AND relation.relname = 'user_sync_log'
                  AND trigger_record.tgenabled <> 'D'
                  AND NOT trigger_record.tgisinternal
                """#
        ),
        .init(
            tag: "realtime-routing[contract]",
            sqlTemplate: #"""
                SELECT NOT EXISTS (
                SELECT 1 FROM (VALUES
                ('realtime_partition_leases','partition_id','int4'),
                ('realtime_partition_leases','lease_epoch','int8'),
                ('realtime_partition_leases','expires_at','timestamptz'),
                ('realtime_partition_leases','updated_at','timestamptz'),
                ('user_sync_wake_outbox','user_id','uuid'),
                ('user_sync_wake_outbox','target_user_sequence','int8'),
                ('user_sync_wake_outbox','revision','int8'),
                ('user_sync_wake_outbox','state','text'),
                ('user_sync_wake_outbox','attempt_count','int4'),
                ('user_sync_wake_outbox','next_attempt_at','timestamptz'),
                ('user_sync_wake_outbox','updated_at','timestamptz')
                ) expected(table_name,column_name,type_name)
                LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}'
                AND actual.table_name=expected.table_name AND actual.column_name=expected.column_name
                AND actual.udt_name=expected.type_name AND actual.is_nullable='NO'
                WHERE actual.column_name IS NULL
                ) AND NOT EXISTS (
                SELECT 1 FROM (VALUES
                ('PRIMARY KEY (partition_id)'),
                ('CHECK (((partition_id >= 0) AND (partition_id <= 255)))'),
                ('CHECK ((lease_epoch >= 0))'),
                ('CHECK (((octet_length(host_id) >= 1) AND (octet_length(host_id) <= 128)))'),
                ('CHECK (((octet_length(service_id) >= 1) AND (octet_length(service_id) <= 128)))'),
                ('CHECK (isfinite(expires_at))'),
                ('CHECK (isfinite(updated_at))'),
                ('CHECK ((((lease_epoch = 0) AND (host_id IS NULL) AND (service_id IS NULL) AND (process_incarnation IS NULL) AND (lease_token IS NULL)) OR ((lease_epoch > 0) AND (host_id IS NOT NULL) AND (service_id IS NOT NULL) AND (process_incarnation IS NOT NULL) AND (lease_token IS NOT NULL))))')
                ) expected(definition)
                WHERE NOT EXISTS (SELECT 1 FROM pg_constraint c
                    WHERE c.conrelid=to_regclass('{{schema}}' || '.realtime_partition_leases')
                    AND c.convalidated AND NOT c.condeferrable AND pg_get_constraintdef(c.oid)=expected.definition)
                ) AND to_regclass('{{schema}}' || '.room_event_wake_outbox') IS NULL
                AND to_regclass('{{schema}}' || '.realtime_gateway_leases') IS NULL
                AND to_regclass('{{schema}}' || '.realtime_interests') IS NULL
                AND NOT EXISTS (
                SELECT 1 FROM (VALUES
                ('host_id','text'),('service_id','text'),('process_incarnation','uuid'),('lease_token','uuid')
                ) expected(column_name,type_name)
                LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}'
                AND actual.table_name='realtime_partition_leases' AND actual.column_name=expected.column_name
                AND actual.udt_name=expected.type_name AND actual.is_nullable='YES'
                WHERE actual.column_name IS NULL
                ) AND NOT EXISTS (
                SELECT 1 FROM (VALUES
                ('realtime_partition_leases_pkey'),('user_sync_wake_outbox_pkey'),
                ('user_sync_wake_claim_idx'),('user_sync_wake_expired_idx')
                ) expected(index_name)
                WHERE NOT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid
                JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='{{schema}}' AND c.relname=expected.index_name
                AND i.indisvalid AND i.indisready)
                ) AND NOT EXISTS (
                SELECT 1 FROM (VALUES
                ('user_sync_log','user_sync_log_enqueue_wake')
                ) expected(table_name,trigger_name)
                WHERE NOT EXISTS (SELECT 1 FROM pg_trigger t
                WHERE t.tgrelid=to_regclass('{{schema}}' || '.' || expected.table_name)
                AND t.tgname=expected.trigger_name AND t.tgtype=4
                AND ((expected.table_name='user_sync_log' AND t.tgenabled='O')
                  OR (expected.table_name<>'user_sync_log' AND t.tgenabled IN('O','A','D')))
                AND NOT t.tgisinternal)
                ) AND NOT EXISTS (
                SELECT 1 FROM (VALUES
                ('enqueue_user_sync_wake','a9e0e338971b507eb9d2c62ff14549d5054476b65e82a8d776dab589734bd980')
                ) expected(function_name,body_digest)
                WHERE NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
                WHERE n.nspname='{{schema}}' AND p.proname=expected.function_name
                AND encode(sha256(convert_to(replace(p.prosrc,'{{schema}}' || '.', 'im.'),'UTF8')),'hex')=expected.body_digest)
                ) AS ok
                """#
        ),
        .init(
            tag: "realtime_partition_leases[fixed-seed]",
            sqlTemplate: #"""
                SELECT count(*) = 256 AND min(partition_id) = 0 AND max(partition_id) = 255 AS ok
                FROM {{schema}}.realtime_partition_leases
                """#
        ),
        .init(
            tag: "room_core_writer[lease-authority]",
            sqlTemplate: #"""
                SELECT NOT EXISTS (
                    SELECT 1 FROM (VALUES
                        ('room_core_writer','singleton','bool','NO'),
                        ('room_core_writer','epoch','int8','NO'),
                        ('room_core_writer','host_id','text','YES'),
                        ('room_core_writer','incarnation','uuid','YES'),
                        ('room_core_writer','backend_pid','int4','YES'),
                        ('room_core_writer','backend_start','text','YES'),
                        ('room_core_writer','lease_expires_at','timestamptz','YES'),
                        ('room_core_writer','updated_at','timestamptz','NO')
                    ) AS expected(table_name,column_name,udt_name,is_nullable)
                    LEFT JOIN information_schema.columns actual ON actual.table_schema='{{schema}}'
                        AND (actual.table_name,actual.column_name,actual.udt_name,actual.is_nullable)=
                            (expected.table_name,expected.column_name,expected.udt_name,expected.is_nullable)
                    WHERE actual.column_name IS NULL
                ) AND EXISTS (
                    SELECT 1 FROM pg_constraint
                    WHERE conrelid=to_regclass('{{schema}}.room_core_writer')
                      AND conname='room_core_writer_lease_state_check' AND convalidated
                      AND pg_get_constraintdef(oid) LIKE '%lease_expires_at IS NOT NULL%'
                ) AS ok
                """#
        ),
    ]
}
