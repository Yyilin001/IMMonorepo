import IMV2ServerApplication
import IMV2ServerContracts
import FluentKit
import Foundation
import IMV2ActorContracts
import IMV2Core
import SQLKit

/// The scanner only wakes rooms with eligible work. Deletion rechecks the exact
/// timestamp, business predicates and local activation inside its transaction.
public actor PostgresV2RoomMaintenanceScanner: V2RoomMaintenanceScanning {
    private let database: any Database
    private let retention: PostgresV2RoomLogRetentionStore
    private var lastBookkeepingRoomID: UUID?

    public init(database: any Database) {
        self.database = database
        self.retention = .init(database: database)
    }

    public func retentionCandidates(limit: Int) async throws -> [RoomID] {
        try await retention.scanCandidateRoomIDs(limit: limit)
    }

    public func bookkeepingCandidates(limit: Int, now: Date, retention: TimeInterval,
                                      idempotencyRetention: TimeInterval) async throws -> [RoomID] {
        guard (1...1_000).contains(limit), retention.isFinite, retention > 0,
              idempotencyRetention.isFinite, idempotencyRetention >= V2IdempotencyPolicy.minimumServerRetention,
              let cutoff = v2PostgresPastTimestamp(now: now, interval: retention),
              let idempotencyCutoff = v2PostgresPastTimestamp(now: now, interval: idempotencyRetention)
        else { throw V2ControlPlaneHousekeepingError.invalidLimit }
        guard let sql = database as? any SQLDatabase else {
            throw V2ControlPlaneHousekeepingError.corruptPersistenceState
        }
        func page(after: UUID?) async throws -> [V2RoomMaintenanceScanRow] {
            let cursor: SQLQueryString = if let after { "AND target.room_id > \(bind: after)" } else { "" }
            // Each category has an existing cleanup timestamp index. Bound the number of
            // candidate rows from each index before grouping rooms across the categories.
            var candidates: SQLQueryString = """
                (SELECT target.room_id FROM im_v2.content_review_jobs AS target
                 WHERE target.state IN ('completed','superseded') AND target.completed_at <= \(bind: cutoff) \(cursor)
                 ORDER BY target.completed_at, target.message_id LIMIT \(bind: limit))
                """
            for descriptor in PostgresV2ControlPlaneHousekeepingStore.idempotencyTables where descriptor.roomOwned {
                candidates += """
                     UNION ALL (SELECT target.room_id FROM im_v2.\(unsafeRaw: descriptor.table) AS target
                     WHERE target.\(unsafeRaw: descriptor.timestamp) <= \(bind: idempotencyCutoff)
                     \(unsafeRaw: descriptor.additionalPredicate) \(cursor)
                     ORDER BY target.\(unsafeRaw: descriptor.timestamp) LIMIT \(bind: limit))
                    """
            }
            return try await sql.raw("""
                SELECT DISTINCT room_id FROM (\(candidates)) AS due
                ORDER BY room_id LIMIT \(bind: limit)
                """).all(decoding: V2RoomMaintenanceScanRow.self)
        }
        let cursor = lastBookkeepingRoomID
        var rows = try await page(after: cursor)
        if rows.isEmpty && cursor != nil { rows = try await page(after: nil) }
        lastBookkeepingRoomID = rows.last?.roomID
        return rows.map { RoomID(uuid: $0.roomID) }
    }

}

private struct V2RoomMaintenanceScanRow: Decodable {
    let roomID: UUID
    enum CodingKeys: String, CodingKey { case roomID = "room_id" }
}
