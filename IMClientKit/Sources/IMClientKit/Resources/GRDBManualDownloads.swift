import Foundation
import GRDB
import IMCore

extension ResourceFileJournal {
    /// The request has a business source, but no trusted byte version yet.
    /// Its logical identity is never used to authorize or deduplicate bytes.
    func prepareUnresolvedDownload(mediaID: MediaID, message: MediaMessageLocation,
                                   canReuse: ((ResourceFileRecord) throws -> Bool)?, now: Date = Date()) throws -> ResourceReadPreparation {
        guard now.timeIntervalSince1970.isFinite, now.timeIntervalSince1970 >= 0 else { throw ResourceStorageError.invalidRecord }
        return try databasePool.write { db in
            guard try Self.messageMayResolve(message, mediaID: mediaID, db: db) else { throw ResourceStorageError.unavailable }
            if let canReuse, let published = try Self.publishedMessageOriginal(mediaID: mediaID, message: message, db: db), try canReuse(published) {
                return .local
            }
            if let row = try Row.fetchOne(db, sql: "SELECT job_id,control FROM resource_download_jobs WHERE media_id=? AND room_id=? AND message_id=? AND finished_at IS NULL ORDER BY created_at,job_id LIMIT 1",
                arguments: [mediaID.rawValue,message.roomID.rawValue,message.messageID.rawValue]) {
                if row["control"] as String == "pause" { throw ResourceDownloadControlError.paused }
                guard row["control"] as String == "run", let id = UUID(uuidString: row["job_id"]) else { throw ResourceTransferManagementError.actionUnavailable }
                return .queued(.download(id))
            }
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM resource_download_jobs WHERE finished_at IS NULL") ?? 0 < 16 else { throw ResourceStorageError.capacityExceeded }
            let id = UUID()
            try db.execute(sql: "INSERT INTO resource_download_jobs(job_id,media_id,room_id,message_id,transport,identity,work_priority,resume_requested,state,created_at) VALUES(?,?,?,?,'foreground',?,?,1,'paused',?)",
                arguments: [id.uuidString,mediaID.rawValue,message.roomID.rawValue,message.messageID.rawValue,"demand:" + id.uuidString,NetworkWorkPriority.interactive.rawValue,now.timeIntervalSince1970])
            return .queued(.download(id))
        }
    }

