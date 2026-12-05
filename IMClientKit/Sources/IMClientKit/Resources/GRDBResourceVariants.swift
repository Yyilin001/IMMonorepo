import Foundation
import GRDB
import IMCore

extension GRDBLocalSyncStore {
    static let resourceVariantSchemaSQL = """
        CREATE TABLE resource_variants (
            home_kind TEXT NOT NULL CHECK(home_kind IN ('account','room')), home_id TEXT NOT NULL, media_id TEXT NOT NULL,
            variant_kind TEXT NOT NULL CHECK(variant_kind IN ('original','derived')), variant_id TEXT NOT NULL,
            version INTEGER NOT NULL CHECK(version>0), checksum TEXT NOT NULL CHECK(length(checksum)=64),
            byte_count INTEGER NOT NULL CHECK(byte_count>0),
            file_id TEXT REFERENCES resource_files(file_id) ON DELETE SET NULL,
            CHECK((variant_kind='original' AND variant_id='' AND version=1) OR (variant_kind='derived' AND length(variant_id)>0)),
            PRIMARY KEY(home_kind,home_id,media_id,variant_kind,variant_id,version)
        );
        CREATE INDEX resource_variants_file ON resource_variants(file_id);
        CREATE INDEX resource_variants_bytes ON resource_variants(checksum,byte_count);
        CREATE TABLE resource_retention_intents (
            home_kind TEXT NOT NULL,home_id TEXT NOT NULL,media_id TEXT NOT NULL,
            variant_kind TEXT NOT NULL,variant_id TEXT NOT NULL,version INTEGER NOT NULL,intent_id TEXT NOT NULL CHECK(length(intent_id)=36),retained_at REAL NOT NULL CHECK(retained_at>=0),
            PRIMARY KEY(home_kind,home_id,media_id,variant_kind,variant_id,version),
            FOREIGN KEY(home_kind,home_id,media_id,variant_kind,variant_id,version)
                REFERENCES resource_variants(home_kind,home_id,media_id,variant_kind,variant_id,version)
        );
        """

    static func indexResourceVariant(_ descriptor: ResourceVariantDescriptor, db: Database) throws {
        if let existing = try ResourceFileJournal.variant(descriptor.key, db: db) {
            guard existing.descriptor == descriptor else { throw ResourceStorageError.conflict }
            return
        }
        var arguments = ResourceFileJournal.variantArguments(descriptor.key)
        arguments += [descriptor.checksum.value, descriptor.byteCount]
        try db.execute(sql: """
            INSERT INTO resource_variants(home_kind,home_id,media_id,variant_kind,variant_id,version,checksum,byte_count)
            VALUES(?,?,?,?,?,?,?,?)
            """, arguments: arguments)
    }

    static func bindResourceVariant(_ descriptor: ResourceVariantDescriptor, fileID: LocalResourceFileID, db: Database) throws {
        try indexResourceVariant(descriptor, db: db)
        guard try Bool.fetchOne(db, sql: "SELECT state='published' AND checksum=? AND byte_count=? FROM resource_files WHERE file_id=?",
            arguments: [descriptor.checksum.value,descriptor.byteCount,fileID.value.uuidString]) == true else { throw ResourceStorageError.unavailable }
        let previous = try ResourceFileJournal.variant(descriptor.key, db: db)?.fileID
        var arguments: StatementArguments = [fileID.value.uuidString]
        arguments += ResourceFileJournal.variantArguments(descriptor.key)
        try db.execute(sql: "UPDATE resource_variants SET file_id=? WHERE \(ResourceFileJournal.variantPredicate)", arguments: arguments)
        if let previous, previous != fileID { try ResourceFileJournal.refreshRetention(previous, db: db) }
        try ResourceFileJournal.refreshRetention(fileID, db: db)
    }

    func resourceIsVisible(_ key: ResourceKey) throws -> Bool {
        try databasePool.read { try Self.resourceIsVisible(key, db: $0) }
    }

