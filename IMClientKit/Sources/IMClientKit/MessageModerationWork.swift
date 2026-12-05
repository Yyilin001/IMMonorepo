import Foundation
import GRDB
import IMCore

public struct MessageModerationPending:Equatable,Sendable {
    public let work:OperationWork
    public let intent:MessageModerationIntent
    public let activationID:UUID
    public let admission:MessageModerationAdmission?
    public let receipt:MessageModerationReceipt?
}
extension GRDBLocalSyncStore {
    static let messageModerationWorkSchemaSQL="""
    CREATE TABLE message_moderation_operations (
      work_id TEXT PRIMARY KEY REFERENCES operation_work(work_id) ON DELETE RESTRICT,
      activation_id TEXT NOT NULL,
      intent BLOB NOT NULL CHECK(length(intent)>0 AND length(intent)<=4096),
      admission BLOB CHECK(admission IS NULL OR length(admission)<=4096)
    );
    """
    func enqueueMessageModeration(_ intent:MessageModerationIntent,activationID:UUID,now:Date=Date()) throws -> UUID {
        let identity=try intent.identity,fingerprint=try intent.fingerprint
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let bytes=try encoder.encode(intent)
        guard bytes.count<=4096 else { throw OperationWorkError.invalidRecord }
        return try databasePool.write { db in
            if let row=try Row.fetchOne(db,sql:"SELECT * FROM operation_work WHERE identity_key=?",arguments:[identity.storageKey]) {
                let work=try Self.decodeOperationWork(row)
                guard work.identity==identity,work.fingerprint==fingerprint else { throw OperationWorkError.identityConflict }
                return work.id
            }
            let key="messageModeration:"+intent.roomID.rawValue+":"+intent.messageID.rawValue
            guard try Int.fetchOne(db,sql:"SELECT count(*) FROM operation_work WHERE ordering_key=? AND scheduling_state<>'finished'",arguments:[key])==0 else { throw OperationWorkError.invalidTransition }
            let id=UUID()
            try Self.insertOperationWork(.init(id:id,intentID:id,identity:identity,fingerprint:fingerprint,orderingKey:key,payloadBytes:73_728,admissionDeadline:Date(timeIntervalSince1970:Double(intent.confirmedUntilMilliseconds)/1000)),now:now,db:db)
            try db.execute(sql:"INSERT INTO message_moderation_operations(work_id,activation_id,intent) VALUES(?,?,?)",arguments:[id.uuidString,activationID.uuidString,bytes])
            return id
        }
    }
    static func decodeMessageModerationPending(_ row:Row) throws -> MessageModerationPending {
        let work=try Self.decodeOperationWork(row)
        let intent=try JSONDecoder().decode(MessageModerationIntent.self,from:row["intent"])
        guard let activation=UUID(uuidString:row["activation_id"]),try intent.identity==work.identity,try intent.fingerprint==work.fingerprint else { throw OperationWorkError.identityConflict }
        let admission=try (row["admission"] as Data?).map { try JSONDecoder().decode(MessageModerationAdmission.self,from:$0) }
        let receipt=try (row["terminal_receipt"] as Data?).map { try JSONDecoder().decode(MessageModerationReceipt.self,from:$0) }
        guard admission?.validates(intent:intent) != false,receipt?.validates(intent:intent) != false else { throw OperationWorkError.identityConflict }
        return .init(work:work,intent:intent,activationID:activation,admission:admission,receipt:receipt)
    }
    public func messageModerationPending(id:UUID) throws -> MessageModerationPending {
        try databasePool.read { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT w.*,s.intent,s.activation_id,s.admission FROM message_moderation_operations s JOIN operation_work w USING(work_id) WHERE w.work_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord }
            return try Self.decodeMessageModerationPending(row)
        }
    }
    func saveMessageModerationAdmission(_ admission:MessageModerationAdmission,claim:OperationWorkClaim) throws {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let bytes=try encoder.encode(admission)
        guard bytes.count<=4096 else { throw OperationWorkError.invalidRecord }
        try databasePool.write { db in
            try Self.requireOperationClaim(claim,db:db)
            guard let row=try Row.fetchOne(db,sql:"SELECT w.*,s.intent,s.activation_id,s.admission FROM message_moderation_operations s JOIN operation_work w USING(work_id) WHERE w.work_id=?",arguments:[claim.work.id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let pending=try Self.decodeMessageModerationPending(row)
            guard admission.validates(intent:pending.intent),pending.admission==nil || pending.admission==admission else { throw OperationWorkError.identityConflict }
            try db.execute(sql:"UPDATE message_moderation_operations SET admission=? WHERE work_id=?",arguments:[bytes,claim.work.id.uuidString])
        }
    }
    func completeMessageModeration(_ receipt:MessageModerationReceipt,id:UUID,now:Date=Date()) throws {
        try databasePool.write { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT w.*,s.intent,s.activation_id,s.admission FROM message_moderation_operations s JOIN operation_work w USING(work_id) WHERE w.work_id=?",arguments:[id.uuidString]) else { throw OperationWorkError.invalidRecord }
            let pending=try Self.decodeMessageModerationPending(row)
            guard receipt.validates(intent:pending.intent) else { throw MessageModerationValidationError.invalidReceipt }
            let state:OperationExecutionState
            switch receipt.outcome {
            case .redacted,.alreadySatisfied:state = .committed
            case .closed:state = .closed
            case .rejected(.messageChanged),.rejected(.membershipChanged):state = .conflicted
            case .rejected:state = .rejected
            }
            try Self.completeOperationWork(.init(identity:pending.work.identity,fingerprint:pending.work.fingerprint,state:state,receipt:receipt),now:now,db:db)
        }
    }
    public nonisolated func messageModerationUpdates() -> AsyncThrowingStream<[MessageModerationPending],any Error> {
        return databasePool.values { db in
            try Row.fetchAll(db,sql:"SELECT w.*,s.intent,s.activation_id,s.admission FROM message_moderation_operations s JOIN operation_work w USING(work_id) ORDER BY CASE WHEN w.scheduling_state<>'finished' THEN 0 ELSE 1 END,w.local_sequence DESC LIMIT 2200").map(Self.decodeMessageModerationPending)
        }
    }
}
