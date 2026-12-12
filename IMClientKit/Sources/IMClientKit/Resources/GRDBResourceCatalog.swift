import Foundation
import GRDB
import IMCore

extension GRDBLocalSyncStore {
    static let resourceCatalogSchemaSQL = """
        CREATE TABLE resource_files (
            file_id TEXT PRIMARY KEY,
            checksum TEXT NOT NULL CHECK(length(checksum)=64),
            byte_count INTEGER NOT NULL CHECK(byte_count>0),
            allocated_bytes INTEGER NOT NULL CHECK(allocated_bytes>=0),
            retention TEXT NOT NULL CHECK(retention IN ('cache','retained','original')),
            publication_class TEXT CHECK(publication_class IN ('cache','retained','original')),
            storage TEXT NOT NULL DEFAULT 'persistent' CHECK(storage IN ('persistent','cache')),
            state TEXT NOT NULL CHECK(state IN ('publishing','published','retiring','missing','invalid')),
            last_access_at REAL NOT NULL CHECK(last_access_at>=0),
            CHECK(state<>'publishing' OR publication_class IS NOT NULL)
        );
        CREATE INDEX resource_files_eviction ON resource_files(last_access_at,file_id)
            WHERE retention='cache' AND state='published';
        CREATE INDEX resource_files_content ON resource_files(checksum,byte_count);
        CREATE INDEX resource_files_placement ON resource_files(file_id)
            WHERE state='published' AND ((retention='cache' AND storage='persistent') OR (retention<>'cache' AND storage='cache'));
        CREATE TABLE resource_file_consumers (
            consumer_id TEXT NOT NULL, file_id TEXT NOT NULL REFERENCES resource_files(file_id),
            kind TEXT NOT NULL CHECK(kind IN ('hold','selection','upload','profileIntent','manualOriginal')),
            PRIMARY KEY(kind,consumer_id,file_id)
        );
        CREATE INDEX resource_file_consumers_file ON resource_file_consumers(file_id);
        CREATE TABLE resource_file_pins (
            file_id TEXT PRIMARY KEY REFERENCES resource_files(file_id) ON DELETE CASCADE
        );
        CREATE TABLE resource_file_operations (
            file_id TEXT PRIMARY KEY REFERENCES resource_files(file_id),
            kind TEXT NOT NULL CHECK(kind IN ('publish','delete','relocate')),
            source_storage TEXT CHECK(source_storage IN ('persistent','cache')),
            target_storage TEXT CHECK(target_storage IN ('persistent','cache')),
            CHECK((kind='relocate' AND source_storage IS NOT NULL AND target_storage IS NOT NULL AND source_storage<>target_storage)
                OR (kind<>'relocate' AND source_storage IS NULL AND target_storage IS NULL))
        );
        CREATE TABLE resource_cached_versions(
            identity TEXT PRIMARY KEY,family TEXT NOT NULL,media_id TEXT NOT NULL,
            file_id TEXT NOT NULL REFERENCES resource_files(file_id) ON DELETE CASCADE
        );
        CREATE INDEX resource_cached_versions_media ON resource_cached_versions(media_id,file_id);
        CREATE TABLE resource_transfer_staging(
            staging_id TEXT PRIMARY KEY,identity TEXT NOT NULL UNIQUE,
            byte_count INTEGER NOT NULL CHECK(byte_count>0 AND byte_count<=\(Int64.max / 8)),
            publication_bytes INTEGER NOT NULL CHECK(publication_bytes=0 OR publication_bytes=byte_count),
            location TEXT NOT NULL CHECK(location IN ('foreground','backgroundDownload')),
            session_id TEXT, mapping_id TEXT UNIQUE,
            updated_at REAL NOT NULL,
            CHECK((location='foreground' AND session_id IS NULL AND mapping_id IS NULL)
                OR (location='backgroundDownload' AND session_id IS NOT NULL AND mapping_id IS NOT NULL))
        );
        """

    /// Shares the account writer and transaction domain, never a second database.
    public func resourceFileJournal() -> ResourceFileJournal {
        ResourceFileJournal(databasePool: databasePool)
    }
}

/// Synchronous journal calls execute on the file-owner actor. No file I/O occurs
/// inside SQLite transactions, and runtime borrow counts never enter the database.
public struct ResourceFileJournal: Sendable {
    let databasePool: DatabasePool