    static func resourceIsVisible(_ key: ResourceKey, db: Database) throws -> Bool {
        let home = Self.resourceHomeColumns(key.home)
        return try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM resource_references r WHERE r.home_kind=? AND r.home_id=? AND r.media_id=?
                    AND \(Self.visibleResourceMessageReferenceSQL))
                """, arguments: [home.kind,home.id,key.mediaID.rawValue]) ?? false
    }
}

extension ResourceFileJournal {
    func unavailableRetentionSelections() throws -> (values: [ResourceRetentionSelection], hasMore: Bool) {
        try databasePool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT v.*, 1 AS is_retained, p.intent_id FROM resource_retention_intents p
                JOIN resource_variants v USING(home_kind,home_id,media_id,variant_kind,variant_id,version)
                WHERE NOT EXISTS(SELECT 1 FROM resource_references r
                    WHERE r.home_kind=v.home_kind AND r.home_id=v.home_id AND r.media_id=v.media_id
                    AND \(GRDBLocalSyncStore.visibleResourceMessageReferenceSQL))
                ORDER BY p.retained_at,p.home_kind,p.home_id,p.media_id,p.variant_kind,p.variant_id,p.version LIMIT 101
                """)
            return (try rows.prefix(100).map { row in
                guard let intent = UUID(uuidString: row["intent_id"]) else { throw ResourceStorageError.invalidRecord }
                return ResourceRetentionSelection(key: try Self.decodeVariant(row).descriptor.key, intentID: intent)
            }, rows.count > 100)
        }
    }

    func releaseUnavailableRetention(_ selections: [ResourceRetentionSelection]) throws -> ResourceUnavailableRetentionResult {
        try databasePool.write { db in
            var released = 0
            for selection in selections {
                try Task.checkCancellation()
                // Authorization, unchanged user intent and removal share the
                // same writer transaction. A newly accessible source wins.
                guard try !GRDBLocalSyncStore.resourceIsVisible(selection.key.resource, db: db),
                      let record = try Self.variant(selection.key, db: db) else { continue }
                var arguments = Self.variantArguments(selection.key)
                arguments += [selection.intentID.uuidString]
                try db.execute(sql: "DELETE FROM resource_retention_intents WHERE \(Self.variantPredicate) AND intent_id=?", arguments: arguments)
                if db.changesCount > 0 {
                    released += 1
                    if let file = record.fileID { try Self.refreshRetention(file, db: db) }
                }
            }
            return .init(releasedCount: released, skippedCount: selections.count - released)
        }
    }

    private static let retainedBytesPredicate = """
        v.checksum=? AND v.byte_count=? AND EXISTS(SELECT 1 FROM resource_retention_intents p
            WHERE (p.home_kind,p.home_id,p.media_id,p.variant_kind,p.variant_id,p.version)
                =(v.home_kind,v.home_id,v.media_id,v.variant_kind,v.variant_id,v.version))
        """

    func hasRetainedBytes(checksum: ResourceChecksum, byteCount: Int64) throws -> Bool {
        try databasePool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM resource_variants v WHERE \(Self.retainedBytesPredicate))", arguments: [checksum.value,byteCount]) ?? false
        }
    }

    /// This establishes byte availability for existing immutable facts, never
    /// an access grant or a server-side resource import. Every reader still
    /// authorizes its own home/context before obtaining a file lease.
    func bindRetainedBytes(fileID: LocalResourceFileID, checksum: ResourceChecksum, byteCount: Int64) throws {
        try databasePool.write { try Self.bindRetainedBytes(fileID: fileID, checksum: checksum, byteCount: byteCount, db: $0) }
    }

    static func bindRetainedBytes(fileID: LocalResourceFileID, checksum: ResourceChecksum, byteCount: Int64, db: Database) throws {
        guard try Bool.fetchOne(db, sql: "SELECT state='published' AND checksum=? AND byte_count=? FROM resource_files WHERE file_id=?",
            arguments: [checksum.value,byteCount,fileID.value.uuidString]) == true else { throw ResourceStorageError.unavailable }
        let previous = try String.fetchAll(db, sql: "SELECT DISTINCT file_id FROM resource_variants v WHERE file_id IS NOT NULL AND \(Self.retainedBytesPredicate)", arguments: [checksum.value,byteCount])
        try db.execute(sql: "UPDATE resource_variants AS v SET file_id=? WHERE \(Self.retainedBytesPredicate)", arguments: [fileID.value.uuidString,checksum.value,byteCount])
        for raw in previous {
            guard let id = UUID(uuidString: raw) else { throw ResourceStorageError.invalidRecord }
            if id != fileID.value { try Self.refreshRetention(.init(id), db: db) }
        }
        try Self.refreshRetention(fileID, db: db)
    }

    static let variantPredicate = "home_kind=? AND home_id=? AND media_id=? AND variant_kind=? AND variant_id=? AND version=?"
    private static let variantSelect = """
        SELECT v.*,EXISTS(SELECT 1 FROM resource_retention_intents p
            WHERE (p.home_kind,p.home_id,p.media_id,p.variant_kind,p.variant_id,p.version)
                =(v.home_kind,v.home_id,v.media_id,v.variant_kind,v.variant_id,v.version)) AS is_retained
        FROM resource_variants v
        """

    static func variantArguments(_ key: ResourceVariantKey) -> StatementArguments {
        let home = GRDBLocalSyncStore.resourceHomeColumns(key.resource.home)
        switch key.rendition {
        case .original: return [home.kind,home.id,key.resource.mediaID.rawValue,"original","",1]
        case .derived(let id, let version): return [home.kind,home.id,key.resource.mediaID.rawValue,"derived",id.rawValue,version.value]
        }
    }

    static func variant(_ key: ResourceVariantKey, db: Database) throws -> ResourceVariantRecord? {
        try Row.fetchOne(db, sql: variantSelect + " WHERE " + variantPredicate, arguments: variantArguments(key)).map(decodeVariant)
    }

    func variant(_ key: ResourceVariantKey) throws -> ResourceVariantRecord? {
        try databasePool.read { try Self.variant(key, db: $0) }
    }

    /// Cleanup must cover all indexed versions, not the bounded detail page.
    func cleanupFileIDs(for resource: ResourceKey) throws -> [LocalResourceFileID] {
        let home = GRDBLocalSyncStore.resourceHomeColumns(resource.home)
        return try databasePool.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT file_id FROM resource_variants WHERE home_kind=? AND home_id=? AND media_id=? AND file_id IS NOT NULL",
                arguments: [home.kind, home.id, resource.mediaID.rawValue]).map { raw in
                    guard let id = UUID(uuidString: raw) else { throw ResourceStorageError.invalidRecord }
                    return LocalResourceFileID(id)
                }
        }
    }

    func variants(for resource: ResourceKey) throws -> [ResourceVariantRecord] {
        let home = GRDBLocalSyncStore.resourceHomeColumns(resource.home)
        return try databasePool.read { db in
            try Row.fetchAll(db, sql: Self.variantSelect + " WHERE home_kind=? AND home_id=? AND media_id=? ORDER BY CASE WHEN variant_kind='original' THEN 0 ELSE 1 END,variant_id,version DESC LIMIT 128",
                arguments: [home.kind,home.id,resource.mediaID.rawValue]).map(Self.decodeVariant)
        }
    }

    func setVariantRetained(_ retained: Bool, key: ResourceVariantKey, now: Date, binding: LocalResourceFileID? = nil) throws {
        guard now.timeIntervalSince1970.isFinite, now.timeIntervalSince1970 >= 0 else { throw ResourceStorageError.invalidRecord }
        try databasePool.write { db in
            guard let record = try Self.variant(key, db: db) else { throw ResourceStorageError.unavailable }
            // The center's preflight may precede a queued FileStore mutation.
            // New retention must share the authority check's write transaction;
            // releasing an existing intent remains valid after revocation.
            if retained, try !GRDBLocalSyncStore.resourceIsVisible(key.resource, db: db) {
                throw ResourceStorageError.unavailable
            }
            var arguments = Self.variantArguments(key)
            if retained {
                arguments += [UUID().uuidString, now.timeIntervalSince1970]
                try db.execute(sql: "INSERT OR IGNORE INTO resource_retention_intents(home_kind,home_id,media_id,variant_kind,variant_id,version,intent_id,retained_at) VALUES(?,?,?,?,?,?,?,?)", arguments: arguments)
            } else {
                try db.execute(sql: "DELETE FROM resource_retention_intents WHERE \(Self.variantPredicate)", arguments: arguments)
            }
            if let file = record.fileID { try Self.refreshRetention(file, db: db) }
            if retained, let binding {
                try Self.bindRetainedBytes(fileID: binding, checksum: record.descriptor.checksum,
                    byteCount: record.descriptor.byteCount, db: db)
            }
        }
    }

    private static func decodeVariant(_ row: Row) throws -> ResourceVariantRecord {
        let home: ResourceHome
        switch row["home_kind"] as String {
        case "account": home = .account(try .init(row["home_id"]))
        case "room": home = .room(try .init(row["home_id"]))
        default: throw ResourceStorageError.invalidRecord
        }
        let rendition: ResourceVariantKey.Rendition
        switch row["variant_kind"] as String {
        case "original":
            guard row["variant_id"] as String == "", row["version"] as Int64 == 1 else { throw ResourceStorageError.invalidRecord }
            rendition = .original
        case "derived": rendition = try .derived(id: .init(row["variant_id"]), version: .init(row["version"]))
        default: throw ResourceStorageError.invalidRecord
        }
        let file: LocalResourceFileID?
        if let raw: String = row["file_id"] {
            guard let id = UUID(uuidString: raw) else { throw ResourceStorageError.invalidRecord }
            file = .init(id)
        } else { file = nil }
        return try .init(descriptor: .init(key: .init(resource: .init(home: home, mediaID: .init(row["media_id"])), rendition: rendition),
            checksum: .init(value: row["checksum"]), byteCount: row["byte_count"]), fileID: file, isRetained: row["is_retained"])
    }
}
