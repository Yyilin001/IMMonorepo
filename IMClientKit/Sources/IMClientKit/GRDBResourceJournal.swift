import Foundation
import GRDB
import IMCore

extension GRDBLocalSyncStore {
    static let resourceJournalSchemaSQL = """
        CREATE TABLE resource_transfer_jobs (
            job_id TEXT PRIMARY KEY, operation_id TEXT NOT NULL UNIQUE,
            media_id TEXT NOT NULL UNIQUE, request BLOB NOT NULL,
            local_asset_id TEXT NOT NULL REFERENCES resource_local_assets(asset_id), session BLOB,
            stage TEXT NOT NULL CHECK(stage IN ('prepared','transferring','processing','ready','paused','cancelled','rejected','expired')),
            cancellation_requested INTEGER NOT NULL DEFAULT 0 CHECK(cancellation_requested IN (0,1)),
            attempts INTEGER NOT NULL DEFAULT 0 CHECK(attempts >= 0),
            retry_at REAL NOT NULL DEFAULT 0, server_retry_not_before REAL NOT NULL DEFAULT 0, last_error TEXT,
            next_action TEXT NOT NULL DEFAULT 'create' CHECK(next_action IN ('create','status','upload','finalize','cancel','awaitingBackground')),
            action_attempts INTEGER NOT NULL DEFAULT 0 CHECK(action_attempts >= 0),
            total_attempts INTEGER NOT NULL DEFAULT 0 CHECK(total_attempts >= 0),
            background_attempts INTEGER NOT NULL DEFAULT 0 CHECK(background_attempts>=0),
            round_deadline REAL, poll_attempts INTEGER NOT NULL DEFAULT 0 CHECK(poll_attempts >= 0),
            needs_attention INTEGER NOT NULL DEFAULT 0 CHECK(needs_attention IN (0,1)),
            user_control TEXT NOT NULL DEFAULT 'run' CHECK(user_control IN ('run','pause')),
            execution_owner TEXT,
            source_released INTEGER NOT NULL DEFAULT 0 CHECK(source_released IN (0,1)),
            finished_at REAL CHECK(finished_at>=0), history_retired INTEGER NOT NULL DEFAULT 0 CHECK(history_retired IN (0,1)),
            bindable_until REAL, created_at REAL NOT NULL
        );
        CREATE INDEX resource_transfer_active_admission ON resource_transfer_jobs(job_id)
            WHERE stage NOT IN ('ready','cancelled','rejected','expired');
        CREATE INDEX resource_transfer_due ON resource_transfer_jobs(retry_at, created_at, job_id)
            WHERE stage NOT IN ('ready','cancelled','rejected','expired') AND needs_attention=0 AND user_control='run' AND execution_owner IS NULL AND next_action<>'awaitingBackground';
        CREATE INDEX resource_staging_release_candidates ON resource_transfer_jobs(job_id) WHERE stage='ready' AND source_released=0;
        CREATE INDEX resource_jobs_local_file ON resource_transfer_jobs(local_asset_id);
        CREATE TRIGGER resource_transfer_finished AFTER UPDATE OF stage ON resource_transfer_jobs
            WHEN NEW.stage IN ('ready','cancelled') AND NEW.finished_at IS NULL
            BEGIN UPDATE resource_transfer_jobs SET finished_at=unixepoch('subsec') WHERE job_id=NEW.job_id; END;
        CREATE INDEX resource_transfer_history ON resource_transfer_jobs(finished_at DESC,job_id DESC)
            WHERE finished_at IS NOT NULL AND history_retired=0;
        CREATE INDEX resource_transfer_retired ON resource_transfer_jobs(finished_at,job_id)
            WHERE history_retired=1 AND stage IN ('ready','cancelled') AND source_released=1 AND execution_owner IS NULL;
        CREATE INDEX resource_transfer_created ON resource_transfer_jobs(created_at DESC,job_id DESC);
        CREATE TABLE resource_upload_part_receipts (
            job_id TEXT NOT NULL REFERENCES resource_transfer_jobs(job_id) ON DELETE CASCADE,
            part_number INTEGER NOT NULL CHECK(part_number BETWEEN 1 AND 10000),
            generation INTEGER NOT NULL CHECK(generation>0),
            byte_count INTEGER NOT NULL CHECK(byte_count BETWEEN 1 AND 16777216),
            PRIMARY KEY(job_id, part_number)
        );
        CREATE TABLE resource_preview_jobs (
            job_id TEXT NOT NULL REFERENCES resource_transfer_jobs(job_id) ON DELETE CASCADE,
            slot TEXT NOT NULL CHECK(slot IN ('thumbnail','poster')),
            attempts INTEGER NOT NULL DEFAULT 0 CHECK(attempts BETWEEN 0 AND 5),
            retry_at REAL NOT NULL DEFAULT 0, completed INTEGER NOT NULL DEFAULT 0 CHECK(completed IN (0,1)),
            PRIMARY KEY(job_id,slot)
        );
        CREATE INDEX resource_preview_due ON resource_preview_jobs(retry_at, job_id, slot)
            WHERE completed=0 AND attempts<5;
        CREATE TABLE background_transfer_session(singleton INTEGER PRIMARY KEY CHECK(singleton=1),session_id TEXT NOT NULL UNIQUE);
        CREATE TABLE background_transfer_tasks(
            mapping_id TEXT PRIMARY KEY,session_id TEXT NOT NULL,job_id TEXT NOT NULL REFERENCES resource_transfer_jobs(job_id),
            activation_id TEXT NOT NULL,task_identifier INTEGER NOT NULL,source_token TEXT NOT NULL,
            part_number INTEGER CHECK(part_number BETWEEN 1 AND 32),expected_bytes INTEGER NOT NULL CHECK(expected_bytes>0 AND expected_bytes<=268435456 AND (part_number IS NULL OR expected_bytes<=8388608)),
            expires_at REAL NOT NULL,origin_digest TEXT NOT NULL,state TEXT NOT NULL CHECK(state IN ('active','completed')),
            created_at REAL NOT NULL,UNIQUE(session_id,task_identifier));
        CREATE INDEX background_transfer_job ON background_transfer_tasks(job_id);
        CREATE UNIQUE INDEX background_transfer_active_job ON background_transfer_tasks(job_id) WHERE state='active';
        CREATE TABLE send_intents (
            freeze_sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            intent_id TEXT NOT NULL UNIQUE, client_message_id TEXT NOT NULL UNIQUE,
            room_id TEXT NOT NULL, text TEXT NOT NULL,
            mentions TEXT NOT NULL, entities TEXT NOT NULL, reply_to TEXT,
            stage TEXT NOT NULL CHECK(stage IN ('preparing','handedOff','cancelled')),
            replacement_of TEXT REFERENCES send_intents(intent_id),
            work_id TEXT REFERENCES operation_work(work_id),
            payload_bytes INTEGER NOT NULL CHECK(typeof(payload_bytes)='integer' AND payload_bytes>=0),
            admission_deadline INTEGER NOT NULL CHECK(typeof(admission_deadline)='integer' AND admission_deadline>0),
            retry_at REAL NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0 CHECK(attempts>=0),
            created_at REAL NOT NULL
        );
        CREATE INDEX send_intents_room_stage ON send_intents(stage,room_id,created_at);
        CREATE INDEX send_intents_pending_order ON send_intents(room_id,freeze_sequence)
            WHERE stage='preparing' AND attempts<5;
        CREATE UNIQUE INDEX send_intent_replacement ON send_intents(replacement_of) WHERE replacement_of IS NOT NULL;
        CREATE TABLE send_intent_dependencies (
            intent_id TEXT NOT NULL REFERENCES send_intents(intent_id),
            ordinal INTEGER NOT NULL CHECK(ordinal >= 0),
            job_id TEXT NOT NULL REFERENCES resource_transfer_jobs(job_id),
            PRIMARY KEY(intent_id, ordinal), UNIQUE(intent_id, job_id)
        );
        CREATE INDEX send_intent_file_consumers ON send_intent_dependencies(job_id,intent_id);
        """

