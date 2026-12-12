import Foundation
import IMCore

/// Durable metadata only. Neither this value nor its SQLite row contains a signed plan.
public struct ResourceTransferJob: Equatable, Sendable {
    public enum Action: String, Sendable { case create, status, upload, finalize, cancel, awaitingBackground }
    public enum Stage: String, Sendable { case prepared, transferring, processing, ready, paused, cancelled, rejected, expired }
    public let id: UUID
    public let request: ResourceUploadRequest
    public let localAssetID: LocalResourceAssetID
    public let session: ResourceUploadSession?
    public let stage: Stage
    public let cancellationRequested: Bool
    public let control: ResourceTransferControl
    public let attempts: Int
    public let retryAt: Date
    public let lastError: String?
    public let nextAction: Action
    public let actionAttempts: Int
    public let totalAttempts: Int
    public let roundDeadline: Date?
    public let pollAttempts: Int
    public let needsAttention: Bool
}

/// Immutable source metadata inserted atomically with its consuming send intent.
public struct ResourcePreparedUpload: Sendable {
    public let id: UUID
    public let request: ResourceUploadRequest
    public let localAssetID: LocalResourceAssetID
    public init(id: UUID, request: ResourceUploadRequest, localAssetID: LocalResourceAssetID) throws {
        self.id = id; self.request = request; self.localAssetID = localAssetID
    }
}

extension GRDBLocalSyncStore {
    public func prepareResourceTransfer(id: UUID, request: ResourceUploadRequest, localAssetID: LocalResourceAssetID, now: Date = Date()) throws -> ResourceTransferJob {
        try databasePool.write { db in
            try Self.prepareResourceTransfer(id: id, request: request, localAssetID: localAssetID, now: now, db: db)
        }
    }

    static func prepareResourceTransfer(id: UUID, request: ResourceUploadRequest, localAssetID: LocalResourceAssetID,
                                        adoptingFrom: LocalResourceOriginalConsumer? = nil, now: Date, db: Database) throws -> ResourceTransferJob {
        if let existing = try Self.readResourceTransfer(id, db: db) {
            guard existing.request == request, existing.localAssetID == localAssetID else { throw ResourceJournalError.conflict }
            return existing
        }
        guard let asset = try ResourceFileJournal.readAsset(localAssetID, db: db), asset.availability == .local,
              asset.checksum == request.checksum, asset.byteCount == request.byteCount,
              asset.contentType.value == request.contentType, asset.displayName == request.displayName,
              request.clientImageDimensions == nil || request.clientImageDimensions == asset.imageDimensions,
              request.clientDurationMilliseconds == nil || request.clientDurationMilliseconds == asset.durationMilliseconds,
              request.clientPreviews == nil || request.clientPreviews == asset.previews else { throw ResourceJournalError.conflict }
        let expectedPurpose: LocalResourceAssetPurpose
        switch request.usage {
        case .messageAttachment(let room): expectedPurpose = .messageDraft(room)
        case .groupAvatar(let room): expectedPurpose = .groupAvatar(room)
        case .userAvatar: expectedPurpose = .personalAvatar
        }
        guard asset.purpose == expectedPurpose else { throw ResourceJournalError.conflict }
        var origin = adoptingFrom
        if origin == nil, case .userAvatar = request.usage,
           let owner = try String.fetchOne(db, sql: "SELECT intent_id FROM profile_intents WHERE upload_job_id=? AND local_asset_id=? AND source_released=0 ORDER BY local_sequence DESC LIMIT 1",
                arguments: [id.uuidString,localAssetID.value.uuidString]), let ownerID = UUID(uuidString: owner) {
            origin = .profileIntent(ownerID)
        }
        try Self.requireResourceJobCapacity(db: db)
        try db.execute(sql: """
            INSERT INTO resource_transfer_jobs(job_id,operation_id,media_id,request,local_asset_id,stage,created_at)
            VALUES(?,?,?,?,?,'prepared',?)
            """, arguments: [id.uuidString, request.operationID.rawValue, request.mediaID.rawValue,
                              try JSONEncoder().encode(request), localAssetID.value.uuidString, try Self.commandRetryTimestamp(now)])
        _ = try Self.bindLocalResourceAsset(localAssetID, consumer: .upload(id), adoptingFrom: origin, relinquishSelection: true, db: db)
        return try Self.readResourceTransfer(id, db: db)!
    }

