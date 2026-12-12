import Foundation
import GRDB
import IMCore

extension GRDBLocalSyncStore {
    static let localResourceAssetSchemaSQL = """
        CREATE TABLE resource_local_assets(
            asset_id TEXT PRIMARY KEY,planned_file_id TEXT NOT NULL UNIQUE,
            file_id TEXT REFERENCES resource_files(file_id) ON DELETE SET NULL,
            display_name TEXT NOT NULL,content_type TEXT NOT NULL,
            byte_count INTEGER NOT NULL CHECK(byte_count>0),checksum TEXT NOT NULL CHECK(length(checksum)=64),
            purpose TEXT NOT NULL CHECK(purpose IN ('messageDraft','personalAvatar','groupAvatar')),room_id TEXT,
            state TEXT NOT NULL CHECK(state IN ('importing','published','unavailable')),
            selection_active INTEGER NOT NULL CHECK(selection_active IN (0,1)),created_at REAL NOT NULL CHECK(created_at>=0),
            pixel_width INTEGER,pixel_height INTEGER,
            duration_ms INTEGER CHECK (duration_ms IS NULL OR duration_ms BETWEEN 1 AND 2678400000),
            thumbnail_jpeg BLOB,poster_jpeg BLOB,
            CHECK ((thumbnail_jpeg IS NULL AND poster_jpeg IS NULL) OR
                   (pixel_width IS NOT NULL AND
                    (purpose='messageDraft' OR
                        (content_type='image/jpeg' AND pixel_width=256 AND pixel_height=256 AND
                         duration_ms IS NULL AND length(poster_jpeg)=byte_count)) AND
                    typeof(thumbnail_jpeg)='blob' AND length(thumbnail_jpeg) BETWEEN 4 AND 65536 AND
                    typeof(poster_jpeg)='blob' AND length(poster_jpeg) BETWEEN 4 AND 262144)),
            CHECK ((pixel_width IS NULL AND pixel_height IS NULL) OR
                   (pixel_width BETWEEN 1 AND 16384 AND pixel_height BETWEEN 1 AND 16384
                    AND pixel_width IS NOT NULL AND pixel_height IS NOT NULL
                    AND pixel_width * pixel_height <= 40000000)),
            CHECK((purpose='personalAvatar' AND room_id IS NULL) OR (purpose<>'personalAvatar' AND room_id IS NOT NULL))
        );
        CREATE INDEX resource_local_assets_selection ON resource_local_assets(purpose,room_id,created_at,asset_id) WHERE selection_active=1;
        CREATE INDEX resource_local_assets_file ON resource_local_assets(file_id);
        """

    /// Integrates into the caller's send/avatar transaction. A source cannot be
    /// admitted after its draft was discarded or its physical file retired.
    static func bindLocalResourceAsset(_ id: LocalResourceAssetID, consumer: LocalResourceOriginalConsumer,
                                      adoptingFrom origin: LocalResourceOriginalConsumer? = nil, relinquishSelection: Bool, db: Database) throws -> LocalResourceFileID {
        guard let asset = try ResourceFileJournal.readAsset(id, db: db), asset.availability == .local,
              let file = asset.fileID else { throw ResourceStorageError.unavailable }
        let alreadyBound = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM resource_file_consumers WHERE consumer_id=? AND file_id=? AND kind=?)",
            arguments: [consumer.id.uuidString,file.value.uuidString,consumer.kind]) == true
        let inherited: Bool
        if let origin {
            inherited = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM resource_file_consumers WHERE consumer_id=? AND file_id=? AND kind=?)",
                arguments: [origin.id.uuidString,file.value.uuidString,origin.kind]) == true
        } else { inherited = false }
        guard asset.selectionActive || alreadyBound || inherited else { throw ResourceStorageError.unavailable }
        try db.execute(sql: "INSERT OR IGNORE INTO resource_file_consumers(consumer_id,file_id,kind) VALUES(?,?,?)",
            arguments: [consumer.id.uuidString,file.value.uuidString,consumer.kind])
        if relinquishSelection {
            try ResourceFileJournal.releaseAssetSelection(id, db: db)
        }
        try ResourceFileJournal.refreshRetention(file, db: db)
        return file
    }

    static func releaseLocalResourceAssetConsumer(_ id: LocalResourceAssetID, consumer: LocalResourceOriginalConsumer, db: Database) throws {
        guard let asset = try ResourceFileJournal.readAsset(id, db: db), let file = asset.fileID else { return }
        try db.execute(sql: "DELETE FROM resource_file_consumers WHERE consumer_id=? AND file_id=? AND kind=?",
            arguments: [consumer.id.uuidString,file.value.uuidString,consumer.kind])
        try ResourceFileJournal.refreshRetention(file, db: db)
    }
}