    static let resourceImportSchemaSQL = """
        CREATE TABLE resource_import_jobs (
            job_id TEXT PRIMARY KEY, request BLOB NOT NULL, status BLOB,
            cancellation_requested INTEGER NOT NULL DEFAULT 0 CHECK(cancellation_requested IN (0,1)),
            user_control TEXT NOT NULL DEFAULT 'run' CHECK(user_control IN ('run','pause')),
            stage TEXT NOT NULL CHECK(stage IN ('pending','copying','processing','ready','cancelled','failed')),
            attempts INTEGER NOT NULL DEFAULT 0 CHECK(attempts >= 0),
            retry_at REAL NOT NULL DEFAULT 0, server_retry_not_before REAL NOT NULL DEFAULT 0, poll_attempts INTEGER NOT NULL DEFAULT 0 CHECK(poll_attempts>=0),
            round_deadline REAL, execution_owner TEXT, created_at REAL NOT NULL,
            finished_at REAL CHECK(finished_at>=0), history_retired INTEGER NOT NULL DEFAULT 0 CHECK(history_retired IN (0,1))
        );
        CREATE INDEX resource_import_active_admission ON resource_import_jobs(job_id)
            WHERE stage NOT IN ('ready','cancelled','failed');
        CREATE TRIGGER resource_import_finished AFTER UPDATE OF stage ON resource_import_jobs
            WHEN NEW.stage IN ('ready','cancelled') AND NEW.finished_at IS NULL
            BEGIN UPDATE resource_import_jobs SET finished_at=unixepoch('subsec') WHERE job_id=NEW.job_id; END;
        CREATE INDEX resource_import_history ON resource_import_jobs(finished_at DESC,job_id DESC)
            WHERE finished_at IS NOT NULL AND history_retired=0;
        CREATE INDEX resource_import_retired ON resource_import_jobs(finished_at,job_id)
            WHERE history_retired=1 AND stage IN ('ready','cancelled') AND execution_owner IS NULL;
        CREATE INDEX resource_import_created ON resource_import_jobs(created_at DESC,job_id DESC);
        CREATE INDEX resource_import_due ON resource_import_jobs(retry_at,created_at,job_id)
            WHERE stage NOT IN ('ready','cancelled','failed') AND attempts<5 AND user_control='run';
        CREATE TABLE send_intent_import_dependencies (
            intent_id TEXT NOT NULL REFERENCES send_intents(intent_id),
            ordinal INTEGER NOT NULL CHECK(ordinal >= 0),
            job_id TEXT NOT NULL REFERENCES resource_import_jobs(job_id),
            PRIMARY KEY(intent_id,ordinal), UNIQUE(intent_id,job_id)
        );
        CREATE INDEX send_intent_import_job ON send_intent_import_dependencies(job_id,intent_id);
        """