    public func resourceTransfer(id: UUID) throws -> ResourceTransferJob? {
        try databasePool.read { try Self.readResourceTransfer(id, db: $0) }
    }

    public func releasableResourceAssetID(id: UUID) throws -> LocalResourceAssetID? {
        try databasePool.read { db in
            try String.fetchOne(db, sql: "SELECT local_asset_id FROM resource_transfer_jobs j WHERE job_id=? AND \(Self.resourceSourceReleasePredicate)", arguments: [id.uuidString]).map {
                guard let uuid = UUID(uuidString: $0) else { throw ResourceJournalError.invalidRecord }; return .init(uuid)
            }
        }
    }

    public func releasableResourceJobs(limit: Int = 64) throws -> [UUID] {
        guard (1...256).contains(limit) else { throw ResourceJournalError.invalidRecord }
        return try databasePool.read { db in
            try String.fetchAll(db, sql: "SELECT job_id FROM resource_transfer_jobs j WHERE \(Self.resourceSourceReleasePredicate) ORDER BY job_id LIMIT ?", arguments: [limit]).map {
                guard let id = UUID(uuidString: $0) else { throw ResourceJournalError.invalidRecord }; return id
            }
        }
    }

    /// Releasing a logical source claim is one SQLite transaction. Physical
    /// retirement and user pins remain exclusively owned by ResourceFileStore.
    public func releaseResourceSource(id: UUID) throws {
        try databasePool.write { db in
            guard let job = try Self.readResourceTransfer(id, db: db),
                  try Bool.fetchOne(db, sql: "SELECT \(Self.resourceSourceReleasePredicate) FROM resource_transfer_jobs j WHERE job_id=?", arguments: [id.uuidString]) == true else { return }
            try Self.releaseLocalResourceAssetConsumer(job.localAssetID, consumer: .upload(id), db: db)
            try db.execute(sql: "UPDATE resource_transfer_jobs SET source_released=1 WHERE job_id=?", arguments: [id.uuidString])
            try Self.pruneResourceTransferHistory(db: db, now: Date())
        }
    }

    static let resourceSourceReleasePredicate = """
        j.stage IN ('ready','cancelled','rejected','expired') AND j.source_released=0 AND j.execution_owner IS NULL
        AND (j.stage IN ('cancelled','rejected','expired') OR j.cancellation_requested=1
          OR EXISTS(SELECT 1 FROM send_intent_dependencies d WHERE d.job_id=j.job_id)
          OR EXISTS(SELECT 1 FROM group_avatar_intents i WHERE i.upload_job_id=j.job_id)
          OR EXISTS(SELECT 1 FROM profile_intents i WHERE i.upload_job_id=j.job_id))
        AND NOT EXISTS(
            SELECT 1 FROM send_intent_dependencies d JOIN send_intents i USING(intent_id)
            LEFT JOIN operation_work c ON c.work_id=i.work_id
            WHERE d.job_id=j.job_id AND i.stage<>'cancelled'
              AND (i.stage<>'handedOff' OR c.execution_state IS NULL OR c.execution_state<>'committed')
        )
        AND NOT EXISTS(
            SELECT 1 FROM group_avatar_intents i WHERE i.upload_job_id=j.job_id
              AND (i.stage NOT IN ('committed','cancelled','closed') OR (i.stage='closed' AND i.closed_disposition='awaitingDecision'))
        )
        AND NOT EXISTS(SELECT 1 FROM profile_intents i WHERE i.upload_job_id=j.job_id AND i.source_released=0)
        """

    /// A successful PUT is a local progress receipt. Only the next authoritative
    /// status response may supply the parts sent with a finalize request.
    func recordUploadedPart(id: UUID, owner: UUID, generation: Int64, number: Int, bytes: Int64) throws {
        try databasePool.write { db in
            guard let job = try Self.readResourceTransfer(id, db: db), job.session?.generation == generation,
                  job.control == .run, !job.cancellationRequested, job.stage == .transferring,
                  job.request.clientModes.contains(.httpPartPut), bytes > 0, bytes <= job.request.byteCount,
                  try String.fetchOne(db, sql: "SELECT execution_owner FROM resource_transfer_jobs WHERE job_id=?",
                                      arguments: [id.uuidString]) == owner.uuidString
            else { throw ResourceJournalError.conflict }
            try db.execute(sql: """
                INSERT INTO resource_upload_part_receipts(job_id,part_number,generation,byte_count)
                VALUES(?,?,?,?) ON CONFLICT(job_id,part_number) DO UPDATE
                SET generation=excluded.generation,byte_count=excluded.byte_count
                """, arguments: [id.uuidString, number, generation, bytes])
        }
    }

