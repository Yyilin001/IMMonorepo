import Foundation
import GRDB
import IMCore

public protocol MessageSendOperationClient:Sendable {
    func submit(_ command:MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult
    func recover(_ request:MessageSendOperationRecoveryRequest) async throws -> MessageSendOperationRecoveryResult
}
extension GRDBLocalSyncStore {
    static func messageSendDeadline(now:Date) throws -> UInt64 {
        let value=try commandRetryTimestamp(now)*1_000
        guard value>0,value<Double(Int64.max),let window=CommandPolicy.registered(for:.sendMessage).firstSubmissionWindowMilliseconds,
            UInt64(value)<=UInt64(Int64.max)-window else { throw OperationWorkError.invalidRecord }
        return UInt64(value)+ClientSubmissionWindow.milliseconds(maximum:window)
    }
    static func messageSendEnvelope(_ intent:SendIntent,media:[MediaReference],deadline:UInt64,db:Database) throws -> MessageSendOperationCommand {
        guard let raw=try String.fetchOne(db,sql:"SELECT user_id FROM local_installation WHERE singleton=1") else { throw OperationWorkError.accountMismatch }
        let command=try SendMessageCommand(roomID:intent.roomID,senderUserID:.init(raw),clientMessageID:intent.clientMessageID,text:intent.text,
            media:media,mentions:intent.mentions,entities:intent.entities,replyTo:intent.replyTo,limits:.init(maxUTF8Bytes:65_536))
        return try .init(command:command,firstSubmissionDeadlineMilliseconds:deadline)
    }
    /// Count the exact future envelope even while resource dependencies have not reached Ready.
    // Bounded derived acceptance ID/sequence and snapshot presentation evidence.
    // This reservation survives acceptance until real projection convergence.
    static func messageSendReservation(_ intent:SendIntent,deadline:UInt64,db:Database) throws -> Int64 {
        let media=try intent.attachmentJobIDs.map { id -> MediaReference in
            if let upload=try readResourceTransfer(id,db:db) { return .init(mediaID:upload.request.mediaID) }
            if let imported=try readResourceImport(id,db:db) { return .init(mediaID:imported.request.targetMediaID) }
            throw ResourceJournalError.dependencyNotReady
        }
        let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        return Int64(try encoder.encode(messageSendEnvelope(intent,media:media,deadline:deadline,db:db)).count) + 256
    }
    static func requireMessageRoomCapacity(room:RoomID,excludingIntent:UUID?=nil,db:Database) throws {
        let count=try Int.fetchOne(db,sql:"""
            SELECT SUM(n) FROM (
                SELECT COUNT(*) n FROM send_intents WHERE room_id=? AND stage='preparing' AND intent_id<>?
                UNION ALL SELECT COUNT(*) FROM message_send_operations m JOIN operation_work w USING(work_id)
                    WHERE m.room_id=? AND (w.scheduling_state<>'finished' OR (w.execution_state='committed' AND m.accepted_projection_observed=0)))
            """,arguments:[room.rawValue,excludingIntent?.uuidString ?? "",room.rawValue]) ?? 0
        guard count<200 else { throw OperationWorkError.capacityExceeded }
    }
    static let messageSendWorkSchemaSQL="""
        CREATE TABLE message_send_operations(
            work_id TEXT PRIMARY KEY REFERENCES operation_work(work_id) ON DELETE RESTRICT,
            client_message_id TEXT NOT NULL UNIQUE,room_id TEXT NOT NULL,
            command BLOB NOT NULL CHECK(length(command)>0 AND length(command)<=1048576),
            accepted_message_id TEXT,accepted_room_sequence INTEGER CHECK(accepted_room_sequence>0),
            accepted_projection_observed INTEGER NOT NULL DEFAULT 0 CHECK(accepted_projection_observed IN (0,1)),
            projection_observed_snapshot_id TEXT,
            CHECK((accepted_message_id IS NULL)=(accepted_room_sequence IS NULL)));
        CREATE INDEX message_send_waiting_projection ON message_send_operations(room_id,work_id)
            WHERE accepted_message_id IS NOT NULL AND accepted_projection_observed=0;
        CREATE INDEX message_send_snapshot_evidence ON message_send_operations(projection_observed_snapshot_id)
            WHERE projection_observed_snapshot_id IS NOT NULL;
        CREATE INDEX message_send_operations_room ON message_send_operations(room_id);
        """
    static func insertMessageSendWork(_ command:MessageSendOperationCommand,intentID:UUID,now:Date,limits:OperationWorkLimits = .init(),db:Database) throws -> UUID {
        guard try String.fetchOne(db,sql:"SELECT user_id FROM local_installation WHERE singleton=1") == command.command.senderUserID.rawValue else {
            throw OperationWorkError.accountMismatch
        }
        let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        let bytes=try encoder.encode(command)
        guard bytes.count<=1_048_576 else { throw OperationWorkError.invalidRecord }
        let id=UUID()
        try Self.insertOperationWork(.init(id:id,intentID:intentID,identity:command.identity,fingerprint:command.fingerprint,
            orderingKey:"send:"+command.command.roomID.rawValue,payloadBytes:Int64(bytes.count) + 256,
            admissionDeadline:Date(timeIntervalSince1970:Double(command.firstSubmissionDeadlineMilliseconds)/1_000)),now:now,limits:limits,db:db)
        try db.execute(sql:"INSERT INTO message_send_operations(work_id,client_message_id,room_id,command) VALUES(?,?,?,?)",
            arguments:[id.uuidString,command.command.clientMessageID.rawValue,command.command.roomID.rawValue,bytes])
        return id
    }
    func messageSendCommand(workID:UUID) throws -> MessageSendOperationCommand {
        try databasePool.read { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT command,client_message_id,room_id FROM message_send_operations WHERE work_id=?",arguments:[workID.uuidString]) else { throw OperationWorkError.invalidRecord }
            let command=try JSONDecoder().decode(MessageSendOperationCommand.self,from:row["command"])
            guard command.command.clientMessageID.rawValue == row["client_message_id"] as String,
                command.command.roomID.rawValue == row["room_id"] as String else { throw OperationWorkError.identityConflict }
            return command
        }
    }
    static let submittedSendVisibilityPredicate = """
        (w.execution_state<>'committed' OR (m.accepted_message_id IS NOT NULL AND m.accepted_projection_observed=0
            AND NOT EXISTS(SELECT 1 FROM room_membership_states a WHERE a.room_id=m.room_id AND a.is_member=0)
            AND NOT EXISTS(SELECT 1 FROM room_event_authorizations a WHERE a.room_id=m.room_id AND a.is_authorized=0)))
        """