    func records() throws -> [ResourceFileRecord] {
        try databasePool.read { db in
            try Row.fetchAll(db, sql: Self.fileSelectSQL + " ORDER BY last_access_at,file_id").map(Self.decode)
        }
    }

    func record(_ id: LocalResourceFileID) throws -> ResourceFileRecord? {
        try databasePool.read { db in
            let statement = try db.cachedStatement(sql: Self.fileSelectSQL + " WHERE file_id=?")
            return try Row.fetchOne(statement, arguments: [id.value.uuidString]).map(Self.decode)
        }
    }

    enum LastLeaseAction { case none, retire, reconcile }

    /// A plain read normally has no pending work. Check this file by primary
    /// key before considering a full placement sweep.
    func lastLeaseAction(_ id: LocalResourceFileID) throws -> LastLeaseAction {
        try databasePool.read { db in
            let statement = try db.cachedStatement(sql: """
                SELECT f.state, ((f.retention='cache') <> (f.storage='cache')
                    OR EXISTS(SELECT 1 FROM resource_file_operations o
                        WHERE o.file_id=f.file_id AND o.kind='relocate')) AS needs_placement
                FROM resource_files f WHERE f.file_id=?
                """)
            guard let row = try Row.fetchOne(statement, arguments: [id.value.uuidString]) else { return .none }
            if row["state"] as String == ResourceFileState.retiring.rawValue { return .retire }
            return row["needs_placement"] as Bool ? .reconcile : .none
        }
    }

    func placementCandidates() throws -> [ResourceFileRecord] {
        try databasePool.read { db in
            try Row.fetchAll(db, sql: Self.fileSelectSQL + " " + """
                WHERE state='published' AND ((retention='cache' AND storage='persistent') OR (retention<>'cache' AND storage='cache'))
                ORDER BY file_id LIMIT 128
                """).map(Self.decode)
        }
    }