    static func restoreArchivedConversationToInbox(roomID: RoomID, now: Date, db: Database) throws {
        guard let rawAccount = try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton=1") else { return }
        let account = try UserID(rawAccount)
        let target = try personalPreferenceTarget(accountID: account,
            fallback: .conversation(roomID: roomID, isPinned: false, isArchived: false, muteUntil: nil), now: now, db: db)
        guard case .conversation(_, let pinned, true, let mute) = target else { return }
        _ = try enqueuePersonalPreference(accountID: account,
            target: .conversation(roomID: roomID, isPinned: pinned, isArchived: false, muteUntil: mute), now: now, db: db)
    }

    public func freezeSendIntent(_ intent: SendIntent, resources: [ResourcePreparedUpload] = [], imports: [UUID: ResourceImportRequest] = [:], now: Date = Date(), originalCreatedAt: Date? = nil) throws {
        guard intent.stage == .preparing else { throw ResourceJournalError.conflict }
        guard resources.count + imports.count <= MessageCommandLimits.maxMediaAttachments,
              Set(imports.keys).isDisjoint(with: resources.map(\.id)),
              imports.allSatisfy({ intent.attachmentJobIDs.contains($0.key) && $0.value.targetUsage == .messageAttachment(intent.roomID) }),
              Set(resources.map(\.id)).count == resources.count,
              resources.allSatisfy({ intent.attachmentJobIDs.contains($0.id) && $0.request.usage == .messageAttachment(intent.roomID) }) else { throw ResourceJournalError.invalidRecord }
        try databasePool.write { db in
            try Task.checkCancellation()
            for (id, request) in imports {
                try Self.prepareResourceImport(id: id, request: request, now: now, db: db)
            }
            for resource in resources {
                _ = try Self.prepareResourceTransfer(id: resource.id, request: resource.request, localAssetID: resource.localAssetID, now: now, db: db)
            }
            if let existing = try Self.readSendIntent(intent.id, db: db) {
                guard existing.roomID == intent.roomID, existing.clientMessageID == intent.clientMessageID,
                      existing.text == intent.text, existing.mentions == intent.mentions,
                      existing.entities == intent.entities, existing.replyTo == intent.replyTo,
                      existing.attachmentJobIDs == intent.attachmentJobIDs else { throw ResourceJournalError.conflict }
                return
            }
            // A send is also an explicit return to this conversation. Freeze
            // both intents atomically, including text and attachment sends.
            try Self.restoreArchivedConversationToInbox(roomID: intent.roomID, now: now, db: db)
            let deadline=try Self.messageSendDeadline(now:now)
            let reservation=try Self.messageSendReservation(intent,deadline:deadline,db:db)
            try Self.requireMessageRoomCapacity(room:intent.roomID,db:db)
            try Self.requireOperationCapacity(adding:reservation,db:db)
            try db.execute(sql: """
                INSERT INTO send_intents(intent_id,client_message_id,room_id,text,mentions,entities,reply_to,stage,created_at,payload_bytes,admission_deadline)
                VALUES(?,?,?,?,?,?,?,'preparing',?,?,?)
                """, arguments: [intent.id.uuidString, intent.clientMessageID.rawValue, intent.roomID.rawValue, intent.text,
                                  try Self.encodeMentions(intent.mentions), try Self.encodeEntities(intent.entities, text: intent.text),
                                  intent.replyTo?.messageID.rawValue, try Self.commandRetryTimestamp(originalCreatedAt ?? now),reservation,Int64(deadline)])
            for (ordinal, job) in intent.attachmentJobIDs.enumerated() {
                let importedJob = try Self.readResourceImport(job, db: db)
                let uploadJob = try Self.readResourceTransfer(job, db: db)
                // Bare dependency IDs are admitted only when their kind is
                // unambiguous. The chosen dependency table then freezes it.
                guard importedJob == nil || uploadJob == nil else { throw ResourceJournalError.conflict }
                if let importedJob {
                    guard !importedJob.cancellationRequested,
                          importedJob.request.targetUsage == .messageAttachment(intent.roomID) else { throw ResourceJournalError.conflict }
                }
                let imported = importedJob != nil
                if !imported {
                    guard let uploadJob, uploadJob.request.usage == .messageAttachment(intent.roomID),
                          try Bool.fetchOne(db, sql: "SELECT source_released=0 AND cancellation_requested=0 FROM resource_transfer_jobs WHERE job_id=?",
                        arguments: [job.uuidString]) == true else { throw ResourceJournalError.conflict }
                }
                let table = imported ? "send_intent_import_dependencies" : "send_intent_dependencies"
                try db.execute(sql: "INSERT INTO \(table)(intent_id,ordinal,job_id) VALUES(?,?,?)", arguments: [intent.id.uuidString, ordinal, job.uuidString])
            }
        }
    }