    /// A one-way presentation marker; it never changes execution or delivery state.
    private static func settleAcceptedSendPresentation(identityKey: String, db: Database) throws {
        try db.execute(sql: """
            UPDATE message_send_operations AS m SET accepted_projection_observed=1,projection_observed_snapshot_id=NULL
            WHERE m.work_id=(SELECT work_id FROM operation_work WHERE identity_key=?) AND m.accepted_projection_observed=0
              AND (EXISTS(SELECT 1 FROM message_projections p WHERE p.message_id=m.accepted_message_id
                    AND p.room_id=m.room_id AND p.room_sequence=m.accepted_room_sequence)
                OR EXISTS(SELECT 1 FROM message_tombstones t WHERE t.message_id=m.accepted_message_id AND t.room_id=m.room_id)
                )
            """, arguments: [identityKey])
    }

    static func prepareAcceptedSendSnapshotEvidence(snapshotID: String, workID: String? = nil, db: Database) throws {
        let messages = ProjectionTableTarget.snapshotShadow.table("message_projections")
        let tombstones = ProjectionTableTarget.snapshotShadow.table("message_tombstones")
        try db.execute(sql: """
            UPDATE message_send_operations AS m SET projection_observed_snapshot_id=?
            WHERE (? IS NULL OR m.work_id=?) AND m.accepted_message_id IS NOT NULL AND m.accepted_projection_observed=0
              AND (EXISTS(SELECT 1 FROM \(messages) p WHERE p.message_id=m.accepted_message_id
                    AND p.room_id=m.room_id AND p.room_sequence=m.accepted_room_sequence)
                OR EXISTS(SELECT 1 FROM \(tombstones) t WHERE t.message_id=m.accepted_message_id AND t.room_id=m.room_id)
                )
            """, arguments: [snapshotID,workID,workID])
    }

