import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import SQLKit

/// 清理终态房间任务和操作。控制工作器排除这些表，
/// 因此每项删除都只有一个物理所有者。
public struct PostgresRoomBookkeepingStore: Sendable {
    private let database: any Database
    private let timeouts: RoomActivationSQLTimeouts

    public init(database: any Database, timeouts: RoomActivationSQLTimeouts = .default) {
        self.database = database
        self.timeouts = timeouts
    }

    public func purge(token: RoomActivationToken, now: Date,
                      retention: TimeInterval, idempotencyRetention: TimeInterval,
                      rowLimit: Int) async throws -> ActorRoomBookkeepingPurgeResultWire {
        let tables = PostgresControlPlaneHousekeepingStore.idempotencyTables.filter(\.roomOwned)
        let categoryCount = tables.count + 1
        guard categoryCount <= rowLimit, rowLimit <= 10_000,
              retention.isFinite, retention > 0,
              idempotencyRetention.isFinite,
              idempotencyRetention >= IdempotencyPolicy.minimumServerRetention,
              let cutoff = postgresPastTimestamp(now: now, interval: retention),
              let idempotencyCutoff = postgresPastTimestamp(now: now, interval: idempotencyRetention),
              let roomID = token.roomID.uuidValue else {
            throw ControlPlaneHousekeepingError.invalidLimit
        }
        let attempt = RoomTransactionAttempt()
        do {
            return try await withRoomScopedTransaction(database: database, timeouts: timeouts) { transaction in
                try await attempt.body {
                    guard let sql = transaction as? any SQLDatabase else {
                        throw ControlPlaneHousekeepingError.corruptPersistenceState
                    }
                    try await requireRoomActivations(tokens: [token], sql: sql, timeouts: timeouts)
                    var budget = ControlHousekeepingDeletionBudget(total: rowLimit,
                        categoryCount: categoryCount, rotation: 0)
                    let reviewLimit = budget.take()
                    let reviews = try await sql.raw("""
                        WITH candidates AS (
                            SELECT job.ctid FROM im.content_review_jobs AS job
                            WHERE job.room_id = \(bind: roomID)
                              AND job.state IN ('completed', 'superseded')
                              AND job.completed_at <= \(bind: cutoff)
                            ORDER BY job.completed_at, job.message_id
                            LIMIT \(bind: reviewLimit)
                            FOR UPDATE OF job SKIP LOCKED
                        )
                        DELETE FROM im.content_review_jobs AS job
                        USING candidates WHERE job.ctid = candidates.ctid
                        RETURNING 1 AS value
                        """).all(decoding: RoomHousekeepingDeletedRow.self).count
                    var operations = 0
                    for descriptor in tables {
                        let limit = budget.take()
                        operations += try await sql.raw("""
                            WITH candidates AS (
                                SELECT target.ctid
                                FROM im.\(unsafeRaw: descriptor.table) AS target
                                WHERE target.room_id = \(bind: roomID)
                                  AND target.\(unsafeRaw: descriptor.timestamp) <= \(bind: idempotencyCutoff)
                                  \(unsafeRaw: descriptor.additionalPredicate)
                                ORDER BY target.\(unsafeRaw: descriptor.timestamp), target.ctid
                                LIMIT \(bind: limit)
                                FOR UPDATE OF target SKIP LOCKED
                            )
                            DELETE FROM im.\(unsafeRaw: descriptor.table) AS target
                            USING candidates WHERE target.ctid = candidates.ctid
                            RETURNING 1 AS value
                            """).all(decoding: RoomHousekeepingDeletedRow.self).count
                    }
                    return .init(deletedReviewJobs: reviews, deletedOperationRows: operations)
                }
            }
        } catch { throw error }
    }
}

private struct RoomHousekeepingDeletedRow: Decodable { let value: Int }
