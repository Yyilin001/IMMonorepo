import Foundation
import GRDB

/// A per-account reader, independent of the byte owner and transfer updates.
/// Serialize the occasional page walk and cache both successful and unavailable
/// measurements so opening two storage views cannot trigger duplicate scans.
actor ResourceIndexStorageMeter {
    private let journal: ResourceFileJournal
    private var sample: (expires: ContinuousClock.Instant, bytes: Int64?)?

    init(journal: ResourceFileJournal) {
        self.journal = journal
    }

    func read(at now: ContinuousClock.Instant = .now) -> Int64? {
        if let sample, now < sample.expires { return sample.bytes }
        guard !Task.isCancelled else { return nil }
        let bytes = try? journal.databasePool.read { db in
            try Int64.fetchOne(db, sql: Self.measurementSQL)
        }
        sample = (now.advanced(by: .seconds(30)), bytes)
        return bytes
    }

    // Resolve indexes by owning table, including implicit UNIQUE and PRIMARY
    // KEY indexes and the active projection bank. Keep mixed text send_intents,
    // message history, other search indexes, WAL and free pages out of this sum.
    // The outer join binds dbstat.name to one B-tree per schema row and keeps
    // an incomplete measurement unknown. aggregate=1 includes overflow pages.
    private static let measurementSQL = """
        SELECT CASE WHEN COUNT(*) = COUNT(stat.pgsize) THEN SUM(stat.pgsize) END
        FROM main.sqlite_schema AS object
        LEFT JOIN dbstat('main') AS stat ON stat.name = object.name AND stat.aggregate = 1
        WHERE object.type IN ('table','index') AND object.rootpage > 0
          AND object.tbl_name IN (
            'resource_entries','resource_references','resource_projection_index_jobs',
            'resource_query_checkpoints','resource_variants','resource_retention_intents',
            'resource_files','resource_file_consumers','resource_file_pins',
            'resource_file_operations','resource_cached_versions','resource_local_assets',
            'resource_transfer_jobs','resource_upload_part_receipts','resource_preview_jobs',
            'resource_import_jobs','resource_download_jobs','resource_transfer_staging',
            'resource_background_upload_sources','background_transfer_session','background_transfer_tasks',
            'send_intent_dependencies','send_intent_import_dependencies'
          )
        """
}
