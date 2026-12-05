import SQLKit

extension SchemaReadiness {
    static func verifyProfilePublication(sql: any SQLDatabase, schema: String) async throws {
        struct Row: Decodable { let valid: Bool }
        guard let row = try await sql.raw("""
            SELECT (
                (SELECT array_agg(attname::text ORDER BY attnum) = ARRAY['publication_sequence','source_event_id','source_user_id','revision','created_at']
                    FROM pg_attribute WHERE attrelid=to_regclass(\(bind: schema + ".public_profile_update_outbox")) AND attnum>0 AND NOT attisdropped)
                AND (SELECT count(*)=5 FROM pg_attribute WHERE attrelid=to_regclass(\(bind: schema + ".public_profile_update_outbox"))
                    AND attnum>0 AND NOT attisdropped AND attnotnull
                    AND ((attname IN ('publication_sequence','revision') AND atttypid='bigint'::regtype)
                      OR (attname IN ('source_event_id','source_user_id') AND atttypid='uuid'::regtype)
                      OR (attname='created_at' AND atttypid='timestamptz'::regtype)))
                AND (SELECT count(*)=8 FROM pg_constraint WHERE conrelid=to_regclass(\(bind: schema + ".profile_security_invalidation_outbox"))
                    AND convalidated AND NOT condeferrable AND pg_get_constraintdef(oid) IN
                    ('PRIMARY KEY (source_event_id)','CHECK ((revision > 0))','CHECK ((retry_count >= 0))',
                     'CHECK ((profile_state = ANY (ARRAY[''deleted''::text, ''suspended''::text, ''hidden''::text])))',
                     'CHECK ((state = ANY (ARRAY[''pending''::text, ''claimed''::text, ''completed''::text])))',
                     'CHECK (((state = ''claimed''::text) = (claim_token IS NOT NULL)))',
                     'CHECK (((state = ''claimed''::text) = (lease_expires_at IS NOT NULL)))',
                     'CHECK (((state = ''completed''::text) = (completed_at IS NOT NULL)))'))
                AND (SELECT array_agg(attname::text ORDER BY attnum) = ARRAY['source_event_id','source_user_id','revision','profile_state','profile_updated_at','state','claim_token','lease_expires_at','enumeration_checkpoint','retry_count','created_at','completed_at']
                    FROM pg_attribute WHERE attrelid=to_regclass(\(bind: schema + ".profile_security_invalidation_outbox")) AND attnum>0 AND NOT attisdropped)
                AND (SELECT count(*)=12 FROM pg_attribute WHERE attrelid=to_regclass(\(bind: schema + ".profile_security_invalidation_outbox"))
                    AND attnum>0 AND NOT attisdropped
                    AND attnotnull = (attname IN ('source_event_id','source_user_id','revision','profile_state','profile_updated_at','state','retry_count','created_at'))
                    AND ((attname IN ('source_event_id','source_user_id','claim_token','enumeration_checkpoint') AND atttypid='uuid'::regtype)
                      OR (attname IN ('revision','retry_count') AND atttypid='bigint'::regtype)
                      OR (attname IN ('profile_state','state') AND atttypid='text'::regtype)
                      OR (attname IN ('profile_updated_at','lease_expires_at','created_at','completed_at') AND atttypid='timestamptz'::regtype)))
                AND (SELECT count(*)=2 FROM pg_index WHERE indrelid=to_regclass(\(bind: schema + ".profile_security_invalidation_outbox"))
                    AND indisvalid AND indisready AND replace(pg_get_indexdef(indexrelid),\(bind: schema + "."),'im.') IN
                      ('CREATE INDEX profile_security_invalidation_claim_idx ON im.profile_security_invalidation_outbox USING btree (state, lease_expires_at, created_at) WHERE (state <> ''completed''::text)',
                       'CREATE INDEX profile_security_invalidation_cleanup_idx ON im.profile_security_invalidation_outbox USING btree (completed_at, source_event_id) WHERE (state = ''completed''::text)'))
                AND EXISTS (SELECT 1 FROM pg_index WHERE indrelid=to_regclass(\(bind: schema + ".public_profile_update_outbox"))
                    AND indisvalid AND indisready AND replace(pg_get_indexdef(indexrelid),\(bind: schema + "."),'im.') =
                      'CREATE INDEX public_profile_update_cleanup_idx ON im.public_profile_update_outbox USING btree (created_at, publication_sequence)')
                AND EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid=to_regclass(\(bind: schema + ".public_profile_update_outbox"))
                    AND attname='publication_sequence' AND atttypid='bigint'::regtype AND attnotnull AND NOT attisdropped)
                AND EXISTS (SELECT 1 FROM pg_constraint c JOIN pg_index i ON i.indexrelid=c.conindid
                    WHERE c.conrelid=to_regclass(\(bind: schema + ".public_profile_update_outbox")) AND c.contype='u'
                      AND pg_get_constraintdef(c.oid)='UNIQUE (publication_sequence)' AND i.indisvalid AND i.indisready)
                AND (SELECT count(*)=2 FROM pg_attribute WHERE attrelid=to_regclass(\(bind: schema + ".author_presentation_change_head"))
                    AND attnum>0 AND NOT attisdropped AND attnotnull
                    AND ((attname='singleton' AND atttypid='boolean'::regtype) OR (attname='sequence' AND atttypid='bigint'::regtype)))
                AND (SELECT count(*)=3 FROM pg_constraint WHERE conrelid=to_regclass(\(bind: schema + ".author_presentation_change_head"))
                    AND pg_get_constraintdef(oid) IN ('PRIMARY KEY (singleton)','CHECK (singleton)','CHECK ((sequence >= 0))'))
                AND EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgrelid=to_regclass(\(bind: schema + ".public_profile_update_outbox")) AND t.tgname='public_profile_update_sequence'
                      AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=7 AND t.tgqual IS NULL
                      AND p.pronamespace=to_regnamespace(\(bind: schema)) AND p.proname='sequence_public_profile_update'
                      AND p.pronargs=0 AND p.prorettype='trigger'::regtype AND NOT p.prosecdef
                      AND p.proconfig=ARRAY[\(bind: "search_path=pg_catalog, " + schema)]
                      AND encode(sha256(convert_to(replace(p.prosrc,\(bind: schema + "."),'im.'),'UTF8')),'hex')='1f3a50676f367fda1d4c86b74181ffed5545b580c75955f39e74e0e4f26d87cd')
                AND EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgrelid=to_regclass(\(bind: schema + ".group_join_requests")) AND t.tgname='group_join_review_authority'
                      AND t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=29 AND t.tgqual IS NULL
                      AND NOT t.tgdeferrable AND NOT t.tginitdeferred AND t.tgattr=''::int2vector
                      AND p.pronamespace=to_regnamespace(\(bind: schema)) AND p.proname='advance_group_join_review_authority'
                      AND p.pronargs=0 AND p.prorettype='trigger'::regtype AND p.provolatile='v' AND NOT p.prosecdef
                      AND p.proconfig=ARRAY[\(bind: "search_path=pg_catalog, " + schema)]
                      AND encode(sha256(convert_to(replace(p.prosrc,\(bind: schema + "."),'im.'),'UTF8')),'hex')='e4b511833176d91162bd58ac572d456a6b45a97c7518d31694530e5860c86d24')
                AND (SELECT count(*)=6 FROM pg_attribute WHERE attrelid=to_regclass(\(bind: schema + ".author_presentation_control_changes"))
                    AND attnum>0 AND NOT attisdropped AND attnotnull
                    AND ((attname IN ('publication_sequence','revision') AND atttypid='bigint'::regtype)
                      OR (attname IN ('owner_user_id','target_user_id') AND atttypid='uuid'::regtype)
                      OR (attname='kind' AND atttypid='text'::regtype)
                      OR (attname='created_at' AND atttypid='timestamptz'::regtype)))
                AND (SELECT count(*)=6 FROM pg_constraint WHERE conrelid=to_regclass(\(bind: schema + ".author_presentation_control_changes"))
                    AND convalidated AND NOT condeferrable AND pg_get_constraintdef(oid) IN
                    ('PRIMARY KEY (publication_sequence)','CHECK ((publication_sequence > 0))','CHECK ((revision > 0))',
                     'CHECK (isfinite(created_at))','CHECK ((owner_user_id <> target_user_id))',
                     'CHECK ((kind = ANY (ARRAY[''contact_alias''::text, ''relationship''::text, ''user_block''::text])))'))
                AND EXISTS (SELECT 1 FROM pg_index WHERE indrelid=to_regclass(\(bind: schema + ".author_presentation_control_changes"))
                    AND indisvalid AND indisready AND replace(pg_get_indexdef(indexrelid),\(bind: schema + "."),'im.') =
                      'CREATE INDEX author_presentation_control_changes_cleanup_idx ON im.author_presentation_control_changes USING btree (created_at, publication_sequence)')
                AND (SELECT count(*)=3 FROM (VALUES
                    ('user_contact_aliases','contact_alias_presentation_change','capture_contact_alias_presentation_change','dbade31ad5281c8350bfeb1361ffb244cca22be5fd919a948c8a7d0a1ce89663'),
                    ('social_relationship_revisions','relationship_presentation_change','capture_social_presentation_change','3530c50829d93ca27c77458a303636021f6c6b360f4024d82796b759dcd2d0a5'),
                    ('social_block_revisions','user_block_presentation_change','capture_social_presentation_change','3530c50829d93ca27c77458a303636021f6c6b360f4024d82796b759dcd2d0a5')
                    ) expected(table_name,trigger_name,function_name,body_hash)
                    JOIN pg_trigger t ON t.tgrelid=to_regclass(\(bind: schema + ".")||expected.table_name) AND t.tgname=expected.trigger_name
                    JOIN pg_proc p ON p.oid=t.tgfoid
                    WHERE t.tgenabled='O' AND NOT t.tgisinternal AND t.tgtype=21 AND t.tgqual IS NULL
                      AND t.tgdeferrable AND t.tginitdeferred AND t.tgattr=''::int2vector
                      AND p.pronamespace=to_regnamespace(\(bind: schema)) AND p.proname=expected.function_name
                      AND p.pronargs=0 AND p.prorettype='trigger'::regtype AND p.provolatile='v' AND NOT p.prosecdef
                      AND p.proconfig=ARRAY[\(bind: "search_path=pg_catalog, " + schema)]
                      AND encode(sha256(convert_to(replace(p.prosrc,\(bind: schema + "."),'im.'),'UTF8')),'hex')=expected.body_hash)
                AND EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace=to_regnamespace(\(bind: schema))
                    AND p.proname='append_author_presentation_control_change'
                    AND p.proargtypes=ARRAY['text'::regtype,'uuid'::regtype,'uuid'::regtype,'bigint'::regtype]::oidvector
                    AND p.prorettype='void'::regtype AND p.provolatile='v' AND NOT p.prosecdef
                    AND p.proconfig=ARRAY[\(bind: "search_path=pg_catalog, " + schema)]
                    AND encode(sha256(convert_to(replace(p.prosrc,\(bind: schema + "."),'im.'),'UTF8')),'hex')='1b5a8cf836aceab3ae591fcabca12ac2f76d788aff2c88a358da305a750a1d19')
            ) AS valid
            """).first(decoding: Row.self), row.valid else {
            throw SchemaReadinessError.unavailableTable(schema + ".public_profile_update_outbox.publication")
        }
    }
}
