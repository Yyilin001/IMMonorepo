import Foundation
import GRDB
import Testing
@testable import IMClientRuntime

@Suite("Resource metadata storage")
struct ResourceIndexStorageTests {
    @Test("Only owned B-trees count once, including implicit indexes and overflow pages")
    func countsOnlyResourcePagesAndThrottlesSampling() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = try DatabasePool(path: root.appending(path: "catalog.sqlite").path)
        let meter = ResourceIndexStorageMeter(journal: .init(databasePool: pool))
        let start = ContinuousClock.now
        #expect(await meter.read(at: start) == nil)
        try await pool.write { db in
            try db.execute(sql: """
                CREATE TABLE resource_entries(id TEXT PRIMARY KEY, value BLOB);
                CREATE INDEX snapshot_rotated_name ON resource_entries(value);
                CREATE TABLE resource_download_jobs(id INTEGER PRIMARY KEY, value BLOB);
                CREATE TABLE send_intents(value BLOB);
                CREATE INDEX resource_misleading_index ON send_intents(value);
                CREATE TABLE resource_unrelated(value BLOB);
                INSERT INTO send_intents VALUES(zeroblob(500000));
                INSERT INTO resource_unrelated VALUES(zeroblob(250000));
                INSERT INTO resource_entries VALUES('file', zeroblob(90000));
                """)
        }
        // An unavailable result is also throttled.
        #expect(await meter.read(at: start.advanced(by: .seconds(29))) == nil)
        let expected = try await pool.read { db -> Int64? in
            guard try Int.fetchOne(db, sql: "SELECT sqlite_compileoption_used('ENABLE_DBSTAT_VTAB')") == 1 else { return nil }
            return try Int64.fetchOne(db, sql: """
                SELECT SUM(pgsize) FROM dbstat WHERE name IN (
                    'resource_entries','sqlite_autoindex_resource_entries_1','snapshot_rotated_name','resource_download_jobs')
                """)
        }
        let first = await meter.read(at: start.advanced(by: .seconds(30)))
        #expect(first == expected)
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO resource_download_jobs(value) VALUES(zeroblob(400000))")
        }
        #expect(await meter.read(at: start.advanced(by: .seconds(59))) == first)
        let next = await meter.read(at: start.advanced(by: .seconds(60)))
        if let expected {
            #expect(expected >= 180_000 && expected < 300_000)
            #expect(try #require(next) > expected + 300_000)
        } else {
            #expect(next == nil)
        }
        try pool.close()
        #expect(await meter.read(at: start.advanced(by: .seconds(90))) == nil)
    }
}
