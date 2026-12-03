import Foundation
import IMV2Core
@testable import IMV2ServerInfrastructure
import SQLKit
import Testing

struct PostgresV2FavoriteProjectionTests {
    @Test("跨设备账号快照按收藏 ID 重建，删除一份保留同源副本")
    func favoriteSnapshotRebuild() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let owner = UUID(), first = UUID(), second = UUID()
            let source = V2FavoriteSource(roomID: .init(uuid: UUID()), messageID: .init(uuid: UUID()), revision: 1)
            func item(_ id: UUID, at time: Int64) -> V2FavoriteSnapshot {
                .init(id: id, source: source, senderName: "发送者", sourceName: "已退出的群", text: "独立快照",
                      entities: [], attachments: [], messageTimeMS: 1, savedAtMS: time)
            }
            let snapshots = [item(first, at: 2), item(second, at: 3)]
            let changes = snapshots.map { V2FavoriteSnapshotChange(id: $0.id, snapshot: $0) }
                + [V2FavoriteSnapshotChange(id: first, snapshot: nil)]
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).user_sync_sequences VALUES (\(bind: owner),3)").run()
            for (i, change) in changes.enumerated() {
                let payload = String(decoding: try JSONEncoder().encode(change), as: UTF8.self)
                try await sql.raw("""
                    INSERT INTO \(unsafeRaw: schema).user_sync_log
                      (user_id,user_sync_sequence,source_event_id,projection_kind,payload,created_at)
                    VALUES(\(bind: owner),\(bind: i + 1),\(bind: UUID()),'favorite_snapshot',\(bind: payload)::jsonb,now())
                    """).run()
            }
            let report = try await PostgresV2UserProjectionWorker(database: database, schema: schema).runOnce()
            #expect(report.failedRecordCount == 0)
            struct Count: Decodable { let count: Int64 }
            let n = try await sql.raw("""
                SELECT count(*) FROM \(unsafeRaw: schema).user_projection_versions
                WHERE user_id=\(bind: owner) AND projection_kind='favorite_snapshot' AND scope_room_id IS NULL
                """).first(decoding: Count.self)
            #expect(n?.count == 2)
            struct Page: Decodable { let payload: Data }
            for base: Int64 in [2, 3] {
                let artifact = UUID(), now = Date()
                try await sql.raw("""
                    INSERT INTO \(unsafeRaw: schema).sync_snapshot_artifacts
                      (snapshot_id,user_id,base_user_sync_sequence,source_projected_sequence,schema_version,
                       capability_profile,state,rolling_digest,expires_at,created_at)
                    VALUES(\(bind: artifact),\(bind: owner),\(bind: base),3,30,'base','building',
                           \(bind: V2SnapshotV3Digest.initial(baseSequence: UInt64(base), capabilityProfile: "base")),
                           \(bind: now.addingTimeInterval(600)),\(bind: now))
                    """).run()
                let builder = PostgresV2SnapshotArtifactBuilder(database: database, schema: schema)
                _ = try await builder.runOnce(now: now)
                #expect(try await builder.runOnce(now: now).published)
                let bytes = try #require(try await sql.raw("""
                    SELECT payload FROM \(unsafeRaw: schema).sync_snapshot_pages WHERE snapshot_id=\(bind: artifact)
                    """).first(decoding: Page.self)).payload
                let items = try V2SnapshotProjectionV3Codec.decode(bytes).items
                let recovered = try items.map { item in
                    let change = try JSONDecoder().decode(V2FavoriteSnapshotChange.self, from: item.payload)
                    #expect(item.key.entityKey == change.id.uuidString)
                    return try #require(change.snapshot)
                }
                #expect(Set(recovered) == (base == 2 ? Set(snapshots) : [snapshots[1]]))
            }
        }
    }
}