    func completeMessageSend(_ command:MessageSendOperationCommand,receipt:MessageSendOperationReceipt,now:Date=Date()) throws {
        let identity=try command.identity,fingerprint=try command.fingerprint
        guard receipt.validates(identity:identity,fingerprint:fingerprint) else { throw OperationWorkError.identityConflict }
        let state:OperationExecutionState
        switch receipt.outcome { case .accepted: state = .committed
        case .rejected: state = .rejected }
        try databasePool.write { db in
            try Self.completeOperationWork(.init(identity:identity,fingerprint:fingerprint,state:state,receipt:receipt),now:now,db:db)
            if case .accepted(let acceptance) = receipt.outcome {
                guard let sequence = Int64(exactly: acceptance.roomSequence), sequence > 0 else { throw OperationWorkError.invalidRecord }
                try Self.bindAcceptedUploadBytes(command: command.command, db: db)
                try db.execute(sql: "UPDATE message_send_operations SET accepted_message_id=?,accepted_room_sequence=? WHERE work_id=(SELECT work_id FROM operation_work WHERE identity_key=?)",
                    arguments: [acceptance.messageID.rawValue,sequence,identity.storageKey])
                // A projection may have arrived before the send receipt.
                try Self.settleAcceptedSendPresentation(identityKey: identity.storageKey, db: db)
                // Receipt installation may race the interval between shadow
                // preparation and ACK activation. Attach this one receipt to
                // the already prepared snapshot evidence in the same write.
                if let snapshotID = try String.fetchOne(db, sql: "SELECT snapshot_id FROM snapshot_import WHERE activation_prepared=1"),
                   let workID = try String.fetchOne(db, sql: "SELECT work_id FROM operation_work WHERE identity_key=?", arguments: [identity.storageKey]) {
                    try Self.prepareAcceptedSendSnapshotEvidence(snapshotID: snapshotID, workID: workID, db: db)
                }
            }
        }
        // Accepted means the server accepted this identity, never moderation approval or delivery.
    }
}
public actor MessageSendOperationService {
    private let accountID:UserID
    private let store:GRDBLocalSyncStore
    private let client:any MessageSendOperationClient
    public init(accountID:UserID,store:GRDBLocalSyncStore,client:any MessageSendOperationClient) {
        self.accountID=accountID;self.store=store;self.client=client
    }
    @discardableResult public func enqueueMessage(roomID:RoomID,text:String,mentions:[MentionTarget]=[],entities:[MessageEntity]=[],replyTo:MessageReplyReference?=nil) async throws -> UUID {
        try Task.checkCancellation()
        let intent=try SendIntent(id:UUID(),roomID:roomID,clientMessageID:.init(UUID().uuidString),text:text,mentions:mentions,entities:entities,replyTo:replyTo,attachmentJobIDs:[])
        try await store.freezeSendIntent(intent)
        return intent.id
    }
    public func resumeConfirmation(intentID:UUID) async throws {
        let workID=try await store.databasePool.read { db in
            try String.fetchOne(db,sql:"SELECT work_id FROM send_intents WHERE intent_id=?",arguments:[intentID.uuidString]).flatMap(UUID.init(uuidString:))
        }
        guard let workID,let work=try await store.operationWork(id:workID),work.identity.accountID==accountID,work.identity.kind == .sendMessage else { throw OperationWorkError.accountMismatch }
        try await store.retryOperationWorkByUser(id:workID,now:Date())
    }
    public func execute(_ claim:OperationWorkClaim) async throws {
        guard claim.work.identity.accountID==accountID,claim.work.identity.kind == .sendMessage else { throw OperationWorkError.accountMismatch }
        let command=try await store.messageSendCommand(workID:claim.work.id)
        guard try command.identity==claim.work.identity,try command.fingerprint==claim.work.fingerprint else { throw OperationWorkError.identityConflict }
        do {
            let result:MessageSendOperationRecoveryResult
            if claim.action == .submit { result=try await client.submit(command) }
            else {
                result=try await client.recover(.init(identity:claim.work.identity,fingerprint:claim.work.fingerprint,
                    domainFingerprint:command.command.fingerprint,
                    action: claim.work.admissionDeadline.map { Date() < $0 } == true ? .query : .closeIfAbsent,
                    firstSubmissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds))
            }
            switch result {
            case .receipt(let receipt):try await store.completeMessageSend(command,receipt:receipt)
            case .fingerprintConflict:try await store.deferOperationWork(claim,until:Date(),code:"MESSAGE_SEND_FINGERPRINT_CONFLICT",scheduling:.needsAttention)
            case .deferred(let hint):
                guard hint.validates(identity:claim.work.identity,fingerprint:claim.work.fingerprint) else { throw OperationWorkError.identityConflict }
                let now=Date(),policy=NetworkWorkPolicy.commandRecovery
                let floor=now.addingTimeInterval(Double(hint.retryAfterMilliseconds ?? 0)/1_000)
                let deadline=(claim.action == .submit ? claim.work.submissionRoundDeadline : claim.work.reconciliationRoundDeadline) ?? now.addingTimeInterval(policy.totalBudget)
                let attempts=claim.action == .submit ? claim.work.submissionRoundAttempts : claim.work.reconciliationRoundAttempts
                let retry=policy.nextAttempt(now:now,startedAt:deadline.addingTimeInterval(-policy.totalBudget),attemptsCompleted:attempts,randomUnit:Double.random(in:0...1),serverRetryNotBefore:floor)
                try await store.deferOperationWork(claim,until:max(retry ?? now,floor),code:hint.reason == .rateLimited ? "RATE_LIMITED" : "ADMISSION_UNAVAILABLE",scheduling:retry == nil ? .needsAttention : .backingOff,nextAction:claim.action)
            case .unresolved:
                let now = Date()
                let canResubmit = claim.work.admissionDeadline.map { now < $0 } ?? false
                try await store.deferOperationWork(claim,
                    until: now.addingTimeInterval(NetworkWorkPolicy.acceptedResultPollDelay(attempt: claim.work.reconciliationRoundAttempts)),
                    code: "MESSAGE_SEND_UNRESOLVED",
                    scheduling: canResubmit ? .backingOff : .needsAttention,
                    nextAction: canResubmit ? .submit : .reconcile)
            }
        } catch is CancellationError {
            try await store.deferOperationWork(claim,until:Date(),code:"MESSAGE_SEND_INTERRUPTED")
            throw CancellationError()
        } catch {
            let now=Date(),transportFailure=error as? MessageSendTransportError,policy=NetworkWorkPolicy.commandRecovery
            let nextAction: OperationWorkAction
            switch transportFailure {
            case .unavailableBeforeSubmission, .authenticationRequired, .busyBeforeSubmission:
                nextAction = claim.action
            default:
                nextAction = .reconcile
            }
            // Outcome recovery owns a separate durable round. Exhausting the
            // submission round must not prevent its first original-ID query.
            let deadline=(nextAction == .submit ? claim.work.submissionRoundDeadline : claim.work.reconciliationRoundDeadline) ?? now.addingTimeInterval(policy.totalBudget)
            let retryAfter: Date?
            switch transportFailure {
            case .retryAfter(let date), .busyBeforeSubmission(let date): retryAfter = date
            default: retryAfter = nil
            }
            let attempts = nextAction == .submit ? claim.work.submissionRoundAttempts : claim.work.reconciliationRoundAttempts
            let retry=policy.nextAttempt(now:now,startedAt:deadline.addingTimeInterval(-policy.totalBudget),attemptsCompleted:attempts,randomUnit:Double.random(in:0...1),serverRetryNotBefore:retryAfter)
            let malformed=error is OperationWorkError || error is MessageOperationValidationError ||
                transportFailure == .invalidResponse || transportFailure == .unsupportedCapability
            let scheduling: OperationSchedulingState
            let code: String
            switch transportFailure {
            case .unavailableBeforeSubmission:
                scheduling = .waitingForNetwork
                code = "MESSAGE_SEND_TRANSPORT_UNAVAILABLE"
            case .authenticationRequired:
                scheduling = .waitingForAuthentication
                code = "MESSAGE_SEND_AUTHENTICATION_REQUIRED"
            case .busyBeforeSubmission:
                scheduling = retry == nil ? .needsAttention : .backingOff
                code = "MESSAGE_SEND_CAPACITY_UNAVAILABLE"
            case .outcomeUnknown:
                scheduling = retry == nil ? .needsAttention : .backingOff
                code = "MESSAGE_SEND_OUTCOME_UNKNOWN"
            default:
                scheduling = malformed || retry == nil ? .needsAttention : .backingOff
                code = "MESSAGE_SEND_CONFIRMATION_REQUIRED"
            }
            try await store.deferOperationWork(claim,until:max(retry ?? now,retryAfter ?? now),code:code,scheduling:scheduling,nextAction:nextAction)
            if error is DatabaseError { throw error }
        }
    }
}

extension MessageSendOperationService {
    /// Observes exactly the send clicked by this page, including a lost ACK recovered later.
    public func confirmationUpdates(intentID: UUID) -> AsyncThrowingStream<OperationExecutionState?, any Error> {
        let account = accountID
        return store.databasePool.values { db -> OperationExecutionState? in
            guard try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton=1") == account.rawValue else { throw OperationWorkError.accountMismatch }
            guard let row = try Row.fetchOne(db, sql: "SELECT w.* FROM send_intents i JOIN operation_work w ON w.work_id=i.work_id WHERE i.intent_id=?", arguments: [intentID.uuidString]) else { return nil }
            return try GRDBLocalSyncStore.decodeOperationWork(row).execution
        }
    }
}