    public func saveResourceSession(_ session: ResourceUploadSession, for id: UUID) throws {
        try databasePool.write { db in
            guard let job = try Self.readResourceTransfer(id, db: db),
                  !job.cancellationRequested,
                  ![.cancelled, .rejected, .expired].contains(job.stage) else { throw ResourceJournalError.conflict }
            try Self.requireResourceSessionBinding(session, job: job, db: db)
            let stage: ResourceTransferJob.Stage
            switch session.state {
            case .cancelled: stage = .cancelled
            case .expired: stage = .expired
            case .failed: stage = .rejected
            default:
                if session.resourceState == .ready { stage = .ready }
                else if session.resourceState == .rejected || session.resourceState == .deleted || session.resourceState == .deletionPending { stage = .rejected }
                else if session.state == .finalizing || session.state == .completed { stage = .processing }
                else { stage = .transferring }
            }
            guard job.stage != .ready || [.ready, .cancelled, .rejected, .expired].contains(stage) else { throw ResourceJournalError.conflict }
            try db.execute(sql: "DELETE FROM resource_upload_part_receipts WHERE job_id=?", arguments: [id.uuidString])
            let next: ResourceTransferJob.Action = (stage == .transferring) ? .upload : .status
            if stage == .ready, case .messageAttachment = job.request.usage, job.request.clientPreviews != nil {
                for slot in ResourcePreviewSlot.allCases {
                    try db.execute(sql: "INSERT OR IGNORE INTO resource_preview_jobs(job_id,slot) VALUES(?,?)",
                                   arguments: [id.uuidString, slot.rawValue])
                }
            }
            try db.execute(sql: "UPDATE resource_transfer_jobs SET session=?,stage=?,bindable_until=?,retry_at=MAX(server_retry_not_before,?),server_retry_not_before=MAX(server_retry_not_before,?),next_action=? WHERE job_id=?", arguments: [try JSONEncoder().encode(session), stage.rawValue, session.bindableUntil?.timeIntervalSince1970, session.retryNotBefore?.timeIntervalSince1970 ?? 0, session.retryNotBefore?.timeIntervalSince1970 ?? 0, next.rawValue, id.uuidString])
        }
    }

    public func retryResourceTransfer(id: UUID) throws {
        try databasePool.write { try Self.retryResourceTransfer(id: id, db: $0) }
    }

    static func retryResourceTransfer(id: UUID, db: Database) throws {
        try db.execute(sql: "UPDATE resource_transfer_jobs SET attempts=0,action_attempts=0,poll_attempts=0,background_attempts=0,round_deadline=NULL,needs_attention=0,retry_at=server_retry_not_before,last_error=NULL,next_action=CASE WHEN session IS NULL THEN 'create' ELSE 'status' END WHERE job_id=? AND stage='paused' AND execution_owner IS NULL AND cancellation_requested=0 AND user_control='run'", arguments: [id.uuidString])
    }

    public func requestResourceCancellation(id: UUID) throws -> ResourceTransferJob? {
        try databasePool.write { db in
            guard let job = try Self.readResourceTransfer(id, db: db),
                  try !Self.uploadHasLiveResourceConsumer(id, db: db) else { return nil }
            if job.cancellationRequested { return job }
            guard ![.ready,.cancelled,.rejected,.expired].contains(job.stage) else { return nil }
            try db.execute(sql: "UPDATE resource_transfer_jobs SET cancellation_requested=1,user_control='run',next_action=CASE WHEN EXISTS(SELECT 1 FROM background_transfer_tasks b WHERE b.job_id=resource_transfer_jobs.job_id AND b.state='active') THEN 'awaitingBackground' ELSE 'cancel' END,retry_at=server_retry_not_before,needs_attention=0,action_attempts=0,round_deadline=NULL WHERE job_id=?", arguments: [id.uuidString])
            return try Self.readResourceTransfer(id, db: db)
        }
    }

