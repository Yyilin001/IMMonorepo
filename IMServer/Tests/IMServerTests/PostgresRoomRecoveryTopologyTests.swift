import IMCore
@testable import IMServerContracts
import FluentKit
import Foundation
@testable import IMServerInfrastructure
import SQLKit
import Testing

@Suite("Transactional room recovery topology")
struct PostgresRoomRecoveryTopologyTests {
    @Test("route changes invalidate scans atomically; unrelated updates do not")
    func routingFence() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let source = try makeSource(database, schema)
            let initial = try await source.generation()
            let room = UUID()
            try await sql.raw("""
                INSERT INTO \(unsafeRaw: schema).rooms
                    (room_id, room_shard_id, owner_epoch, capacity_profile_id, created_at)
                VALUES (\(bind: room), 'a', 0, 'standard', now())
                """).run()
            #expect(try await source.generation() == initial)
            try await sql.raw("""
                UPDATE \(unsafeRaw: schema).rooms SET last_event_at = now() WHERE room_id = \(bind: room)
                """).run()
            #expect(try await source.generation() == initial)
            await #expect(throws: TopologyTestRollback.self) {
                try await database.transaction { transaction in
                    let txSQL = try #require(transaction as? any SQLDatabase)
                    try await txSQL.raw("""
                        UPDATE \(unsafeRaw: schema).rooms
                        SET room_shard_id = 'b', owner_epoch = 1 WHERE room_id = \(bind: room)
                        """).run()
                    let changed = try await makeSource(transaction, schema).generation()
                    #expect(changed != initial)
                    throw TopologyTestRollback()
                }
            }
            #expect(try await source.generation() == initial)
            try await sql.raw("""
                UPDATE \(unsafeRaw: schema).rooms
                SET room_shard_id = 'b', owner_epoch = 1 WHERE room_id = \(bind: room)
                """).run()
            let changed = try await source.generation()
            #expect(changed != initial)
            try await sql.raw("DELETE FROM \(unsafeRaw: schema).rooms WHERE room_id = \(bind: room)").run()
            #expect(try await source.generation() != changed)
        }
    }

    @Test("import, truncate and deployment changes invalidate directory tokens")
    func resets() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let source = try makeSource(database, schema)
            let initial = try await source.generation()
            let configured = try makeSource(database, schema, identity: "different-store")
            #expect(try await configured.generation() != initial)
            try await sql.raw("""
                INSERT INTO \(unsafeRaw: schema).rooms
                    (room_id, room_shard_id, owner_epoch, capacity_profile_id, created_at)
                VALUES (\(bind: UUID()), 'b', 4, 'standard', now())
                """).run()
            let imported = try await source.generation()
            #expect(imported != initial)
            try await sql.raw("TRUNCATE \(unsafeRaw: schema).rooms CASCADE").run()
            #expect(try await source.generation() != imported)
        }
    }

    @Test("a missing fence fails closed for reads and route changes")
    func missingFence() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let source = try makeSource(database, schema)
            try await sql.raw("DELETE FROM \(unsafeRaw: schema).room_recovery_topology").run()
            await #expect(throws: RoomRecoveryReadError.corruptPersistence) {
                try await source.generation()
            }
            await #expect(throws: (any Error).self) {
                try await sql.raw("""
                    INSERT INTO \(unsafeRaw: schema).rooms
                        (room_id, room_shard_id, owner_epoch, capacity_profile_id, created_at)
                    VALUES (\(bind: UUID()), 'b', 1, 'standard', now())
                    """).run()
            }
        }
    }

    @Test("startup rejects a disabled routing invalidation trigger")
    func readinessFence() async throws {
        try await withUserEventDatabase { database, sql, schema in
            try await SchemaReadiness.verify(database: database, schema: schema)
            try await sql.raw("""
                ALTER TABLE \(unsafeRaw: schema).rooms
                DISABLE TRIGGER rooms_recovery_fence
                """).run()
            await #expect(throws: SchemaReadinessError.unavailableTable(schema + ".messages[direct-event-source]")) {
                try await SchemaReadiness.verify(database: database, schema: schema)
            }
        }
    }

    @Test("multi-shard merge clamps watermark to minimum hasMore shard so filtered rows never skip active rooms")
    func multiShardPaginationWatermarkDoesNotSkipRooms() throws {
        func roomID(_ suffix: String) throws -> RoomID {
            let uuid = try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000\(suffix)"))
            return RoomID(uuid: uuid)
        }
        func entry(_ id: RoomID) throws -> UserRoomDirectoryEntry {
            try .init(roomID: id, roomKind: .direct, viewerMembershipRevision: 1, ownerEpoch: 1)
        }

        let r0001 = try roomID("0001")
        let r0002 = try roomID("0002")
        let r0003 = try roomID("0003")
        let r0010 = try roomID("0010")

        // Page 1 (after: nil, limit: 3):
        // DB1 scanned up through 0002 (with 0002 filtered out) and still has more rows (0003).
        // DB2 returned 0010 and has no more rows.
        let page1DB1 = UserRoomDirectorySlice(entries: [try entry(r0001)], scannedThrough: r0002, hasMore: true)
        let page1DB2 = UserRoomDirectorySlice(entries: [try entry(r0010)], scannedThrough: r0010, hasMore: false)
        let mergedPage1 = PostgresRoomRecoveryTopology.mergeSlices([page1DB1, page1DB2], limit: 3)

        #expect(mergedPage1.entries.map(\.roomID) == [r0001])
        #expect(mergedPage1.scannedThrough == r0002)
        #expect(mergedPage1.hasMore)

        // Page 2 (after: 0002, limit: 3):
        // DB1 returns 0003; DB2 returns deferred 0010. Neither room is skipped.
        let page2DB1 = UserRoomDirectorySlice(entries: [try entry(r0003)], scannedThrough: r0003, hasMore: false)
        let page2DB2 = UserRoomDirectorySlice(entries: [try entry(r0010)], scannedThrough: r0010, hasMore: false)
        let mergedPage2 = PostgresRoomRecoveryTopology.mergeSlices([page2DB1, page2DB2], limit: 3)

        #expect(mergedPage2.entries.map(\.roomID) == [r0003, r0010])
        #expect(mergedPage2.scannedThrough == r0010)
        #expect(!mergedPage2.hasMore)
    }
}

private func makeSource(_ database: any Database, _ schema: String, identity: String = "store") throws -> PostgresRoomRecoveryTopology {
    try .init(database: database, schema: schema,
        shardID: "room-a", storeIdentity: identity)
}

private struct TopologyTestRollback: Error {}

private extension PostgresRoomRecoveryTopology {
    func generation() async throws -> String {
        try await snapshot(actorUserID: UserID(uuid: UUID()), after: nil, limit: 1).generation
    }
}
