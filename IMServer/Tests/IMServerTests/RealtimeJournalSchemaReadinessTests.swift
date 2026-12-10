import Foundation
import Testing
import SQLKit
import FluentKit
@testable import IMServerInfrastructure

@Suite("Journal source schema contract", .serialized)
struct RealtimeJournalSchemaReadinessTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func sequenceUpdatesSkipControlChangesButAuthorizationUpdatesRemainDurable() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let source = try String(contentsOf: root.appending(path: "IM/sql/realtime-change-journal.sql"), encoding: .utf8)
                .replacingOccurrences(of: "\\bim(?!-)\\b", with: schema, options: .regularExpression)
            for statement in postgresStatements(in: source) where !statement.isEmpty && statement != "BEGIN" && statement != "COMMIT" {
                try await sql.raw("\(unsafeRaw: statement)").run()
            }
            let room = UUID()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id) VALUES(\(bind: room),'source','standard')").run()
            struct Version: Decodable { let version: Int64 }
            func version() async throws -> Int64 {
                try #require(try await sql.raw("SELECT version FROM \(unsafeRaw: schema).realtime_control_versions WHERE topic_kind='roomEvents' AND topic_id=\(bind: room.uuidString.lowercased())").first(decoding: Version.self)).version
            }
            let initial = try await version()
            try await sql.raw("UPDATE \(unsafeRaw: schema).rooms SET room_sequence=1,timeline_sequence=1 WHERE room_id=\(bind: room)").run()
            #expect(try await version() == initial)
            for assignment in ["owner_epoch=owner_epoch+1", "membership_revision=membership_revision+1", "group_permission_revision=group_permission_revision+1", "frozen_at=clock_timestamp(),frozen_by_user_id=gen_random_uuid()", "frozen_at=NULL,frozen_by_user_id=NULL"] {
                let before = try await version()
                try await sql.raw("UPDATE \(unsafeRaw: schema).rooms SET \(unsafeRaw: assignment) WHERE room_id=\(bind: room)").run()
                #expect(try await version() == before + 1)
            }
            try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func readinessRejectsRetiredRoomHeadWrites() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let source = try String(contentsOf: root.appending(path: "IM/sql/realtime-change-journal.sql"), encoding: .utf8)
                .replacingOccurrences(of: "\\bim(?!-)\\b", with: schema, options: .regularExpression)
            for statement in postgresStatements(in: source) where !statement.isEmpty && statement != "BEGIN" && statement != "COMMIT" {
                try await sql.raw("\(unsafeRaw: statement)").run()
            }
            try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
            for name in ["room_event_wake_outbox", "realtime_dirty_room_heads"] {
                try await sql.raw("CREATE TABLE \(unsafeRaw: schema).\(unsafeRaw: name) (room_id uuid)").run()
                await #expect(throws: RealtimeJournalSchemaReadinessError.unavailableContract) {
                    try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
                }
                try await sql.raw("DROP TABLE \(unsafeRaw: schema).\(unsafeRaw: name)").run()
            }
            try await sql.raw("""
                CREATE TRIGGER realtime_journal_capture AFTER INSERT ON \(unsafeRaw: schema).messages
                FOR EACH ROW EXECUTE FUNCTION \(unsafeRaw: schema).capture_realtime_change()
                """).run()
            await #expect(throws: RealtimeJournalSchemaReadinessError.unavailableContract) {
                try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func readinessRejectsAuthorizationChangesThatSkipVersionAllocation() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let source = try String(contentsOf: root.appending(path: "IM/sql/realtime-change-journal.sql"), encoding: .utf8)
                .replacingOccurrences(of: "\\bim(?!-)\\b", with: schema, options: .regularExpression)
            for statement in postgresStatements(in: source) where !statement.isEmpty && statement != "BEGIN" && statement != "COMMIT" {
                try await sql.raw("\(unsafeRaw: statement)").run()
            }
            try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
            struct Definition: Decodable { let definition: String }
            let installed = try #require(try await sql.raw("SELECT pg_get_functiondef(to_regprocedure(\(bind: schema + ".capture_realtime_change()"))) AS definition").first(decoding: Definition.self))
            let permissionCheck = "AND NEW.group_permission_revision IS NOT DISTINCT FROM OLD.group_permission_revision"
            #expect(installed.definition.contains(permissionCheck))
            let damaged = installed.definition.replacingOccurrences(of: permissionCheck, with: "AND true")
            try await sql.raw("\(unsafeRaw: damaged)").run()
            await #expect(throws: RealtimeJournalSchemaReadinessError.unavailableContract) {
                try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func repeatableInstallPreservesIdentityAndReadinessRejectsDisabledDiscovery() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let source = try String(contentsOf: root.appending(path: "IM/sql/realtime-change-journal.sql"), encoding: .utf8)
                .replacingOccurrences(of: "\\bim(?!-)\\b", with: schema, options: .regularExpression)
            for statement in postgresStatements(in: source) where !statement.isEmpty && statement != "BEGIN" && statement != "COMMIT" {
                try await sql.raw("\(unsafeRaw: statement)").run()
            }
            try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
            let store = try PostgresRealtimeChangeJournalStore(database: database, schema: schema)
            let identity = try await store.sourceIdentity()
            for statement in postgresStatements(in: source) where !statement.isEmpty && statement != "BEGIN" && statement != "COMMIT" {
                try await sql.raw("\(unsafeRaw: statement)").run()
            }
            #expect(try await store.sourceIdentity() == identity)
            try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
            try await sql.raw("ALTER TABLE \(unsafeRaw: schema).rooms DISABLE TRIGGER realtime_journal_capture").run()
            await #expect(throws: RealtimeJournalSchemaReadinessError.unavailableContract) {
                try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
            }
            try await sql.raw("ALTER TABLE \(unsafeRaw: schema).rooms ENABLE TRIGGER realtime_journal_capture").run()
            try await sql.raw("DROP INDEX \(unsafeRaw: schema).realtime_change_outbox_partition_idx").run()
            await #expect(throws: RealtimeJournalSchemaReadinessError.unavailableContract) {
                try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func sessionActivityAndExpiryExtensionsSkipControlChangesWhileRevocationsAndShorteningsRemainDurable() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let source = try String(contentsOf: root.appending(path: "IM/sql/realtime-change-journal.sql"), encoding: .utf8)
                .replacingOccurrences(of: "\\bim(?!-)\\b", with: schema, options: .regularExpression)
            for statement in postgresStatements(in: source) where !statement.isEmpty && statement != "BEGIN" && statement != "COMMIT" {
                try await sql.raw("\(unsafeRaw: statement)").run()
            }
            let user = UUID()
            let device = UUID()
            try await sql.raw("""
                INSERT INTO \(unsafeRaw: schema).auth_devices(user_id,device_id,created_at,last_active_at,session_expires_at)
                VALUES(\(bind: user),\(bind: device),clock_timestamp() - interval '10 minutes',clock_timestamp() - interval '10 minutes',clock_timestamp() + interval '1 day')
                """).run()
            try await sql.raw("""
                INSERT INTO \(unsafeRaw: schema).device_refresh_sessions(user_id,device_id,family_generation,refresh_hmac,issued_at,expires_at)
                VALUES(\(bind: user),\(bind: device),1,repeat('a',64),clock_timestamp() - interval '10 minutes',clock_timestamp() + interval '1 day')
                """).run()

            struct Version: Decodable { let version: Int64 }
            struct Count: Decodable { let count: Int64 }
            func version() async throws -> Int64 {
                try #require(try await sql.raw("""
                    SELECT version FROM \(unsafeRaw: schema).realtime_control_versions
                    WHERE topic_kind='userSync' AND topic_id=\(bind: user.uuidString.lowercased())
                    """).first(decoding: Version.self)).version
            }
            func outboxCount() async throws -> Int64 {
                try #require(try await sql.raw("""
                    SELECT COUNT(*)::bigint AS count FROM \(unsafeRaw: schema).realtime_change_outbox
                    WHERE topic_kind='userSync' AND topic_id=\(bind: user.uuidString.lowercased())
                    """).first(decoding: Count.self)).count
            }

            let initialVersion = try await version()
            let initialOutbox = try await outboxCount()

            try await sql.raw("""
                UPDATE \(unsafeRaw: schema).auth_devices
                SET last_active_at = clock_timestamp()
                WHERE user_id = \(bind: user) AND device_id = \(bind: device)
                """).run()
            try await sql.raw("""
                UPDATE \(unsafeRaw: schema).auth_devices
                SET session_expires_at = session_expires_at + interval '1 hour'
                WHERE user_id = \(bind: user) AND device_id = \(bind: device)
                """).run()
            #expect(try await version() == initialVersion)
            #expect(try await outboxCount() == initialOutbox)

            try await sql.raw("""
                UPDATE \(unsafeRaw: schema).device_refresh_sessions
                SET family_generation = family_generation + 1, expires_at = expires_at + interval '1 hour'
                WHERE device_id = \(bind: device)
                """).run()
            #expect(try await version() == initialVersion)
            #expect(try await outboxCount() == initialOutbox)

            try await sql.raw("""
                UPDATE \(unsafeRaw: schema).auth_devices
                SET session_expires_at = session_expires_at - interval '1 minute'
                WHERE user_id = \(bind: user) AND device_id = \(bind: device)
                """).run()
            #expect(try await version() == initialVersion + 1)
            #expect(try await outboxCount() == initialOutbox + 1)

            try await sql.raw("""
                UPDATE \(unsafeRaw: schema).auth_devices
                SET revoked_at = clock_timestamp()
                WHERE user_id = \(bind: user) AND device_id = \(bind: device)
                """).run()
            #expect(try await version() == initialVersion + 2)
            #expect(try await outboxCount() == initialOutbox + 2)

            try await RealtimeJournalSchemaReadiness.verify(database: database, schema: schema)
        }
    }
}