    /// Bind trusted network metadata without minting another task. Another
    /// source may already own these bytes; keep its writer and this demand separate.
    func resolveDownloadDemand(mediaID: MediaID, message: MediaMessageLocation?, bytes: Int64, checksum: ResourceChecksum) throws -> Bool {
        guard let message else { return false }
        return try databasePool.write { db in
            guard try Self.messageMayResolve(message, mediaID: mediaID, db: db) else { throw ResourceStorageError.unavailable }
            guard let row = try Row.fetchOne(db, sql: "SELECT job_id,control,byte_count,sha256 FROM resource_download_jobs WHERE transport='foreground' AND media_id=? AND room_id=? AND message_id=? AND finished_at IS NULL ORDER BY created_at,job_id LIMIT 1",
                arguments: [mediaID.rawValue,message.roomID.rawValue,message.messageID.rawValue]) else { return false }
            if row["control"] as String == "pause" { throw ResourceDownloadControlError.paused }
            guard row["control"] as String == "run" else { throw ResourceTransferManagementError.actionUnavailable }
            if let known: Int64 = row["byte_count"] {
                guard known == bytes, row["sha256"] as String? == checksum.value else { throw ResourceStorageError.integrityMismatch }
            } else {
                let id: String = row["job_id"], identity = checksum.value + ":" + String(bytes)
                let shared = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM resource_download_jobs WHERE identity=? AND finished_at IS NULL AND job_id<>?)", arguments: [identity,id]) ?? false
                try db.execute(sql: "UPDATE resource_download_jobs SET identity=CASE WHEN ? THEN identity ELSE ? END,byte_count=?,sha256=? WHERE job_id=?",
                    arguments: [shared,identity,bytes,checksum.value,id])
            }
            return true
        }
    }

    static func messageMayResolve(_ message: MediaMessageLocation, mediaID: MediaID, db: Database) throws -> Bool {
        try messageAccess(message, mediaID: mediaID, db: db) != .denied
    }

    enum MessageAccess { case denied, unresolved, visible }

    /// Unknown sources can still be resolved online. Only the exact visible
    /// reference or live message can independently open already published bytes.
    static func messageAccess(_ message: MediaMessageLocation, mediaID: MediaID, db: Database) throws -> MessageAccess {
        // A constant left row preserves the distinction between an unknown
        // source and an explicit denial, even when no directory entry exists.
        let statement = try db.cachedStatement(sql: """
            SELECT m.room_id,m.is_withdrawn,slot.key AS projected_ordinal,
                EXISTS(SELECT 1 FROM message_tombstones WHERE message_id=:message) AS removed,
                e.state,r.ordinal,r.media_id,
                CASE WHEN r.media_id=:media THEN (\(GRDBLocalSyncStore.visibleResourceMessageReferenceSQL)) ELSE 0 END AS visible
            FROM (SELECT 1)
            LEFT JOIN message_projections m ON m.message_id=:message
            LEFT JOIN json_each(m.media_ids) slot ON slot.value=:media
            LEFT JOIN resource_entries e ON e.home_kind='room' AND e.home_id=:room AND e.media_id=:media
            LEFT JOIN resource_references r ON r.context_kind='message' AND r.context_id=:message
                AND r.home_id=:room AND (r.media_id=:media OR r.ordinal=slot.key OR r.media_id IS NULL)
            """)
        let room = message.roomID.rawValue
        let references = try Row.fetchAll(statement, arguments: ["room": room, "message": message.messageID.rawValue, "media": mediaID.rawValue])
        guard let row = references.first, row["removed"] as Bool == false,
              row["state"] as String? == nil || row["state"] as String == ResourceState.ready.rawValue else { return .denied }
        let projected: Int? = row["projected_ordinal"]
        if let currentRoom: String = row["room_id"] {
            guard currentRoom == room, row["is_withdrawn"] as Bool == false, projected != nil else { return .denied }
        }
        let matching = references.filter { $0["media_id"] as String? == mediaID.rawValue }
        if !matching.isEmpty { return matching.contains { $0["visible"] as Bool } ? .visible : .denied }
        // Snapshot activation can make a message visible before its bounded
        // indexing job runs. A replaced or explicitly revoked ordinal wins.
        guard try !GRDBLocalSyncStore.resourceRoomIsDenied(message.roomID, db: db) else { return .denied }
        if let projected {
            return references.contains { $0["ordinal"] as Int? == projected } ? .denied : .visible
        }
        return row["ordinal"] as Int? == nil ? .unresolved : .denied
    }

    func completeResolvedMessageDemand(mediaID: MediaID, message: MediaMessageLocation?, fileID: LocalResourceFileID, owner: UUID, now: Date = Date()) throws {
        guard let message else { return }
        try databasePool.write { db in
            // Only logical demands are closed here. A physical writer keeps
            // its own completion/drain protocol even when another reader wins.
            try db.execute(sql: """
                UPDATE resource_download_jobs SET state='completed',execution_owner=NULL,resume_requested=0,issue=NULL,finished_at=?
                WHERE transport='foreground' AND media_id=? AND room_id=? AND message_id=? AND identity LIKE 'demand:%'
                  AND finished_at IS NULL AND control='run' AND (execution_owner IS NULL OR execution_owner=?)
                  AND EXISTS(SELECT 1 FROM resource_files f WHERE f.file_id=? AND f.state='published'
                    AND f.byte_count=resource_download_jobs.byte_count AND f.checksum=resource_download_jobs.sha256)
                """, arguments: [now.timeIntervalSince1970,mediaID.rawValue,message.roomID.rawValue,message.messageID.rawValue,owner.uuidString,fileID.value.uuidString])
            try GRDBLocalSyncStore.pruneResourceTransferHistory(db: db, now: now)
        }
    }

    /// Persist before network authorization or physical admission. This is a
    /// user command, never an access grant; recovery authorizes the source anew.
    func enqueueManualDownload(_ key: ResourceKey, source: ResourceMessageSource, now: Date = Date()) throws -> UUID {
        guard key.home == .room(source.location.roomID), (0..<MessageCommandLimits.maxMediaAttachments).contains(source.ordinal),
              now.timeIntervalSince1970.isFinite, now.timeIntervalSince1970 >= 0 else { throw ResourceStorageError.invalidRecord }
        return try databasePool.write { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT e.byte_count,e.checksum FROM resource_entries e
                WHERE e.home_kind='room' AND e.home_id=? AND e.media_id=? AND e.state='ready' AND e.checksum IS NOT NULL
                  AND EXISTS(SELECT 1 FROM resource_references r WHERE r.home_kind=e.home_kind AND r.home_id=e.home_id
                    AND r.media_id=e.media_id AND r.context_id=? AND r.ordinal=? AND
                """ + " " + GRDBLocalSyncStore.visibleResourceMessageReferenceSQL + ")",
                arguments: [source.location.roomID.rawValue,key.mediaID.rawValue,source.location.messageID.rawValue,source.ordinal]) else { throw ResourceStorageError.unavailable }
            let bytes: Int64 = row["byte_count"]
            let checksum = try ResourceChecksum(value: row["checksum"])
            let identity = checksum.value + ":" + String(bytes)
            if let existing = try Row.fetchOne(db, sql: """
                SELECT job_id,control,state,byte_count,sha256 FROM resource_download_jobs
                WHERE finished_at IS NULL AND (identity=? OR (media_id=? AND room_id=?)) ORDER BY created_at,job_id LIMIT 1
                """, arguments: [identity,key.mediaID.rawValue,source.location.roomID.rawValue]) {
                if existing["control"] as String == "pause" { throw ResourceDownloadControlError.paused }
                guard existing["control"] as String == "run", existing["state"] as String != "cancelled",
                      let id = UUID(uuidString: existing["job_id"]) else { throw ResourceTransferManagementError.actionUnavailable }
                if let expected: Int64 = existing["byte_count"] {
                    guard expected == bytes, existing["sha256"] as String? == checksum.value else { throw ResourceStorageError.integrityMismatch }
                }
                // Keep its source, controls, retry floor and charged attempts.
                // A repeated click cannot revive or reset a stopped round.
                try db.execute(sql: "UPDATE resource_download_jobs SET work_priority=MIN(work_priority,?) WHERE job_id=?",
                    arguments: [NetworkWorkPriority.interactive.rawValue,id.uuidString])
                return id
            }
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM resource_download_jobs WHERE finished_at IS NULL") ?? 0 < 16 else { throw ResourceStorageError.capacityExceeded }
            let id = UUID()
            try db.execute(sql: """
                INSERT INTO resource_download_jobs(job_id,media_id,room_id,message_id,transport,work_priority,
                    identity,byte_count,sha256,resume_requested,state,created_at)
                VALUES(?,?,?,?,'foreground',?,?,?, ?,1,'paused',?)
                """, arguments: [id.uuidString,key.mediaID.rawValue,source.location.roomID.rawValue,source.location.messageID.rawValue,
                    NetworkWorkPriority.interactive.rawValue,identity,bytes,checksum.value,now.timeIntervalSince1970])
            return id
        }
    }
}