    public func confirmResourceCancellation(id: UUID, session: ResourceUploadSession) throws {
        try databasePool.write { db in
            guard let job = try Self.readResourceTransfer(id, db: db), job.cancellationRequested else { throw ResourceJournalError.conflict }
            try Self.requireResourceSessionBinding(session, job: job, db: db)
            // Completed means cancellation lost to completion; retain that fact,
            // without reactivating the cancelled send intent.
            guard [.cancelled, .completed, .expired, .failed].contains(session.state) else { throw ResourceJournalError.conflict }
            try db.execute(sql: "UPDATE resource_transfer_jobs SET session=?,stage=? WHERE job_id=?", arguments: [try JSONEncoder().encode(session), session.state == .completed ? "ready" : "cancelled", id.uuidString])
        }
    }

    public func pauseResourceTransfer(id: UUID, code: String, retryAt: Date) throws {
        guard ["network", "processing", "fileUnavailable", "rejected"].contains(code) else { throw ResourceJournalError.invalidRecord }
        try databasePool.write { db in
            try db.execute(sql: "UPDATE resource_transfer_jobs SET stage='paused',attempts=attempts+1,last_error=?,retry_at=? WHERE job_id=? AND stage NOT IN ('cancelled','rejected','expired','ready')", arguments: [code, try Self.commandRetryTimestamp(retryAt), id.uuidString])
        }
    }

    private static func requireResourceSessionBinding(_ session: ResourceUploadSession, job: ResourceTransferJob, db: Database) throws {
        guard job.request.mediaID == session.mediaID,
              job.session.map({ $0.locator == session.locator && $0.generation <= session.generation }) ?? true,
              let rawUser = try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton=1"),
              session.locator.home == job.request.usage.home(actorUserID: try UserID(rawUser)) else {
            throw ResourceJournalError.conflict
        }
    }
}

import GRDB
extension GRDBLocalSyncStore {
    static func readResourceTransfer(_ id: UUID, db: Database) throws -> ResourceTransferJob? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM resource_transfer_jobs WHERE job_id=?", arguments: [id.uuidString]),
              let stage = ResourceTransferJob.Stage(rawValue: row["stage"]) else { return nil }
        let bytes: Data? = row["session"]
        let requestBytes: Data = row["request"]
        let request = try JSONDecoder().decode(ResourceUploadRequest.self, from: requestBytes)
        let session = try bytes.map { try JSONDecoder().decode(ResourceUploadSession.self, from: $0) }
        let deadline: Double? = row["round_deadline"]
        let nextAction = ResourceTransferJob.Action(rawValue: row["next_action"]) ?? .status
        let token: String = row["local_asset_id"]
        guard let assetUUID = UUID(uuidString: token) else { throw ResourceJournalError.invalidRecord }
        let cancellation: Bool = row["cancellation_requested"]
        let attempts: Int = row["attempts"]
        let retryTimestamp: Double = row["retry_at"]
        let lastError: String? = row["last_error"]
        let actionAttempts: Int = row["action_attempts"]
        let totalAttempts: Int = row["total_attempts"]
        let pollAttempts: Int = row["poll_attempts"]
        let needsAttention: Bool = row["needs_attention"]
        let roundDeadline = deadline.map { Date(timeIntervalSince1970: $0) }
        guard let control = ResourceTransferControl(rawValue: row["user_control"]) else { throw ResourceJournalError.invalidRecord }
        return ResourceTransferJob(id: id, request: request, localAssetID: .init(assetUUID), session: session,
            stage: stage, cancellationRequested: cancellation, control: control, attempts: attempts,
            retryAt: Date(timeIntervalSince1970: retryTimestamp), lastError: lastError,
            nextAction: nextAction, actionAttempts: actionAttempts, totalAttempts: totalAttempts,
            roundDeadline: roundDeadline, pollAttempts: pollAttempts, needsAttention: needsAttention)
    }
}

extension GRDBLocalSyncStore {
    public func pendingResourceCancellations() throws -> [UUID] {
        try databasePool.read { db in
            try String.fetchAll(db, sql: "SELECT job_id FROM resource_transfer_jobs WHERE cancellation_requested=1 AND stage NOT IN ('cancelled','ready','expired','rejected') ORDER BY created_at LIMIT 16").map {
                guard let id = UUID(uuidString: $0) else { throw ResourceJournalError.invalidRecord }; return id
            }
        }
    }
}