extension ResourceFileJournal {
    func original(for context: LocalResourceReadContext) throws -> LocalResourceAsset {
        try databasePool.read { db in
            let assetID: LocalResourceAssetID
            let consumer: LocalResourceOriginalConsumer?
            switch context {
            case .selection(let id): assetID = id; consumer = nil
            case .upload(let id):
                guard let job = try GRDBLocalSyncStore.readResourceTransfer(id, db: db),
                      try Bool.fetchOne(db, sql: "SELECT source_released=0 FROM resource_transfer_jobs WHERE job_id=?", arguments: [id.uuidString]) == true else { throw ResourceStorageError.unavailable }
                assetID = job.localAssetID; consumer = .upload(id)
            case .profileIntent(let id):
                guard let raw = try String.fetchOne(db, sql: "SELECT local_asset_id FROM profile_intents WHERE intent_id=? AND source_released=0", arguments: [id.uuidString]),
                      let uuid = UUID(uuidString: raw) else { throw ResourceStorageError.unavailable }
                assetID = .init(uuid); consumer = .profileIntent(id)
            }
            guard let asset = try Self.readAsset(assetID, db: db), asset.availability == .local, let file = asset.fileID else { throw ResourceStorageError.unavailable }
            if let consumer {
                guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM resource_file_consumers WHERE consumer_id=? AND file_id=? AND kind=?)",
                    arguments: [consumer.id.uuidString,file.value.uuidString,consumer.kind]) == true else { throw ResourceStorageError.unavailable }
            } else { guard asset.selectionActive else { throw ResourceStorageError.unavailable } }
            return asset
        }
    }

    func localAsset(_ id: LocalResourceAssetID) throws -> LocalResourceAsset? {
        try databasePool.read { try Self.readAsset(id, db: $0) }
    }

    func selectedAssets(purpose: LocalResourceAssetPurpose) throws -> [LocalResourceAsset] {
        let context = Self.assetContext(purpose)
        return try databasePool.read { db in
            try Row.fetchAll(db, sql: Self.assetSelectSQL + " WHERE a.selection_active=1 AND a.purpose=? AND a.room_id IS ? ORDER BY a.created_at,a.asset_id",
                arguments: [context.kind,context.room]).map(Self.decodeAsset)
        }
    }

    func importingAssets() throws -> [LocalResourceAsset] {
        try databasePool.read { try Row.fetchAll($0, sql: Self.assetSelectSQL + " WHERE a.state='importing' ORDER BY a.created_at,a.asset_id").map(Self.decodeAsset) }
    }

    func beginAssetImport(id: LocalResourceAssetID, plannedFile: LocalResourceFileID, name: ResourceDisplayName,
                          contentType: ResourceContentType, bytes: Int64, checksum: ResourceChecksum,
                          purpose: LocalResourceAssetPurpose, imageDimensions: LocalResourceImageDimensions? = nil,
                          durationMilliseconds: Int64? = nil, previews: ResourceClientPreviews? = nil, maximumSelections: Int, now: Date) throws {
        guard bytes > 0, (1...256).contains(maximumSelections), now.timeIntervalSince1970.isFinite, now.timeIntervalSince1970 >= 0 else { throw ResourceStorageError.invalidRecord }
        if let durationMilliseconds {
            guard (1...ResourceUploadRequest.maximumClientDurationMilliseconds).contains(durationMilliseconds) else { throw ResourceStorageError.invalidRecord }
        }
        if let previews {
            guard let imageDimensions else { throw ResourceStorageError.invalidRecord }
            switch purpose {
            case .messageDraft:
                guard contentType.value.hasPrefix("image/") || contentType.value.hasPrefix("video/") else {
                    throw ResourceStorageError.invalidRecord
                }
            case .personalAvatar, .groupAvatar:
                guard contentType.value == "image/jpeg", durationMilliseconds == nil,
                      imageDimensions.width == 256, imageDimensions.height == 256,
                      previews.posterDimensions == imageDimensions,
                      previews.thumbnailDimensions.width == 128, previews.thumbnailDimensions.height == 128,
                      try ResourcePublicationInput.data(previews.posterJPEG).checksum(expectedBytes: bytes) == checksum.value
                else { throw ResourceStorageError.invalidRecord }
            }
        }
        let context = Self.assetContext(purpose)
        try databasePool.write { db in
            if let existing = try Self.readAsset(id, db: db) {
                guard existing.displayName == name, existing.contentType == contentType, existing.byteCount == bytes,
                      existing.checksum == checksum, existing.purpose == purpose, existing.imageDimensions == imageDimensions,
                      existing.durationMilliseconds == durationMilliseconds, existing.previews == previews, existing.selectionActive,
                      existing.availability != .unavailable else { throw ResourceStorageError.conflict }
                return
            }
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM resource_local_assets WHERE selection_active=1") ?? 0
            guard count < maximumSelections else { throw ResourceStorageError.capacityExceeded }
            try db.execute(sql: """
                INSERT INTO resource_local_assets(asset_id,planned_file_id,display_name,content_type,byte_count,checksum,purpose,room_id,state,selection_active,created_at,pixel_width,pixel_height,duration_ms,poster_jpeg,thumbnail_jpeg)
                VALUES(?,?,?,?,?,?,?,?,'importing',1,?,?,?,?,?,?)
                """, arguments: [id.value.uuidString,plannedFile.value.uuidString,name.value,contentType.value,bytes,checksum.value,context.kind,context.room,now.timeIntervalSince1970,imageDimensions?.width,imageDimensions?.height,durationMilliseconds,previews?.posterJPEG,previews?.thumbnailJPEG])
        }
    }

    func finishAssetImport(_ id: LocalResourceAssetID, fileID: LocalResourceFileID) throws {
        try databasePool.write { db in
            guard let asset = try Self.readAsset(id, db: db),
                  try Bool.fetchOne(db, sql: "SELECT state='published' AND checksum=? AND byte_count=? FROM resource_files WHERE file_id=?",
                    arguments: [asset.checksum.value,asset.byteCount,fileID.value.uuidString]) == true else { throw ResourceStorageError.unavailable }
            if asset.availability == .local {
                guard asset.fileID == fileID else { throw ResourceStorageError.conflict }
                return
            }
            try db.execute(sql: "UPDATE resource_local_assets SET state='published',file_id=? WHERE asset_id=? AND state='importing'",
                arguments: [fileID.value.uuidString,id.value.uuidString])
            guard db.changesCount == 1 else { throw ResourceStorageError.conflict }
            if asset.selectionActive {
                try db.execute(sql: "INSERT OR IGNORE INTO resource_file_consumers(consumer_id,file_id,kind) VALUES(?,?,'selection')",
                    arguments: [id.value.uuidString,fileID.value.uuidString])
            }
            try Self.refreshRetention(fileID, db: db)
        }
    }

    func releaseAssetSelection(_ id: LocalResourceAssetID) throws {
        try databasePool.write { try Self.releaseAssetSelection(id, db: $0) }
    }

    static func releaseAssetSelection(_ id: LocalResourceAssetID, db: Database) throws {
        guard let asset = try readAsset(id, db: db) else { return }
        try db.execute(sql: "UPDATE resource_local_assets SET selection_active=0 WHERE asset_id=?", arguments: [id.value.uuidString])
        if let file = asset.fileID {
            try db.execute(sql: "DELETE FROM resource_file_consumers WHERE consumer_id=? AND file_id=? AND kind=?",
                arguments: [id.value.uuidString,file.value.uuidString,"selection"])
            try refreshRetention(file, db: db)
        }
    }

    func markAssetUnavailable(_ id: LocalResourceAssetID) throws {
        try databasePool.write { db in
            try db.execute(sql: "UPDATE resource_local_assets SET state='unavailable' WHERE asset_id=? AND state='importing'", arguments: [id.value.uuidString])
        }
    }

    static func readAsset(_ id: LocalResourceAssetID, db: Database) throws -> LocalResourceAsset? {
        try Row.fetchOne(db, sql: assetSelectSQL + " WHERE a.asset_id=?", arguments: [id.value.uuidString]).map(decodeAsset)
    }

    private static let assetSelectSQL = "SELECT a.*,f.state AS file_state FROM resource_local_assets a LEFT JOIN resource_files f USING(file_id)"

    private static func decodeAsset(_ row: Row) throws -> LocalResourceAsset {
        guard let id = UUID(uuidString: row["asset_id"]), let planned = UUID(uuidString: row["planned_file_id"]) else { throw ResourceStorageError.invalidRecord }
        let file: LocalResourceFileID?
        if let value: String = row["file_id"] {
            guard let uuid = UUID(uuidString: value) else { throw ResourceStorageError.invalidRecord }; file = .init(uuid)
        } else { file = nil }
        let purpose: LocalResourceAssetPurpose
        switch row["purpose"] as String {
        case "messageDraft": purpose = .messageDraft(try .init(row["room_id"]))
        case "groupAvatar": purpose = .groupAvatar(try .init(row["room_id"]))
        case "personalAvatar": purpose = .personalAvatar
        default: throw ResourceStorageError.invalidRecord
        }
        let state: String = row["state"], fileState: String? = row["file_state"]
        let availability: LocalResourceAsset.Availability
        if state == "importing" { availability = .importing }
        else if state == "published", file != nil, fileState == "published" { availability = .local }
        else { availability = .unavailable }
        return .init(id: .init(id), displayName: try .init(row["display_name"]), contentType: try .init(row["content_type"]),
            byteCount: row["byte_count"], checksum: try .init(value: row["checksum"]), purpose: purpose,
            availability: availability, selectionActive: row["selection_active"], createdAt: Date(timeIntervalSince1970: row["created_at"]),
            imageDimensions: try (row["pixel_width"] as Int?).map { try .init(width: $0, height: row["pixel_height"]) },
            durationMilliseconds: row["duration_ms"], previews: try (row["poster_jpeg"] as Data?).map { poster in
                guard let thumbnail: Data = row["thumbnail_jpeg"] else { throw ResourceStorageError.invalidRecord }
                return try ResourceClientPreviews(thumbnailJPEG: thumbnail, posterJPEG: poster)
            },
            fileID: file, plannedFileID: .init(planned))
    }

    private static func assetContext(_ purpose: LocalResourceAssetPurpose) -> (kind: String, room: String?) {
        switch purpose {
        case .messageDraft(let room): ("messageDraft",room.rawValue)
        case .groupAvatar(let room): ("groupAvatar",room.rawValue)
        case .personalAvatar: ("personalAvatar",nil)
        }
    }
}

extension ResourceFileJournal {
    /// A ready upload may still have bounded local preview bytes. Its local
    /// media ID is only a lookup hint. Never substitute the wrong rendition.
    func uploadedRendition(mediaID: MediaID, bytes: Int64, checksum: ResourceChecksum) throws -> Data? {
        guard bytes > 0, bytes <= Int64(ResourceClientPreviews.maximumPosterBytes) else { return nil }
        let candidates = try databasePool.read { db -> [Data] in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT a.thumbnail_jpeg, a.poster_jpeg
                FROM resource_transfer_jobs j JOIN resource_local_assets a ON a.asset_id=j.local_asset_id
                WHERE j.media_id=? AND j.stage='ready' AND j.cancellation_requested=0
                  AND (length(a.thumbnail_jpeg)=? OR length(a.poster_jpeg)=?)
                """, arguments: [mediaID.rawValue,bytes,bytes]) else { return [] }
            return [row["thumbnail_jpeg"] as Data?,row["poster_jpeg"] as Data?].compactMap { $0 }
        }
        for candidate in candidates where candidate.count == bytes {
            if try ResourcePublicationInput.data(candidate).checksum(expectedBytes: bytes) == checksum.value {
                return candidate
            }
        }
        return nil
    }
}