    public func preparingSendIntents(in roomID: RoomID? = nil, limit: Int = 64) throws -> [SendIntent] {
        guard (1...256).contains(limit) else { throw ResourceJournalError.invalidRecord }
        return try databasePool.read { db in
            let query = roomID == nil
                ? "SELECT intent_id FROM send_intents WHERE stage = 'preparing' ORDER BY created_at LIMIT ?"
                : "SELECT intent_id FROM send_intents WHERE stage = 'preparing' AND room_id=? ORDER BY created_at LIMIT ?"
            let arguments: StatementArguments = roomID.map { [$0.rawValue, limit] } ?? [limit]
            return try String.fetchAll(db, sql: query, arguments: arguments).map {
                guard let id = UUID(uuidString: $0), let intent = try Self.readSendIntent(id, db: db) else { throw ResourceJournalError.invalidRecord }
                return intent
            }
        }
    }

    /// Exact lookup for page actions; room/account result windows must never decide intent stage.
    public func preparingSendIntent(id: UUID) throws -> SendIntent? {
        try databasePool.read { db in
            guard let intent = try Self.readSendIntent(id, db: db), intent.stage == .preparing else { return nil }
            return intent
        }
    }

    public func sendIntentNeedsAttention(id: UUID) throws -> Bool {
        try databasePool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT w.scheduling_state='needsAttention' FROM send_intents i
                JOIN operation_work w ON w.work_id=i.work_id
                WHERE i.intent_id=? AND i.stage='handedOff'
                """, arguments: [id.uuidString]) ?? false
        }
    }

    public func submittedSendIntents(in roomID:RoomID,limit:Int=64,offset:Int=0) throws -> [SubmittedSendIntent] {
        guard (1...256).contains(limit), offset >= 0, offset <= Int.max - limit else { throw ResourceJournalError.invalidRecord }
        return try databasePool.read { db in
            return try Self.readSubmittedSendIntents(in: roomID, limit: limit, offset: offset, db: db)
        }
    }

    static func readSubmittedSendIntents(in roomID: RoomID, limit: Int, offset: Int, db: Database) throws -> [SubmittedSendIntent] {
        return try Row.fetchAll(db,sql:"""
            SELECT i.intent_id,i.created_at,i.text,w.execution_state,w.scheduling_state FROM send_intents i
            JOIN operation_work w ON w.work_id=i.work_id
            JOIN message_send_operations m ON m.work_id=w.work_id
            WHERE i.stage='handedOff' AND i.room_id=? AND \(Self.submittedSendVisibilityPredicate)
            ORDER BY CASE WHEN w.scheduling_state='finished' AND NOT (w.execution_state='committed' AND m.accepted_projection_observed=0) THEN 1 ELSE 0 END,
                CASE WHEN w.scheduling_state='finished' AND NOT (w.execution_state='committed' AND m.accepted_projection_observed=0) THEN -i.created_at ELSE i.created_at END,
                i.intent_id LIMIT ? OFFSET ?
            """,arguments:[roomID.rawValue,limit,offset]).map { row in
                guard let id=UUID(uuidString:row["intent_id"]) else { throw ResourceJournalError.invalidRecord }
                let state:String=row["execution_state"],schedule:String=row["scheduling_state"]
                let status:SubmittedSendIntent.Status = state=="committed" ? .acceptedAwaitingProjection : schedule=="needsAttention" ? .needsAttention
                    : state=="closed" ? .closed : state=="expiredUnsubmitted" ? .expiredUnsubmitted
                    : state=="rejected" ? .rejected : state=="conflicted" ? .needsAttention
                    : schedule=="waitingForNetwork" ? .waitingForNetwork
                    : schedule=="waitingForAuthentication" ? .waitingForAuthentication
                    : state=="awaitingConfirmation" || state=="submitting" || state=="processing" ? .confirmingOutcome : .pending
                return .init(id:id,createdAt:Date(timeIntervalSince1970:row["created_at"]),text:row["text"],status:status)
            }
    }

    /// The ready preflight and outbox insert share one transaction. Once handed off,
    /// no new media IDs may be substituted, including after a resource TTL expires.
    @discardableResult
    public func handOffSendIntent(_ id: UUID, now: Date = Date(), limits:OperationWorkLimits = .init()) throws -> ClientMessageID {
        try databasePool.write { db in
            guard let intent = try Self.readSendIntent(id, db: db) else { throw ResourceJournalError.invalidRecord }
            if intent.stage == .handedOff { return intent.clientMessageID }
            guard intent.stage == .preparing else { throw ResourceJournalError.conflict }
            if intent.attachmentJobIDs.isEmpty,
               try Bool.fetchOne(db, sql: "SELECT \(Self.earlierTextPending) FROM send_intents s WHERE s.intent_id=?",
                                 arguments: [id.uuidString]) == true {
                throw ResourceJournalError.dependencyNotReady
            }
            var media: [MediaReference] = []
            let importDependencies = try Self.sendImportDependencyIDs(id, db: db)
            for job in intent.attachmentJobIDs {
                if importDependencies.contains(job) {
                    guard let imported = try Self.readResourceImport(job, db: db),
                          !imported.cancellationRequested, imported.request.targetUsage == .messageAttachment(intent.roomID),
                          let status = imported.status, status.state == .ready else { throw ResourceJournalError.dependencyNotReady }
                    guard let until = status.bindableUntilUnixMilliseconds, Double(until) / 1_000 > now.timeIntervalSince1970 else { throw ResourceJournalError.bindingExpired }
                    media.append(.init(mediaID: status.mediaID))
                    continue
                }
                guard let transfer = try Self.readResourceTransfer(job, db: db), !transfer.cancellationRequested,
                      transfer.request.usage == .messageAttachment(intent.roomID), transfer.stage == .ready else { throw ResourceJournalError.dependencyNotReady }
                guard let deadline = transfer.session?.bindableUntil, deadline > now else { throw ResourceJournalError.bindingExpired }
                media.append(.init(mediaID: transfer.request.mediaID))
            }
            guard let deadline=try Int64.fetchOne(db,sql:"SELECT admission_deadline FROM send_intents WHERE intent_id=?",arguments:[id.uuidString]),deadline>0 else { throw OperationWorkError.invalidRecord }
            let submissionDeadline: UInt64
            if let anchor = commandTimeAnchor {
                submissionDeadline = try anchor.submissionDeadline(localDeadline: UInt64(deadline), localNow: now,
                    maximumRemainingSeconds: 86_395)
            } else { submissionDeadline = UInt64(deadline) }
            let command=try Self.messageSendEnvelope(intent,media:media,deadline:submissionDeadline,db:db)
            // Transfer the preparation reservation atomically, so a full queue still permits its own handoff.
            try db.execute(sql: "UPDATE send_intents SET stage='handedOff' WHERE intent_id=?", arguments: [id.uuidString])
            let workID=try Self.insertMessageSendWork(command,intentID:id,now:now,limits:limits,db:db)
            // Retry scheduling remains in the local clock domain; the immutable
            // command envelope carries the separately anchored server deadline.
            try db.execute(sql: "UPDATE operation_work SET admission_deadline=? WHERE work_id=?",
                arguments: [Double(deadline) / 1000, workID.uuidString])
            try db.execute(sql:"UPDATE send_intents SET work_id=? WHERE intent_id=?",arguments:[workID.uuidString,id.uuidString])
            return intent.clientMessageID
        }
    }

    @discardableResult
    public func cancelSendIntent(_ id: UUID) throws -> [UUID] {
        try databasePool.write { db in
            guard let intent = try Self.readSendIntent(id, db: db) else { throw ResourceJournalError.invalidRecord }
            guard intent.stage != .handedOff else { throw ResourceJournalError.alreadyHandedOff }
            guard intent.stage != .cancelled else { return [] }
            return try Self.withdrawSendPreparations([id], db: db)
        }
    }

    /// Explicit user retry. Only the permanent negative receipt authorizes a
    /// replacement; repeated taps/crash recovery return the same replacement.
    public func replaceProvenUnsentSendIntent(_ id: UUID, now: Date = Date()) throws -> UUID {
        try databasePool.write { db in
            if let existing=try String.fetchOne(db,sql:"SELECT intent_id FROM send_intents WHERE replacement_of=?",arguments:[id.uuidString]) {
                guard let result=UUID(uuidString:existing) else {throw ResourceJournalError.invalidRecord};return result
            }
            let original=try Self.requireProvenUnsentSendIntent(id,db:db)
            return try Self.replaceUnsentSendIntent(original, now: now, createdAt: now, db: db)
        }
    }

    /// Only callers holding a durable local-unsubmitted fact or a permanent
    /// negative outcome may enter. Consumer handoff and retirement are atomic.
    static func replaceUnsentSendIntent(_ original: SendIntent, now: Date, createdAt: Date, db: Database) throws -> UUID {
        let id = original.id
        try Self.restoreArchivedConversationToInbox(roomID: original.roomID, now: now, db: db)
        let replacementID=UUID(), clientID=UUID()
        let deadline=try Self.messageSendDeadline(now:now)
        try db.execute(sql:"""
            INSERT INTO send_intents(intent_id,client_message_id,room_id,text,mentions,entities,reply_to,stage,created_at,replacement_of,payload_bytes,admission_deadline)
            VALUES(?,?,?,?,?,?,?,'preparing',?,?,0,?)
            """,arguments:[replacementID.uuidString,clientID.uuidString,original.roomID.rawValue,original.text,
                try Self.encodeMentions(original.mentions),try Self.encodeEntities(original.entities,text:original.text),
                original.replyTo?.messageID.rawValue,try Self.commandRetryTimestamp(createdAt),id.uuidString,Int64(deadline)])
        let importDependencies = try Self.sendImportDependencyIDs(id, db: db)
        for (ordinal,oldID) in original.attachmentJobIDs.enumerated() {
            let newID=UUID()
            if !importDependencies.contains(oldID), let old=try Self.readResourceTransfer(oldID,db:db) {
                let request=try ResourceUploadRequest(operationID:.init(uuid:UUID()),mediaID:.init(uuid:UUID()),
                    usage:old.request.usage,contentType:old.request.contentType,byteCount:old.request.byteCount,
                    checksum:old.request.checksum,clientModes:old.request.clientModes,displayName:old.request.displayName,
                    clientImageDimensions:old.request.clientImageDimensions,
                    clientDurationMilliseconds:old.request.clientDurationMilliseconds,
                    clientPreviews:old.request.clientPreviews)
                guard try Bool.fetchOne(db,sql:"SELECT source_released=0 FROM resource_transfer_jobs WHERE job_id=?",arguments:[oldID.uuidString]) == true
                else {throw ResourceJournalError.invalidRecord}
                // Share the immutable local file; its release predicate includes every job using it.
                _ = try Self.prepareResourceTransfer(id: newID, request: request, localAssetID: old.localAssetID, adoptingFrom: .upload(old.id), now: now, db: db)
                try db.execute(sql:"INSERT INTO send_intent_dependencies(intent_id,ordinal,job_id) VALUES(?,?,?)",arguments:[replacementID.uuidString,ordinal,newID.uuidString])
            } else if importDependencies.contains(oldID), let old=try Self.readResourceImport(oldID,db:db) {
                let request=try ResourceImportRequest(operationID:.init(uuid:UUID()),source:old.request.source,
                    targetUsage:old.request.targetUsage,targetMediaID:.init(uuid:UUID()))
                try Self.prepareResourceImport(id: newID, request: request, now: now, db: db)
                try db.execute(sql:"INSERT INTO send_intent_import_dependencies(intent_id,ordinal,job_id) VALUES(?,?,?)",arguments:[replacementID.uuidString,ordinal,newID.uuidString])
            } else {throw ResourceJournalError.invalidRecord}
        }
        guard let replacement=try Self.readSendIntent(replacementID,db:db) else { throw ResourceJournalError.invalidRecord }
        let reservation=try Self.messageSendReservation(replacement,deadline:deadline,db:db)
        // Transfer the old preparation's admission credit in this same
        // transaction; a full queue must still permit its own replacement.
        try db.execute(sql:"UPDATE send_intents SET stage='cancelled' WHERE intent_id=?",arguments:[id.uuidString])
        try Self.requireMessageRoomCapacity(room:original.roomID,excludingIntent:replacementID,db:db)
        try Self.requireOperationCapacity(adding:reservation,excludingIntent:replacementID,db:db)
        try db.execute(sql:"UPDATE send_intents SET payload_bytes=? WHERE intent_id=?",arguments:[reservation,replacementID.uuidString])
        return replacementID
    }

    static func preparedSendNeedsRenewal(_ intent: SendIntent, now: Date, db: Database) throws -> Bool {
        let time = try commandRetryTimestamp(now)
        guard let deadline = try Int64.fetchOne(db, sql: "SELECT admission_deadline FROM send_intents WHERE intent_id=?",
            arguments: [intent.id.uuidString]) else { throw ResourceJournalError.invalidRecord }
        if Double(deadline) / 1000 <= time { return true }
        let imports = try sendImportDependencyIDs(intent.id, db: db)
        for id in intent.attachmentJobIDs {
            if imports.contains(id) {
                guard let job = try readResourceImport(id, db: db) else { throw ResourceJournalError.invalidRecord }
                if let until = job.status?.bindableUntilUnixMilliseconds, Double(until) / 1000 <= time { return true }
            } else {
                guard let job = try readResourceTransfer(id, db: db) else { throw ResourceJournalError.invalidRecord }
                if job.stage == .expired || job.session?.bindableUntil.map({ $0 <= now }) == true { return true }
            }
        }
        return false
    }

    public func abandonProvenUnsentSendIntent(_ id: UUID) throws {
        try databasePool.write { db in
            _ = try Self.requireProvenUnsentSendIntent(id,db:db)
            try db.execute(sql:"UPDATE send_intents SET stage='cancelled' WHERE intent_id=?",arguments:[id.uuidString])
        }
    }

    private static func requireProvenUnsentSendIntent(_ id:UUID,db:Database) throws -> SendIntent {
        guard let original=try readSendIntent(id,db:db),original.stage == .handedOff,
            let row=try Row.fetchOne(db,sql:"SELECT w.* FROM send_intents i JOIN operation_work w ON w.work_id=i.work_id WHERE i.intent_id=?",arguments:[id.uuidString]) else { throw ResourceJournalError.conflict }
        let work=try decodeOperationWork(row)
        // This is a local admission fact, not a fabricated remote rejection.
        // Once submission has started, only a bound permanent receipt suffices.
        if work.execution == .expiredUnsubmitted, !work.submissionStarted, work.scheduling == .finished {
            return original
        }
        guard let data=row["terminal_receipt"] as Data? else { throw ResourceJournalError.conflict }
        let receipt=try JSONDecoder().decode(MessageSendOperationReceipt.self,from:data)
        guard receipt.validates(identity:work.identity,fingerprint:work.fingerprint) else {
            throw ResourceJournalError.conflict
        }
        switch (work.execution, receipt.outcome) {
        case (.rejected, .rejected): break
        default: throw ResourceJournalError.conflict
        }
        return original
    }

    private static func sendImportDependencyIDs(_ id: UUID, db: Database) throws -> Set<UUID> {
        Set(try String.fetchAll(db, sql: "SELECT job_id FROM send_intent_import_dependencies WHERE intent_id=?",
            arguments: [id.uuidString]).map {
                guard let value = UUID(uuidString: $0) else { throw ResourceJournalError.invalidRecord }
                return value
            })
    }

    static func readSendIntent(_ id: UUID, db: Database) throws -> SendIntent? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM send_intents WHERE intent_id=?", arguments: [id.uuidString]) else { return nil }
        let jobs = try String.fetchAll(db, sql: "SELECT job_id,ordinal FROM send_intent_dependencies WHERE intent_id=? UNION ALL SELECT job_id,ordinal FROM send_intent_import_dependencies WHERE intent_id=? ORDER BY ordinal", arguments: [id.uuidString, id.uuidString]).map {
            guard let id = UUID(uuidString: $0) else { throw ResourceJournalError.invalidRecord }; return id
        }
        guard let stage = SendIntent.Stage(rawValue: row["stage"]) else { throw ResourceJournalError.invalidRecord }
        let reply: String? = row["reply_to"]
        return try .init(id: id, roomID: .init(row["room_id"]), clientMessageID: .init(row["client_message_id"]), text: row["text"], mentions: decodeMentions(row["mentions"]), entities: decodeEntities(row["entities"], text: row["text"]), replyTo: reply.map { try .init(messageID: .init($0)) }, attachmentJobIDs: jobs, stage: stage)
    }
}