    func relocations() throws -> [ResourceFileRelocation] {
        try databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM resource_file_operations WHERE kind='relocate' ORDER BY file_id LIMIT 128").map { row in
                guard let id = UUID(uuidString: row["file_id"]),
                      let source = ResourceFileStorage(rawValue: row["source_storage"]),
                      let target = ResourceFileStorage(rawValue: row["target_storage"]) else { throw ResourceStorageError.invalidRecord }
                return .init(fileID: .init(id), source: source, target: target)
            }
        }
    }

    func beginRelocation(_ operation: ResourceFileRelocation) throws {
        try databasePool.write { db in
            guard operation.source != operation.target,
                  try String.fetchOne(db, sql: "SELECT storage FROM resource_files WHERE file_id=? AND state='published'", arguments: [operation.fileID.value.uuidString]) == operation.source.rawValue else {
                throw ResourceStorageError.conflict
            }
            try db.execute(sql: """
                INSERT INTO resource_file_operations(file_id,kind,source_storage,target_storage) VALUES(?,'relocate',?,?)
                ON CONFLICT(file_id) DO UPDATE SET kind='relocate',source_storage=excluded.source_storage,target_storage=excluded.target_storage
                """, arguments: [operation.fileID.value.uuidString,operation.source.rawValue,operation.target.rawValue])
        }
    }

    func commitRelocation(_ operation: ResourceFileRelocation) throws {
        try databasePool.write { db in
            try db.execute(sql: """
                UPDATE resource_files SET storage=? WHERE file_id=? AND state='published' AND storage IN (?,?)
                  AND EXISTS(SELECT 1 FROM resource_file_operations WHERE file_id=? AND kind='relocate' AND source_storage=? AND target_storage=?)
                """, arguments: [operation.target.rawValue,operation.fileID.value.uuidString,operation.source.rawValue,operation.target.rawValue,
                    operation.fileID.value.uuidString,operation.source.rawValue,operation.target.rawValue])
            guard db.changesCount == 1 else { throw ResourceStorageError.conflict }
        }
    }

    func finishRelocation(_ operation: ResourceFileRelocation) throws {
        try databasePool.write { db in
            try db.execute(sql: "DELETE FROM resource_file_operations WHERE file_id=? AND kind='relocate' AND source_storage=? AND target_storage=?",
                arguments: [operation.fileID.value.uuidString,operation.source.rawValue,operation.target.rawValue])
        }
    }

    func matchingFile(checksum: ResourceChecksum, byteCount: Int64) throws -> ResourceFileRecord? {
        try databasePool.read { db in
            try Row.fetchOne(db, sql: Self.fileSelectSQL + " WHERE checksum=? AND byte_count=? AND state='published' ORDER BY file_id LIMIT 1",
                arguments: [checksum.value,byteCount]).map(Self.decode)
        }
    }

    func stagingReservations() throws -> [ResourceTemporaryReservationRecord] {
        try databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM resource_transfer_staging ORDER BY updated_at,staging_id").map { row in
                let bytes: Int64 = row["byte_count"], publication: Int64 = row["publication_bytes"]
                guard let id = UUID(uuidString: row["staging_id"]), bytes > 0, bytes <= Int64.max / 8,
                      publication == 0 || publication == bytes else { throw ResourceStorageError.invalidRecord }
                let location: ResourceTemporaryReservationRecord.Location
                if row["location"] as String == "foreground" { location = .foreground }
                else {
                    guard let session = UUID(uuidString: row["session_id"]), let mapping = UUID(uuidString: row["mapping_id"]) else { throw ResourceStorageError.invalidRecord }
                    location = .backgroundDownload(session: session, mapping: mapping)
                }
                return .init(id: id, identity: row["identity"], bytes: bytes, publicationBytes: publication, location: location)
            }
        }
    }

    func addStaging(id: UUID, identity: String, bytes: Int64, publicationBytes: Int64,
                    location: ResourceTemporaryReservationRecord.Location = .foreground, now: Date) throws {
        try databasePool.write { db in
            let session: String?, mapping: String?, kind: String
            switch location {
            case .foreground: kind = "foreground"; session = nil; mapping = nil
            case .backgroundDownload(let value, let id): kind = "backgroundDownload"; session = value.uuidString; mapping = id.uuidString
            }
            try db.execute(sql: "INSERT INTO resource_transfer_staging(staging_id,identity,byte_count,publication_bytes,location,session_id,mapping_id,updated_at) VALUES(?,?,?,?,?,?,?,?)",
                arguments: [id.uuidString,identity,bytes,publicationBytes,kind,session,mapping,now.timeIntervalSince1970])
        }
    }

    func updatePublicationReservation(_ id: UUID, bytes: Int64) throws {
        try databasePool.write { db in
            try db.execute(sql: "UPDATE resource_transfer_staging SET publication_bytes=? WHERE staging_id=?", arguments: [bytes,id.uuidString])
            guard db.changesCount == 1 else { throw ResourceStorageError.conflict }
        }
    }

    func publicationCredit(_ id: UUID, bytes: Int64) throws -> Int64 {
        try databasePool.read { db in try Self.publicationCredit(id, bytes: bytes, db: db) }
    }

    private static func publicationCredit(_ id: UUID, bytes: Int64, db: Database) throws -> Int64 {
        guard let credit = try Int64.fetchOne(db, sql: "SELECT publication_bytes FROM resource_transfer_staging WHERE staging_id=? AND byte_count=?",
            arguments: [id.uuidString,bytes]), credit == bytes else { throw ResourceStorageError.conflict }
        return credit
    }

    func removeStaging(_ id: UUID) throws {
        try databasePool.write { try $0.execute(sql: "DELETE FROM resource_transfer_staging WHERE staging_id=?", arguments: [id.uuidString]) }
    }

    func cacheFile(identity: String) throws -> LocalResourceFileID? {
        try databasePool.read { db in
            guard let value = try String.fetchOne(db, sql: "SELECT file_id FROM resource_cached_versions WHERE identity=?", arguments: [identity]),
                  let uuid = UUID(uuidString: value) else { return nil }
            return .init(uuid)
        }
    }

    func cachedOriginalWithoutMessage(mediaID: MediaID) throws -> ResourceFileRecord? {
        let family = Self.messageDownloadFamily(mediaID: mediaID, roomID: nil)
        return try databasePool.read { db in
            try Row.fetchOne(db, sql: Self.fileSelectSQL + """

                WHERE f.state='published' AND f.file_id IN
                    (SELECT file_id FROM resource_cached_versions WHERE media_id=? AND family=?)
                LIMIT 1
                """, arguments: [mediaID.rawValue, family]).map(Self.decode)
        }
    }

    static func messageDownloadFamily(mediaID: MediaID, roomID: RoomID?) -> String {
        roomID.map { "message:\($0.rawValue):\(mediaID.rawValue)" } ?? "message:\(mediaID.rawValue)"
    }

    static func previewFamily(mediaID: MediaID, roomID: RoomID, size: MediaImagePreviewSize) -> String {
        "preview:\(roomID.rawValue):\(mediaID.rawValue):\(size.rawValue)"
    }

    static func favoriteFamily(mediaID: MediaID, favoriteID: UUID) -> String {
        "favorite:\(favoriteID.uuidString):\(mediaID.rawValue)"
    }

    /// On a cold start inspect both preview sizes under one source check.
    /// The returned generation belongs to that same SQLite snapshot.
    func localPreview(mediaID: MediaID, message: MediaMessageLocation, preferred: MediaImagePreviewSize,
                      alternate: MediaImagePreviewSize?) throws -> (file: ResourceFileRecord, size: MediaImagePreviewSize, generation: Data)? {
        try databasePool.read { db in
            switch try Self.messageAccess(message, mediaID: mediaID, db: db) {
            case .denied: throw ResourceStorageError.unavailable
            case .unresolved: return nil
            case .visible: break
            }
            let statement = try db.cachedStatement(sql: Self.fileSelectSQL + """

                JOIN resource_cached_versions c ON c.file_id=f.file_id
                WHERE c.media_id=? AND c.family=? AND f.state='published'
                    AND EXISTS(SELECT 1 FROM resource_variants v WHERE v.home_kind='room' AND v.home_id=?
                        AND v.media_id=c.media_id AND v.variant_kind='derived' AND v.file_id=f.file_id
                        AND v.checksum=f.checksum AND v.byte_count=f.byte_count)
                LIMIT 1
                """)
            for case let size? in [preferred, alternate] {
                let family = Self.previewFamily(mediaID: mediaID, roomID: message.roomID, size: size)
                if let row = try Row.fetchOne(statement, arguments: [mediaID.rawValue, family, message.roomID.rawValue]) {
                    return try (Self.decode(row), size, Self.accessGeneration(db))
                }
            }
            return nil
        }
    }

    /// The family identifies a rendition, never the message entitled to show it.
    /// Check the exact source and published file in the same database snapshot.
    func localMessageFile(mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize? = nil) throws -> ResourceFileRecord? {
        if let size { return try localPreview(mediaID: mediaID, message: message, preferred: size, alternate: nil)?.file }
        return try databasePool.read { db in
            switch try Self.messageAccess(message, mediaID: mediaID, db: db) {
            case .denied: throw ResourceStorageError.unavailable
            case .unresolved: return nil
            case .visible: break
            }
            // Immutable original metadata also identifies bytes published by a
            // local upload or another source, even before a download job binds.
            let statement = try db.cachedStatement(sql: Self.fileSelectSQL + """

                JOIN resource_variants v ON v.checksum=f.checksum AND v.byte_count=f.byte_count
                WHERE v.home_kind='room' AND v.home_id=? AND v.media_id=?
                    AND v.variant_kind='original' AND v.variant_id='' AND v.version=1 AND f.state='published'
                ORDER BY f.file_id LIMIT 1
                """)
            return try Row.fetchOne(statement, arguments: [message.roomID.rawValue, mediaID.rawValue]).map(Self.decode)
        }
    }

    func localFavoriteFile(mediaID: MediaID, favoriteID: UUID) throws -> ResourceFileRecord? {
        let family = Self.favoriteFamily(mediaID: mediaID, favoriteID: favoriteID)
        return try databasePool.read { db in
            let statement = try db.cachedStatement(sql: Self.fileSelectSQL + """

                JOIN resource_cached_versions c ON c.file_id=f.file_id
                WHERE c.media_id=? AND c.family=? AND f.state='published' LIMIT 1
                """)
            let file = try Row.fetchOne(statement, arguments: [mediaID.rawValue, family]).map(Self.decode)
            try Self.requireFavoriteAccess(favoriteID, mediaID: mediaID, bytes: file?.byteCount, db: db)
            return file
        }
    }

    static func publishedMessageOriginal(mediaID: MediaID, message: MediaMessageLocation, db: Database) throws -> ResourceFileRecord? {
        let family = messageDownloadFamily(mediaID: mediaID, roomID: message.roomID)
        // A transfer can finish after publishing bytes but before binding them to the cache family.
        return try Row.fetchOne(db, sql: fileSelectSQL + """

            WHERE f.state='published' AND (
                f.file_id IN (SELECT file_id FROM resource_cached_versions WHERE media_id=? AND family=?)
                OR EXISTS (SELECT 1 FROM resource_download_jobs j
                    WHERE j.room_id=? AND j.message_id=? AND j.media_id=? AND j.state='completed'
                      AND j.sha256=f.checksum AND j.byte_count=f.byte_count)
            )
            ORDER BY f.last_access_at DESC, f.file_id LIMIT 1
            """, arguments: [mediaID.rawValue, family, message.roomID.rawValue, message.messageID.rawValue, mediaID.rawValue]).map(decode)
    }

    func bindCache(identity: String, family: String, mediaID: MediaID, fileID: LocalResourceFileID,
                   variant: ResourceVariantDescriptor? = nil) throws -> [LocalResourceFileID] {
        guard !identity.isEmpty, identity.utf8.count <= 1024 else { throw ResourceStorageError.invalidRecord }
        return try databasePool.write { db in
            guard try String.fetchOne(db, sql: "SELECT state FROM resource_files WHERE file_id=?", arguments: [fileID.value.uuidString]) == "published" else { throw ResourceStorageError.unavailable }
            if let variant { try GRDBLocalSyncStore.bindResourceVariant(variant, fileID: fileID, db: db) }
            let previous = try String.fetchAll(db, sql: "SELECT DISTINCT file_id FROM resource_cached_versions WHERE family=? AND identity<>?", arguments: [family,identity])
            try db.execute(sql: "DELETE FROM resource_cached_versions WHERE family=? AND identity<>?", arguments: [family,identity])
            try db.execute(sql: "INSERT INTO resource_cached_versions(identity,family,media_id,file_id) VALUES(?,?,?,?) ON CONFLICT(identity) DO UPDATE SET family=excluded.family,media_id=excluded.media_id,file_id=excluded.file_id",
                arguments: [identity,family,mediaID.rawValue,fileID.value.uuidString])
            return try previous.map {
                guard let uuid = UUID(uuidString: $0) else { throw ResourceStorageError.invalidRecord }
                return LocalResourceFileID(uuid)
            }
        }
    }

    func cachedFiles(mediaID: MediaID) throws -> [LocalResourceFileID] {
        try databasePool.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT file_id FROM resource_cached_versions WHERE media_id=?", arguments: [mediaID.rawValue]).map {
                guard let id = UUID(uuidString: $0) else { throw ResourceStorageError.invalidRecord }
                return .init(id)
            }
        }
    }

    /// Classify physical payloads once. A file shared with any non-avatar
    /// consumer stays in the ordinary cache category, never both categories.
    func avatarOnlyCacheFiles() throws -> Set<LocalResourceFileID> {
        try databasePool.read { db in
            try Set(String.fetchAll(db, sql: """
                SELECT file_id FROM resource_cached_versions GROUP BY file_id
                HAVING SUM(CASE WHEN substr(family,1,7)='avatar:' THEN 0 ELSE 1 END)=0
                """).map {
                    guard let id = UUID(uuidString: $0) else { throw ResourceStorageError.invalidRecord }
                    return LocalResourceFileID(id)
                })
        }
    }

    func removeCacheBindings(mediaID: MediaID) throws {
        try databasePool.write { try $0.execute(sql: "DELETE FROM resource_cached_versions WHERE media_id=?", arguments: [mediaID.rawValue]) }
    }

    func hasCacheBindings(fileID: LocalResourceFileID) throws -> Bool {
        try databasePool.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM resource_cached_versions WHERE file_id=?)", arguments: [fileID.value.uuidString]) ?? false }
    }

    func currentAccessGeneration() throws -> Data {
        try databasePool.read { try Self.accessGeneration($0) }
    }

    private static func accessGeneration(_ db: Database) throws -> Data {
        let statement = try db.cachedStatement(sql: "SELECT token FROM resource_access_generation WHERE singleton=1")
        guard let token = try Data.fetchOne(statement), token.count == 16 else { throw ResourceStorageError.invalidRecord }
        return token
    }

    func requireFavoriteAccess(_ id: UUID, mediaID: MediaID, bytes: Int64? = nil) throws {
        try databasePool.read { try Self.requireFavoriteAccess(id, mediaID: mediaID, bytes: bytes, db: $0) }
    }

    private static func requireFavoriteAccess(_ id: UUID, mediaID: MediaID, bytes: Int64?, db: Database) throws {
        guard let favorite = try GRDBLocalSyncStore.favorite(id: id, db: db),
              favorite.state == .saved, favorite.snapshot.id == id,
              favorite.snapshot.attachments.contains(where: {
                  $0.mediaID == mediaID && (bytes == nil || $0.byteCount == bytes)
              }) else { throw ResourceStorageError.unavailable }
        // A saved snapshot is independent of room membership and message
        // visibility, but cannot restore media explicitly rejected in its home.
        let rejected = try db.cachedStatement(sql: """
            SELECT EXISTS(SELECT 1 FROM resource_entries
                WHERE home_kind='room' AND home_id=? AND media_id=? AND state='rejected')
            """)
        guard try Bool.fetchOne(rejected, arguments: [favorite.snapshot.source.roomID.rawValue,mediaID.rawValue]) == false
        else { throw ResourceStorageError.unavailable }
    }

    func requireMessageAccess(_ message: MediaMessageLocation?, mediaID: MediaID, requireVisible: Bool = false) throws {
        guard let message else {
            if requireVisible { throw ResourceStorageError.unavailable }
            return
        }
        try databasePool.read { db in
            let access = try Self.messageAccess(message, mediaID: mediaID, db: db)
            guard access != .denied, !requireVisible || access == .visible else { throw ResourceStorageError.unavailable }
        }
    }

    func beginPublication(id: LocalResourceFileID, checksum: ResourceChecksum, bytes: Int64,
                          retention: ResourceFileRetention, storage: ResourceFileStorage = .persistent,
                          publicationClass: ResourceFileRetention, policy: ResourceStoragePolicy,
                          reservation: UUID? = nil, now: Date) throws {
        guard bytes > 0, now.timeIntervalSince1970.isFinite, now.timeIntervalSince1970 >= 0 else {
            throw ResourceStorageError.invalidRecord
        }
        try databasePool.write { db in
            let reserved = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(MAX(byte_count,allocated_bytes)),0) FROM resource_files WHERE state<>'missing'") ?? 0
            let credit = try reservation.map { try Self.publicationCredit($0, bytes: bytes, db: db) } ?? 0
            let temporary = try Self.temporaryReservedBytes(db: db)
            let addition = bytes - credit
            if addition > 0, let maximum = policy.maximumManagedBytes {
                guard addition <= maximum, temporary <= maximum - addition, reserved <= maximum - addition - temporary else { throw ResourceStorageError.capacityExceeded }
            }
            let category = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(MAX(byte_count,allocated_bytes)),0) FROM resource_files WHERE state<>'missing' AND CASE WHEN state='publishing' THEN publication_class ELSE retention END=?", arguments: [publicationClass.rawValue]) ?? 0
            let limit: Int64?
            switch publicationClass { case .cache: limit = policy.maximumCacheBytes; case .original: limit = policy.maximumOriginalBytes; case .retained: limit = nil }
            if let limit { guard bytes <= limit, category <= limit - bytes else { throw ResourceStorageError.capacityExceeded } }
            if let reservation {
                // Transfer the held future-copy credit to the file row in the
                // same transaction. No gap and no double charging the peak.
                try db.execute(sql: "UPDATE resource_transfer_staging SET publication_bytes=0 WHERE staging_id=?", arguments: [reservation.uuidString])
            }
            try db.execute(sql: """
                INSERT INTO resource_files(file_id,checksum,byte_count,allocated_bytes,retention,publication_class,storage,state,last_access_at)
                VALUES(?,?,?,0,?,?,?,'publishing',?)
                """, arguments: [id.value.uuidString, checksum.value, bytes, retention.rawValue, publicationClass.rawValue, storage.rawValue, now.timeIntervalSince1970])
            try db.execute(sql: "INSERT INTO resource_file_operations(file_id,kind) VALUES(?,'publish')", arguments: [id.value.uuidString])
        }
    }

    func finishPublication(_ id: LocalResourceFileID, allocatedBytes: Int64) throws {
        guard allocatedBytes >= 0 else { throw ResourceStorageError.invalidRecord }
        try databasePool.write { db in
            let publication = try Row.fetchOne(db, sql: "SELECT publication_class,checksum,byte_count FROM resource_files WHERE file_id=? AND state='publishing'", arguments: [id.value.uuidString])
            // Adopt verified bytes even if allocation rounding or a lower new
            // policy creates an overage. Recovery must not strand the only good
            // original; subsequent admissions account for the measured debt.
            try db.execute(sql: "UPDATE resource_files SET state='published',allocated_bytes=?,publication_class=NULL WHERE file_id=? AND state='publishing'", arguments: [allocatedBytes,id.value.uuidString])
            guard db.changesCount == 1 else { throw ResourceStorageError.conflict }
            try db.execute(sql: "DELETE FROM resource_file_operations WHERE file_id=? AND kind='publish'", arguments: [id.value.uuidString])
            switch try String.fetchOne(db, sql: "SELECT retention FROM resource_files WHERE file_id=?", arguments: [id.value.uuidString]) {
            case "original":
                try db.execute(sql: "INSERT INTO resource_file_consumers(consumer_id,file_id,kind) VALUES(?,?,'manualOriginal')",
                    arguments: [id.value.uuidString,id.value.uuidString])
            case "retained":
                try db.execute(sql: "INSERT INTO resource_file_pins(file_id) VALUES(?)", arguments: [id.value.uuidString])
            default: break
            }
            if let publication, publication["publication_class"] as String? == "retained" {
                // Recovery performs the same logical handoff as a live
                // download. Never expose retained publication as disposable
                // cache between finalization and variant binding.
                try Self.bindRetainedBytes(fileID: id, checksum: .init(value: publication["checksum"]),
                    byteCount: publication["byte_count"], db: db)
            }
        }
    }

    package func accountID() throws -> UserID {
        try databasePool.read { db in
            guard let value = try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton=1") else {
                throw ResourceStorageError.invalidRecord
            }
            return try UserID(value)
        }
    }

    func discardUnpublished(_ id: LocalResourceFileID) throws {
        try databasePool.write { db in
            guard try String.fetchOne(db, sql: "SELECT state FROM resource_files WHERE file_id=?", arguments: [id.value.uuidString]) == "publishing" else {
                throw ResourceStorageError.conflict
            }
            try db.execute(sql: "DELETE FROM resource_file_operations WHERE file_id=?", arguments: [id.value.uuidString])
            try db.execute(sql: "DELETE FROM resource_files WHERE file_id=?", arguments: [id.value.uuidString])
        }
    }

    public func addConsumer(_ consumerID: UUID, fileID: LocalResourceFileID) throws {
        try databasePool.write { db in
            guard try String.fetchOne(db, sql: "SELECT state FROM resource_files WHERE file_id=?", arguments: [fileID.value.uuidString]) == "published" else {
                throw ResourceStorageError.unavailable
            }
            try db.execute(sql: "INSERT OR IGNORE INTO resource_file_consumers(consumer_id,file_id,kind) VALUES(?,?,'hold')", arguments: [consumerID.uuidString,fileID.value.uuidString])
        }
    }

    public func removeConsumer(_ consumerID: UUID, fileID: LocalResourceFileID) throws {
        try databasePool.write { db in
            try db.execute(sql: "DELETE FROM resource_file_consumers WHERE consumer_id=? AND file_id=? AND kind='hold'", arguments: [consumerID.uuidString,fileID.value.uuidString])
        }
    }

    func hasConsumers(_ id: LocalResourceFileID) throws -> Bool {
        try databasePool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM resource_file_consumers WHERE file_id=?)", arguments: [id.value.uuidString]) ?? false
        }
    }

    func beginDeletion(_ id: LocalResourceFileID) throws -> Bool {
        try databasePool.write { db in
            try db.execute(sql: """
                UPDATE resource_files SET state='retiring' WHERE file_id=? AND state IN ('published','invalid','missing') AND retention='cache'
                AND NOT EXISTS(SELECT 1 FROM resource_file_consumers WHERE file_id=?)
                """, arguments: [id.value.uuidString,id.value.uuidString])
            guard db.changesCount == 1 else { return false }
            try db.execute(sql: "INSERT INTO resource_file_operations(file_id,kind) VALUES(?,'delete') ON CONFLICT(file_id) DO UPDATE SET kind='delete',source_storage=NULL,target_storage=NULL", arguments: [id.value.uuidString])
            return true
        }
    }

    func finishDeletion(_ id: LocalResourceFileID) throws {
        try databasePool.write { db in
            guard try String.fetchOne(db, sql: "SELECT state FROM resource_files WHERE file_id=?", arguments: [id.value.uuidString]) == "retiring" else {
                throw ResourceStorageError.conflict
            }
            try db.execute(sql: "DELETE FROM resource_file_operations WHERE file_id=?", arguments: [id.value.uuidString])
            try db.execute(sql: "DELETE FROM resource_files WHERE file_id=?", arguments: [id.value.uuidString])
        }
    }

    func setRetention(_ retention: ResourceFileRetention, id: LocalResourceFileID) throws {
        try databasePool.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT state IN ('published','invalid','missing') FROM resource_files WHERE file_id=?", arguments: [id.value.uuidString]) == true else { throw ResourceStorageError.unavailable }
            switch retention {
            case .original:
                try db.execute(sql: "INSERT OR IGNORE INTO resource_file_consumers(consumer_id,file_id,kind) VALUES(?,?,'manualOriginal')", arguments: [id.value.uuidString,id.value.uuidString])
            case .retained:
                try db.execute(sql: "INSERT OR IGNORE INTO resource_file_pins(file_id) VALUES(?)", arguments: [id.value.uuidString])
            case .cache:
                try db.execute(sql: "DELETE FROM resource_file_pins WHERE file_id=?", arguments: [id.value.uuidString])
            }
            try Self.refreshRetention(id, db: db)
        }
    }

    static func refreshRetention(_ id: LocalResourceFileID, db: Database) throws {
        try db.execute(sql: """
            UPDATE resource_files SET retention=CASE
                WHEN EXISTS(SELECT 1 FROM resource_file_consumers WHERE file_id=? AND kind<>'hold') THEN 'original'
                WHEN EXISTS(SELECT 1 FROM resource_file_pins WHERE file_id=?) OR EXISTS(
                    SELECT 1 FROM resource_variants v JOIN resource_retention_intents p
                    USING(home_kind,home_id,media_id,variant_kind,variant_id,version) WHERE v.file_id=?) THEN 'retained' ELSE 'cache' END
            WHERE file_id=?
            """, arguments: [id.value.uuidString,id.value.uuidString,id.value.uuidString,id.value.uuidString])
    }

    func touch(_ id: LocalResourceFileID, now: Date) throws {
        guard now.timeIntervalSince1970.isFinite, now.timeIntervalSince1970 >= 0 else { throw ResourceStorageError.invalidRecord }
        try databasePool.write { db in
            try db.execute(sql: "UPDATE resource_files SET last_access_at=? WHERE file_id=? AND state='published'", arguments: [now.timeIntervalSince1970,id.value.uuidString])
            guard db.changesCount == 1 else { throw ResourceStorageError.unavailable }
        }
    }

    func markMissing(_ id: LocalResourceFileID) throws {
        try databasePool.write { db in
            try db.execute(sql: "UPDATE resource_files SET state='missing',allocated_bytes=0 WHERE file_id=? AND state='published'", arguments: [id.value.uuidString])
        }
    }

    func markInvalid(_ id: LocalResourceFileID, allocatedBytes: Int64) throws {
        try databasePool.write { db in
            try db.execute(sql: "UPDATE resource_files SET state='invalid',allocated_bytes=? WHERE file_id=? AND state IN ('published','publishing')",
                arguments: [allocatedBytes,id.value.uuidString])
            try db.execute(sql: "DELETE FROM resource_file_operations WHERE file_id=? AND kind='publish'", arguments: [id.value.uuidString])
        }
    }

    private static let fileSelectSQL = """
        SELECT f.*,(EXISTS(SELECT 1 FROM resource_file_pins p WHERE p.file_id=f.file_id) OR EXISTS(
            SELECT 1 FROM resource_variants v JOIN resource_retention_intents p
            USING(home_kind,home_id,media_id,variant_kind,variant_id,version) WHERE v.file_id=f.file_id)) AS is_pinned
        FROM resource_files f
        """

    private static func decode(_ row: Row) throws -> ResourceFileRecord {
        guard let uuid = UUID(uuidString: row["file_id"]),
              let retention = ResourceFileRetention(rawValue: row["retention"]),
              let storage = ResourceFileStorage(rawValue: row["storage"]),
              let state = ResourceFileState(rawValue: row["state"]) else { throw ResourceStorageError.invalidRecord }
        return .init(id: .init(uuid), checksum: try .init(value: row["checksum"]), byteCount: row["byte_count"],
                     allocatedBytes: row["allocated_bytes"], retention: retention, storage: storage, isPinned: row["is_pinned"], state: state,
                     lastAccessAt: Date(timeIntervalSince1970: row["last_access_at"]))
    }
}
