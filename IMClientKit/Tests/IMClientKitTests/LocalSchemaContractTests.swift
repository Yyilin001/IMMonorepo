import Foundation
import GRDB
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("local schema contract")
struct LocalSchemaContractTests {
    @Test("a fresh store installs only the canonical primary and search schemas")
    func freshSchemaMatchesCurrentContract() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "im-current-schema-\(UUID().uuidString).sqlite")
        _ = try GRDBLocalSyncStore(
            databaseURL: url,
            installationBinding: .init(value: UUID(uuidString: "00000000-0000-0000-0000-000000000997")!)
        )
        let primary = try DatabasePool(path: url.path)
        let search = try DatabasePool(path: url.deletingPathExtension().appendingPathExtension("search.sqlite").path)

        #expect(try migrationIdentifiers(in: primary) == ["createCurrentSchema"])
        #expect(try migrationIdentifiers(in: search) == ["createCurrentMessageSearchSchema"])
        let primaryObjectCount = try schemaObjectCount(in: primary)
        #expect(primaryObjectCount == 287)
        #expect(try schemaObjectExists(named: "resource_upload_part_receipts", in: primary))
        #expect(try schemaObjectExists(named: "resource_preview_jobs", in: primary))
        #expect(try schemaObjectExists(named: "resource_preview_due", in: primary))
        #expect(try schemaObjectExists(named: "room_sync_unread_by_room", in: primary))
        #expect(try schemaObjectExists(named: "send_intents_pending_order", in: primary))
        #expect(try schemaObjectExists(named: "local_profile_display_meta", in: primary) == false)
        #expect(try schemaObjectExists(named: "room_unread_directory", in: primary) == false)
        #expect(try schemaObjectExists(named: "room_unread_rotation", in: primary) == false)
        #expect(try schemaObjectExists(named: "hybrid_group_background_state", in: primary) == false)
        #expect(try schemaObjectExists(named: "pending_forward_messages", in: primary) == false)
        // The current schema adds the common work/dependency journal and the
        // durable domain intents, message payloads and native background mappings.
        for table in ["local_avatar_thumbnails", "local_group_avatar_display", "favorite_snapshots", "favorite_pending","account_room_heads", "local_profile_display", "operation_work", "member_administration_intents", "member_administration_ready", "member_administration_order", "operation_dependencies", "profile_intents", "own_profile_snapshot", "personal_preference_intents", "personal_preference_confirmed", "name_operations", "name_confirmed", "contact_alias_invalidations", "message_send_operations", "message_mutation_operations", "forward_plan_operations", "resource_import_active_admission", "resource_transfer_active_admission", "background_transfer_session", "background_transfer_tasks"] {
            #expect(try schemaObjectExists(named: table, in: primary))
        }
        #expect(try schemaObjectExists(named: "pending_conversation_states", in: primary) == false)
        #expect(try schemaObjectExists(named: "pending_message_favorites", in: primary) == false)
        for table in ["pending_member_mutes", "pending_moderated_member_removals", "forward_message_plans", "forward_message_chunks", "pending_message_commands", "pending_message_edits", "pending_message_withdrawals", "pending_read_receipts", "pending_message_reactions", "message_reaction_intents", "message_reactions", "reaction_versions", "reaction_effects"] {
            #expect(try schemaObjectExists(named: table, in: primary) == false)
        }
        let primaryFingerprint = try schemaFingerprint(in: primary)
        // Includes durable tail catch-up, authoritative unread counts and text freeze ordering.
        #expect(primaryFingerprint == 0xcf4a70c23bddfc3f)
        #expect(try schemaObjectCount(in: search) == 6)
        #expect(try schemaFingerprint(in: search) == 0x6723192dc6632b1e)

        #expect(try schemaObjectExists(named: "message_char_fts", in: primary) == false)
        #expect(try schemaObjectExists(named: "message_char_fts", in: search))
    }

    @Test("current identity and room-profile columns enforce their complete domains")
    func currentDomainConstraintsRejectMalformedRows() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "im-current-constraints-\(UUID().uuidString).sqlite")
        _ = try GRDBLocalSyncStore(
            databaseURL: url,
            installationBinding: .init(value: UUID(uuidString: "00000000-0000-0000-0000-000000000998")!)
        )
        let database = try DatabasePool(path: url.path)

        let asset = """
            INSERT INTO resource_local_assets(asset_id,planned_file_id,display_name,content_type,byte_count,checksum,
                purpose,room_id,state,selection_active,created_at,pixel_width,pixel_height,thumbnail_jpeg,poster_jpeg)
            VALUES ('asset','file','photo.jpg','image/jpeg',10,hex(zeroblob(32)),
                'messageDraft','room','importing',1,0,200,100,
            """
        #expect(rejects(database, sql: asset + "NULL, zeroblob(100))"))
        #expect(rejects(database, sql: asset + "zeroblob(65537), zeroblob(100))"))
        #expect(rejects(database, sql: asset + "zeroblob(100), zeroblob(262145))"))
        try database.write { db in try db.execute(sql: asset + "zeroblob(100), zeroblob(200))") }

        #expect(rejects(database, sql: "INSERT INTO profile_invalidations VALUES ('ordinary-update',1,'active',1)"))
        for revision in ["NULL", "0", "1.5"] {
            #expect(rejects(database, sql: "INSERT INTO local_profile_display VALUES ('key','user',x'7b7d',1,\(revision))"))
        }
        #expect(rejects(database, sql: "INSERT INTO local_profile_display VALUES ('key','user',NULL,1,1)"))

        #expect(rejects(database, sql: "INSERT INTO member_effects VALUES ('source', 'room', 'user', 0, 'remove', NULL, 1, 1, zeroblob(32))"))
        #expect(rejects(database, sql: "INSERT INTO member_effects VALUES ('source', 'room', 'user', 1, 'role', NULL, 1, 1, zeroblob(32))"))
        #expect(rejects(database, sql: "INSERT INTO member_effects VALUES ('source', 'room', 'user', 1, 'remove', 'admin', 1, 1, zeroblob(32))"))
        #expect(rejects(database, sql: "INSERT INTO member_effects VALUES ('source', 'room', 'user', 1, 'role', 'unknown', 1, 1, zeroblob(32))"))
        #expect(rejects(database, sql: "INSERT INTO member_effects VALUES ('source', 'room', 'user', 1, 'add', NULL, 0, 1, zeroblob(32))"))
        #expect(rejects(database, sql: "INSERT INTO member_effects VALUES ('source', 'room', 'user', 1, 'add', NULL, 1, 1, zeroblob(31))"))
        #expect(rejects(database, sql: "INSERT INTO room_membership_states VALUES ('room', 0, 'event', 1)"))
        #expect(rejects(database, sql: "INSERT INTO room_membership_states VALUES ('room', 1, 'event', 2)"))
        #expect(rejects(database, sql: """
            INSERT INTO direct_room_identities
                (room_id, target_user_id, public_handle, display_name, account_kind, updated_at, room_created_at)
            VALUES ('room-identity', 'user-identity', 'identity_user', 'Identity', 'invalid', 1, 1)
            """))
        #expect(rejects(database, sql: """
            INSERT INTO direct_room_profile_projections
                (room_id, source_event_id, target_user_id, public_handle, display_name, account_kind, revision, updated_at, room_created_at)
            VALUES ('room-profile', 'event-profile', 'user-profile', 'profile_user', 'Profile', 'invalid', 1, 1, 1)
            """))
        #expect(rejects(database, sql: """
            INSERT INTO profile_views
                (user_id, public_handle, display_name, account_kind, state, revision, visibility_revision, updated_at)
            VALUES ('user-view', 'view_user', 'View', 'invalid', 'active', 1, 1, 1)
            """))
        #expect(rejects(database, sql: """
            INSERT INTO room_profile_projections
                (room_id, source_event_id, title, owner_user_id, membership_revision, capacity_class, created_at)
            VALUES ('room-profile', 'event-room', 'Room', 'owner', 1, NULL, 1)
            """))
    }

    private func migrationIdentifiers(in database: DatabasePool) throws -> [String] {
        try database.read { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
        }
    }

    private func schemaObjectCount(in database: DatabasePool) throws -> Int {
        try schemaRows(in: database).count
    }

    private func schemaObjectExists(named name: String, in database: DatabasePool) throws -> Bool {
        try database.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE name = ?)",
                arguments: [name]
            ) ?? false
        }
    }

    private func schemaFingerprint(in database: DatabasePool) throws -> UInt64 {
        let value = try schemaRows(in: database)
            .map { "\($0.type)\0\($0.name)\0\($0.sql)" }
            .joined(separator: "\0")
        return value.utf8.reduce(0xcbf2_9ce4_8422_2325) { hash, byte in
            (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
    }

    private func schemaRows(in database: DatabasePool) throws -> [(type: String, name: String, sql: String)] {
        try database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT type, name, sql
                FROM sqlite_master
                WHERE sql IS NOT NULL
                  AND name <> 'grdb_migrations'
                  AND NOT (
                    type = 'table'
                    AND (
                      (name <> 'contact_profile_search' AND name GLOB 'contact_profile_search_*')
                      OR (name <> 'message_char_fts' AND name GLOB 'message_char_fts_*')
                    )
                  )
                ORDER BY type, name
                """).map { row in
                    (type: row["type"], name: row["name"], sql: row["sql"])
                }
        }
    }

    private func rejects(_ database: DatabasePool, sql: String) -> Bool {
        do {
            try database.write { db in try db.execute(sql: sql) }
            return false
        } catch {
            return true
        }
    }
}
