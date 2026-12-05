import Foundation
import GRDB
import IMCore

extension GRDBLocalSyncStore {
    static let profileIntentSchemaSQL = """
        CREATE TABLE profile_intents (
            local_sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            intent_id TEXT NOT NULL UNIQUE,
            account_id TEXT NOT NULL,
            payload BLOB NOT NULL CHECK(length(payload)<=65536),
            payload_bytes INTEGER NOT NULL CHECK(payload_bytes>0 AND payload_bytes<=65536),
            work_id TEXT UNIQUE REFERENCES operation_work(work_id) ON DELETE RESTRICT,
            preparation_next_at REAL, preparation_error TEXT, preparation_attempts INTEGER NOT NULL DEFAULT 0,
            local_asset_id TEXT REFERENCES resource_local_assets(asset_id), upload_job_id TEXT, import_job_id TEXT REFERENCES resource_import_jobs(job_id), source_released INTEGER NOT NULL DEFAULT 0 CHECK(source_released IN (0,1)),
            local_terminal TEXT CHECK(local_terminal IN ('expiredUnsubmitted','cancelledLocally','preparationFailed')),
            created_at REAL NOT NULL DEFAULT (unixepoch('subsec')),
            CHECK(local_terminal IS NULL OR work_id IS NULL),
            CHECK(upload_job_id IS NULL OR import_job_id IS NULL),
            CHECK(import_job_id IS NULL OR local_asset_id IS NULL)
        );
        CREATE INDEX profile_intents_order ON profile_intents(account_id,local_sequence);
        CREATE INDEX profile_intent_import ON profile_intents(import_job_id) WHERE import_job_id IS NOT NULL;
        CREATE INDEX profile_intent_upload ON profile_intents(upload_job_id) WHERE upload_job_id IS NOT NULL;
        CREATE INDEX profile_intents_recoverable ON profile_intents(account_id,local_sequence DESC) WHERE source_released=0;
        CREATE TABLE own_profile_snapshot (
            account_id TEXT PRIMARY KEY,
            revision INTEGER NOT NULL CHECK(revision>0),
            payload BLOB NOT NULL CHECK(length(payload)<=65536)
        );
        """
    public func enqueueProfileIntent(accountID: UserID, expectedRevision: ProfileRevision, patch: ProfilePatch,
                                     avatarUpload: ProfileAvatarUpload?, adoptingFromIntentID: UUID? = nil, now: Date = Date()) throws -> ProfileIntent {
        try enqueueProfileIntent(accountID: accountID, expectedRevision: expectedRevision, patch: patch,
            avatarPreparation: avatarUpload.map(ProfileAvatarPreparation.upload), adoptingFromIntentID: adoptingFromIntentID, now: now)
    }
    public func enqueueProfileImportIntent(accountID: UserID, expectedRevision: ProfileRevision, patch: ProfilePatch,
                                           source: ProfileAvatarImport, now: Date = Date()) throws -> ProfileIntent {
        try enqueueProfileIntent(accountID: accountID, expectedRevision: expectedRevision, patch: patch,
            avatarPreparation: .serverImport(source), adoptingFromIntentID: nil, now: now)
    }
    private func enqueueProfileIntent(accountID: UserID, expectedRevision: ProfileRevision, patch: ProfilePatch,
                                      avatarPreparation: ProfileAvatarPreparation?, adoptingFromIntentID: UUID?, now: Date) throws -> ProfileIntent {
        let avatarUpload: ProfileAvatarUpload? = if case .upload(let value) = avatarPreparation { value } else { nil }
        let avatarImport: ProfileAvatarImport? = if case .serverImport(let value) = avatarPreparation { value } else { nil }
        let deadline = now.addingTimeInterval(24 * 60 * 60)
        let id = UUID()
        let intent = ProfileIntent(id: id, accountID: accountID, operationID: .init(uuid: UUID()), expectedRevision: expectedRevision,
                                     patch: patch, avatarPreparation: avatarPreparation, deadline: deadline, workID: nil)
        let bytes = try JSONEncoder().encode(intent)
        // The final payload adds a work ID and, for an upload, its immutable
        // media reference. Reserve their bounded encoded form before admission.
        let reservedAvatar = try avatarPreparation.map { _ in
            AvatarReference(mediaID: try MediaID(String(repeating: "x", count: MediaID.maximumUTF8Bytes)))
        }
        let reservedPatch = try ProfilePatch(displayName: patch.displayName,
            avatar: reservedAvatar.map(ProfileAvatarPatch.set) ?? patch.avatar)
        let reservedIntent = ProfileIntent(id: id, accountID: accountID, operationID: intent.operationID,
            expectedRevision: expectedRevision, patch: reservedPatch, avatarPreparation: avatarPreparation,
            deadline: deadline, workID: UUID())
        let reservation = max(bytes.count, try JSONEncoder().encode(reservedIntent).count)
        guard reservation <= 65_536 else { throw OperationWorkError.capacityExceeded }
        return try databasePool.write { db in
            guard try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton=1") == accountID.rawValue else { throw OperationWorkError.accountMismatch }
            try Self.requireOperationCapacity(adding: Int64(reservation), db: db)
            if let avatarUpload {
                guard let asset = try ResourceFileJournal.readAsset(avatarUpload.localAssetID, db: db), asset.availability == .local,
                      asset.purpose == .personalAvatar, asset.contentType.value == avatarUpload.contentType,
                      asset.displayName.value == avatarUpload.displayName, asset.byteCount == avatarUpload.byteCount else { throw ResourceJournalError.conflict }
                if let origin = adoptingFromIntentID {
                    guard try Bool.fetchOne(db, sql: """
                        SELECT i.local_asset_id=? AND i.source_released=0 AND (i.local_terminal IS NOT NULL OR w.scheduling_state='finished')
                        FROM profile_intents i LEFT JOIN operation_work w ON w.work_id=i.work_id
                        WHERE i.intent_id=? AND i.account_id=?
                        """, arguments: [avatarUpload.localAssetID.value.uuidString,origin.uuidString,accountID.rawValue]) == true else { throw ResourceJournalError.conflict }
                }
            }
            if let avatarImport {
                try Self.prepareResourceImport(id: avatarImport.id, request: avatarImport.request, now: now, db: db)
                guard let job = try Self.readResourceImport(avatarImport.id, db: db), !job.cancellationRequested,
                      job.status.map({ ![.cancelled,.failed].contains($0.state) }) ?? true else { throw ResourceJournalError.conflict }
            }
            try db.execute(sql: "INSERT INTO profile_intents(intent_id,account_id,payload,payload_bytes,preparation_next_at,local_asset_id,upload_job_id,import_job_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)", arguments: [id.uuidString, accountID.rawValue, bytes, reservation, now.timeIntervalSince1970, avatarUpload?.localAssetID.value.uuidString, avatarUpload?.id.uuidString,avatarImport?.id.uuidString,try Self.commandRetryTimestamp(now)])
            if let avatarUpload {
                _ = try Self.bindLocalResourceAsset(avatarUpload.localAssetID, consumer: .profileIntent(id),
                    adoptingFrom: adoptingFromIntentID.map(LocalResourceOriginalConsumer.profileIntent), relinquishSelection: true, db: db)
            }
            if avatarPreparation == nil, try Self.firstUnfinishedProfileIntent(accountID: accountID, db: db)?.id == id {
                return try Self.freezeProfileIntent(intent, avatar: nil, now: now, db: db)
            }
            return intent
        }
    }
    public func latestRecoverableProfileIntent(accountID: UserID) throws -> ProfileIntent? {
        try databasePool.read { db in
            guard try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton=1") == accountID.rawValue else { throw OperationWorkError.accountMismatch }
            return try Data.fetchOne(db, sql: """
                SELECT i.payload FROM profile_intents i LEFT JOIN operation_work w ON w.work_id=i.work_id
                WHERE i.account_id=? AND i.source_released=0 AND COALESCE(i.local_terminal,'')<>'cancelledLocally'
                    AND COALESCE(w.execution_state,'') NOT IN ('committed','cancelledLocally')
                    AND NOT EXISTS(SELECT 1 FROM profile_intents newer JOIN operation_work completed ON completed.work_id=newer.work_id
                        WHERE newer.account_id=i.account_id AND newer.local_sequence>i.local_sequence AND completed.execution_state='committed')
                ORDER BY i.local_sequence DESC LIMIT 1
                """, arguments: [accountID.rawValue]).map { try JSONDecoder().decode(ProfileIntent.self, from: $0) }
        }
    }
    public func firstUnfinishedProfileIntent(accountID: UserID) throws -> ProfileIntent? {
        try databasePool.read { try Self.firstUnfinishedProfileIntent(accountID: accountID, db: $0) }
    }
    static func firstUnfinishedProfileIntent(accountID: UserID, db: Database) throws -> ProfileIntent? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT i.payload FROM profile_intents i LEFT JOIN operation_work w ON w.work_id=i.work_id
            WHERE i.account_id=? AND i.local_terminal IS NULL AND (i.work_id IS NULL OR w.scheduling_state<>'finished')
            ORDER BY i.local_sequence LIMIT 1
            """, arguments: [accountID.rawValue]) else { return nil }
        return try JSONDecoder().decode(ProfileIntent.self, from: row["payload"])
    }
    public func freezeProfileIntent(id: UUID, avatar: AvatarReference?, now: Date = Date()) throws -> ProfileIntent {
        try databasePool.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT payload FROM profile_intents WHERE intent_id=?", arguments: [id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let intent = try JSONDecoder().decode(ProfileIntent.self, from: row["payload"])
            guard try Self.firstUnfinishedProfileIntent(accountID: intent.accountID, db: db)?.id == id else { throw OperationWorkError.invalidTransition }
            return try Self.freezeProfileIntent(intent, avatar: avatar, now: now, db: db)
        }
    }
    static func freezeProfileIntent(_ input: ProfileIntent, avatar: AvatarReference?, now: Date, db: Database) throws -> ProfileIntent {
        if input.workID != nil { return input }
        guard input.avatarPreparation == nil || avatar != nil else { throw OperationWorkError.dependencyUnavailable }
        if let source = input.avatarUpload {
            guard let job = try Self.readResourceTransfer(source.id, db: db),
                  job.localAssetID == source.localAssetID, job.request.usage == .userAvatar,
                  job.request.mediaID == MediaID(uuid: source.id), avatar?.mediaID == job.request.mediaID,
                  job.stage == .ready, !job.cancellationRequested,
                  let session = job.session, session.resourceState == .ready, session.state == .completed else {
                throw OperationWorkError.dependencyUnavailable
            }
            guard let until = session.bindableUntil, until > now else { throw ResourceJournalError.bindingExpired }
        }
        if let source = input.avatarImport {
            guard let job = try Self.readResourceImport(source.id, db: db), job.request == source.request,
                  job.status?.state == .ready, !job.cancellationRequested,
                  avatar?.mediaID == source.request.targetMediaID else { throw OperationWorkError.dependencyUnavailable }
            guard let until = job.status?.bindableUntilUnixMilliseconds,
                  Double(until) / 1000 > now.timeIntervalSince1970 else { throw ResourceJournalError.bindingExpired }
        }
        let patch = try ProfilePatch(displayName: input.patch.displayName, avatar: avatar.map(ProfileAvatarPatch.set) ?? input.patch.avatar)
        let command = try profileCommand(intent: input, patch: patch)
        let identity = try OperationIdentity(accountID: input.accountID, scope: .account(input.accountID), operation: .profileUpdate(input.operationID))
        let workID = UUID()
        let frozen = ProfileIntent(id: input.id, accountID: input.accountID, operationID: input.operationID, expectedRevision: input.expectedRevision,
                                     patch: command.patch, avatarPreparation: input.avatarPreparation, deadline: input.deadline, workID: workID)
        let bytes = try JSONEncoder().encode(frozen)
        _ = try insertOperationWork(.init(id: workID, intentID: input.id, identity: identity, fingerprint: command.fingerprint,
                                           orderingKey: "profile/\(input.accountID.rawValue)", payloadBytes: Int64(bytes.count), admissionDeadline: input.deadline), now: now, db: db)
        try db.execute(sql: "UPDATE profile_intents SET payload=?,work_id=?,preparation_next_at=NULL,preparation_error=NULL WHERE intent_id=? AND work_id IS NULL", arguments: [bytes, workID.uuidString, input.id.uuidString])
        return frozen
    }
    static func profileCommand(intent: ProfileIntent, patch: ProfilePatch? = nil) throws -> ProfileUpdateCommand {
        let milliseconds = intent.deadline.timeIntervalSince1970 * 1000
        guard milliseconds.isFinite, milliseconds > 0, milliseconds < Double(Int64.max) else { throw OperationWorkError.invalidRecord }
        return try .init(actorUserID: intent.accountID, operationID: intent.operationID, expectedRevision: intent.expectedRevision,
                         patch: patch ?? intent.patch, firstSubmissionDeadlineMilliseconds: UInt64(milliseconds))
    }
    public func profileIntent(id: UUID) throws -> ProfileIntent? {
        try databasePool.read { db in
            try Data.fetchOne(db, sql: "SELECT payload FROM profile_intents WHERE intent_id=?", arguments: [id.uuidString]).map { try JSONDecoder().decode(ProfileIntent.self, from: $0) }
        }
    }
    public func profileIntent(forWorkID id: UUID) throws -> ProfileIntent? {
        try databasePool.read { db in
            try Row.fetchOne(db, sql: "SELECT payload FROM profile_intents WHERE work_id=?", arguments: [id.uuidString]).map { try JSONDecoder().decode(ProfileIntent.self, from: $0["payload"]) }
        }
    }
    public func saveOwnProfileSnapshot(_ profile: ProfileView) throws {
        try databasePool.write { try Self.persistOwnProfileSnapshot(profile, db: $0) }
    }
    static func persistOwnProfileSnapshot(_ profile: ProfileView, db: Database) throws {
        guard try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton=1") == profile.userID.rawValue,
              profile.revision.rawValue <= UInt64(Int64.max) else { throw OperationWorkError.invalidRecord }
        try db.execute(sql: """
            INSERT INTO own_profile_snapshot(account_id,revision,payload) VALUES(?,?,?)
            ON CONFLICT(account_id) DO UPDATE SET revision=excluded.revision,payload=excluded.payload WHERE excluded.revision>own_profile_snapshot.revision
            """, arguments: [profile.userID.rawValue, Int64(profile.revision.rawValue), try JSONEncoder().encode(profile)])
    }
    public func ownProfileSnapshot(accountID: UserID) throws -> ProfileView? {
        try databasePool.read { db in
            try Data.fetchOne(db, sql: "SELECT payload FROM own_profile_snapshot WHERE account_id=?", arguments: [accountID.rawValue]).map { try JSONDecoder().decode(ProfileView.self, from: $0) }
        }
    }
    public func profileIntentUpdates(id: UUID) -> AsyncThrowingStream<ProfileIntentStatus, Error> {
        return databasePool.values { db -> ProfileIntentStatus in
            guard let row = try Row.fetchOne(db, sql: "SELECT i.payload,i.source_released,i.local_terminal,i.preparation_error,w.execution_state,w.scheduling_state FROM profile_intents i LEFT JOIN operation_work w ON w.work_id=i.work_id WHERE i.intent_id=?", arguments: [id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let intent = try JSONDecoder().decode(ProfileIntent.self, from: row["payload"])
            let execution: String? = row["execution_state"]
            let scheduling: String? = row["scheduling_state"]
            let phase: ProfileIntentStatus.Phase
            let preparationIssue: String? = row["preparation_error"]
            if row["local_terminal"] as String? != nil || (preparationIssue != nil && preparationIssue != "PROFILE_AVATAR_PENDING") { phase = .needsAttention }
            else if execution == "committed" { phase = .committed }
            else if execution == "closed" || execution == "cancelledLocally" { phase = .closed }
            else if scheduling == "needsAttention" || scheduling == "finished" { phase = .needsAttention }
            else if execution == "awaitingConfirmation" || execution == "processing" { phase = .confirming }
            else if intent.workID == nil && intent.avatarPreparation != nil { phase = .preparingAvatar }
            else { phase = .waitingToSubmit }
            let snapshot = try Data.fetchOne(db, sql: "SELECT payload FROM own_profile_snapshot WHERE account_id=?", arguments: [intent.accountID.rawValue]).map { try JSONDecoder().decode(ProfileView.self, from: $0) }
            return .init(intent: intent, phase: phase, currentSnapshot: snapshot, sourceRetained: !(row["source_released"] as Bool), canReplace: row["local_terminal"] as String? != nil || scheduling == "finished")
        }
    }
}
