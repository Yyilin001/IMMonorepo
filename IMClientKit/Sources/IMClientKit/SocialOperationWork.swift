import Foundation
import GRDB
import IMCore

public struct SocialOperationPending:Equatable,Sendable {
    public let work:OperationWork
    public let command:SocialOperationCommand
}
extension GRDBLocalSyncStore {
    static let socialOperationWorkSchemaSQL="""
    CREATE TABLE social_operations (
      work_id TEXT PRIMARY KEY REFERENCES operation_work(work_id) ON DELETE RESTRICT,
      target_user_id TEXT NOT NULL,
      command BLOB NOT NULL CHECK(length(command)>0 AND length(command)<=4096)
    );
    CREATE INDEX social_operations_target ON social_operations(target_user_id);
    """
    @discardableResult public func enqueueSocialOperation(_ command:SocialOperationCommand,proposalID:UUID?=nil,now:Date=Date()) throws -> UUID {
        let identity=command.identity,fingerprint=try command.fingerprint
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let bytes=try encoder.encode(command)
        guard bytes.count<=4096 else { throw OperationWorkError.invalidRecord }
        return try databasePool.write { db in
            guard try String.fetchOne(db,sql:"SELECT user_id FROM local_installation WHERE singleton=1")==command.actorUserID.rawValue else { throw OperationWorkError.accountMismatch }
            if let row=try Row.fetchOne(db,sql:"SELECT * FROM operation_work WHERE identity_key=?",arguments:[identity.storageKey]) {
                let work=try Self.decodeOperationWork(row)
                guard work.fingerprint==fingerprint else { throw OperationWorkError.identityConflict };return work.id
            }
            // A frozen operation cannot be merged with a later click or silently rebased.
            guard try Int.fetchOne(db,sql:"SELECT count(*) FROM social_operations s JOIN operation_work w USING(work_id) WHERE s.target_user_id=? AND w.scheduling_state<>'finished'",arguments:[command.targetUserID.rawValue])==0 else { throw OperationWorkError.invalidTransition }
            if let proposalID {
                guard let row=try Row.fetchOne(db,sql:"SELECT * FROM social_operation_proposals WHERE intent_id=? AND account_id=? AND state='pending'",arguments:[proposalID.uuidString,command.actorUserID.rawValue]),try Self.decodeSocialProposal(row).targetUserID==command.targetUserID,try Self.decodeSocialProposal(row).action==command.action else { throw OperationWorkError.invalidTransition }
            }
            let id=UUID()
            try Self.insertOperationWork(.init(id:id,intentID:proposalID ?? id,identity:identity,fingerprint:fingerprint,orderingKey:"social:"+command.actorUserID.rawValue+":"+command.targetUserID.rawValue,payloadBytes:proposalID == nil ? Int64(bytes.count)+65_536 : 73_728,admissionDeadline:Date(timeIntervalSince1970:Double(command.firstSubmissionDeadlineMilliseconds)/1000)),now:now,limits:.init(),db:db)
            try db.execute(sql:"INSERT INTO social_operations(work_id,target_user_id,command) VALUES(?,?,?)",arguments:[id.uuidString,command.targetUserID.rawValue,bytes])
            if let proposalID { try db.execute(sql:"UPDATE social_operation_proposals SET state='frozen',work_id=? WHERE intent_id=?",arguments:[id.uuidString,proposalID.uuidString]) }
            return id
        }
    }
    func socialOperationCommand(workID:UUID) throws -> SocialOperationCommand {
        try databasePool.read { db in
            guard let bytes=try Data.fetchOne(db,sql:"SELECT command FROM social_operations WHERE work_id=?",arguments:[workID.uuidString]) else { throw OperationWorkError.invalidRecord }
            return try JSONDecoder().decode(SocialOperationCommand.self,from:bytes)
        }
    }
    public nonisolated func socialOperationUpdates() -> AsyncThrowingStream<[SocialOperationPending],any Error> {
        return databasePool.values { db in
            try Row.fetchAll(db,sql:"SELECT w.*,s.command,s.target_user_id FROM social_operations s JOIN operation_work w USING(work_id) ORDER BY CASE WHEN w.scheduling_state<>'finished' THEN 0 ELSE 1 END,w.local_sequence DESC LIMIT 2200").map { row in
                let work=try Self.decodeOperationWork(row),command=try JSONDecoder().decode(SocialOperationCommand.self,from:row["command"])
                guard command.identity==work.identity,try command.fingerprint==work.fingerprint,command.targetUserID.rawValue==row["target_user_id"] as String else { throw OperationWorkError.identityConflict }
                return SocialOperationPending(work:work,command:command)
            }
        }
    }
}
