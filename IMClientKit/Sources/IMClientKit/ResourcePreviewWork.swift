import Foundation
import GRDB
import IMCore

protocol ResourcePreviewUploading: Sendable {
    func uploadPreview(_ slot: ResourcePreviewSlot, previews: ResourceClientPreviews,
                       manifest: ResourcePreviewManifest, session: ResourceUploadSession) async throws
}

struct ResourcePreviewWork: Sendable {
    let job: ResourceTransferJob
    let slot: ResourcePreviewSlot
    let attempt: Int
}

protocol MultipartPlanning: Sendable {
    func multipartTargets(_ session: ResourceUploadSession, numbers: [Int]) async throws -> [ResourceTransferPlan]
}

enum ResourceByteBudget {
    // A 60s idle timer still applies at URLSession. Allow sustained transfers
    // down to 64 KiB/s, capped independently by the enclosing grant's expiry.
    static func duration(_ bytes: Int64) -> TimeInterval {
        min(900, max(60, 20 + Double(bytes) / 65_536))
    }

    /// Consecutive plans in a batch usually expire together. Measure the
    /// previous PUT so a slow link can renew before sending another part.
    static func canStartNextPart(bytes: Int64, remaining: TimeInterval,
                                previous: (bytes: Int64, seconds: TimeInterval)?) -> Bool {
        guard let previous, previous.bytes > 0 else { return remaining > 0 }
        let estimate = max(0, previous.seconds) * Double(bytes) / Double(previous.bytes)
        return remaining > estimate + 2
    }
}

extension GRDBLocalSyncStore {
    private static let previewWork = """
        FROM resource_preview_jobs p JOIN resource_transfer_jobs t ON t.job_id=p.job_id
        WHERE t.stage='ready' AND t.cancellation_requested=0 AND p.completed=0 AND p.attempts<5
        """

    func nextPreviewAttempt() throws -> Date? {
        try databasePool.read { db in
            try Double.fetchOne(db, sql: "SELECT min(p.retry_at) " + Self.previewWork).map(Date.init(timeIntervalSince1970:))
        }
    }

    func claimPreview(now: Date) throws -> ResourcePreviewWork? {
        try databasePool.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT p.job_id,p.slot,p.attempts " + Self.previewWork +
                " AND p.retry_at<=? ORDER BY p.retry_at,p.job_id,p.slot DESC LIMIT 1", arguments: [now.timeIntervalSince1970])
            else { return nil }
            let key: String = row["job_id"]
            let attempts: Int = row["attempts"]
            guard let id = UUID(uuidString: key), let slot = ResourcePreviewSlot(rawValue: row["slot"]),
                  let job = try Self.readResourceTransfer(id, db: db)
            else { throw ResourceJournalError.invalidRecord }
            // Charge before I/O. No signed target is needed to resume a lost submission.
            try db.execute(sql: """
                UPDATE resource_preview_jobs SET attempts=attempts+1, retry_at=? WHERE job_id=? AND slot=?
                """, arguments: [now.addingTimeInterval(120).timeIntervalSince1970, key, slot.rawValue])
            return ResourcePreviewWork(job: job, slot: slot, attempt: attempts + 1)
        }
    }

    func finishPreview(_ work: ResourcePreviewWork, completed: Bool, retryAt: Date) throws {
        try databasePool.write { db in
            try db.execute(sql: """
                UPDATE resource_preview_jobs SET completed=?, retry_at=?
                WHERE job_id=? AND slot=? AND attempts=? AND completed=0
                """, arguments: [completed, retryAt.timeIntervalSince1970, work.job.id.uuidString, work.slot.rawValue, work.attempt])
        }
    }
}
