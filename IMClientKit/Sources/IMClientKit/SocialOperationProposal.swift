import Foundation
import GRDB
import IMCore

/// A durable proposal has no authorization, expected revision or execution claim.
public struct SocialOperationProposal:Equatable,Sendable {
    public let id:UUID
    public let targetUserID:UserID
    public let action:SocialOperationAction
}
extension GRDBLocalSyncStore {
    static let socialProposalSchemaSQL="""
    CREATE TABLE social_operation_proposals (
      local_sequence INTEGER PRIMARY KEY AUTOINCREMENT,intent_id TEXT UNIQUE NOT NULL,account_id TEXT NOT NULL,
      target_user_id TEXT NOT NULL,action BLOB NOT NULL CHECK(length(action)<=4096),
      payload_bytes INTEGER NOT NULL CHECK(payload_bytes=73728),
      state TEXT NOT NULL CHECK(state IN ('pending','frozen','cancelled')),
      work_id TEXT UNIQUE REFERENCES operation_work(work_id) ON DELETE RESTRICT,
      CHECK((state='frozen')=(work_id IS NOT NULL))
    );
    CREATE INDEX social_proposals_pending ON social_operation_proposals(local_sequence) WHERE state='pending';
    """
    func enqueueSocialProposal(accountID:UserID,target:UserID,action:SocialOperationAction) throws -> UUID {
        let bytes=try JSONEncoder().encode(action)
        guard target.uuidValue != nil,target != accountID,bytes.count<=4096 else { throw SocialOperationValidationError.invalidCommand }
        return try databasePool.write { db in
            guard try String.fetchOne(db,sql:"SELECT user_id FROM local_installation WHERE singleton=1")==accountID.rawValue else { throw OperationWorkError.accountMismatch }
            if let row=try Row.fetchOne(db,sql:"SELECT intent_id,action FROM social_operation_proposals WHERE account_id=? AND target_user_id=? AND state='pending' ORDER BY local_sequence DESC LIMIT 1",arguments:[accountID.rawValue,target.rawValue]) {
                guard try JSONDecoder().decode(SocialOperationAction.self,from:row["action"])==action,let id=UUID(uuidString:row["intent_id"]) else { throw OperationWorkError.invalidTransition };return id
            }
            try Self.requireOperationCapacity(adding:73_728,db:db)
            let id=UUID();try db.execute(sql:"INSERT INTO social_operation_proposals(intent_id,account_id,target_user_id,action,payload_bytes,state) VALUES(?,?,?,?,73728,'pending')",arguments:[id.uuidString,accountID.rawValue,target.rawValue,bytes]);return id
        }
    }
    func socialProposal(id:UUID,accountID:UserID) throws -> SocialOperationProposal {
        try databasePool.read { db in
            guard let row=try Row.fetchOne(db,sql:"SELECT * FROM social_operation_proposals WHERE intent_id=? AND account_id=? AND state='pending'",arguments:[id.uuidString,accountID.rawValue]) else { throw OperationWorkError.invalidTransition }
            return try Self.decodeSocialProposal(row)
        }
    }
    static func decodeSocialProposal(_ row:Row) throws -> SocialOperationProposal {
        guard let id=UUID(uuidString:row["intent_id"]) else { throw OperationWorkError.invalidRecord }
        return .init(id:id,targetUserID:try .init(row["target_user_id"]),action:try JSONDecoder().decode(SocialOperationAction.self,from:row["action"]))
    }
    func discardSocialProposal(id:UUID,accountID:UserID) throws {
        try databasePool.write { db in
            guard try Int.fetchOne(db,sql:"SELECT count(*) FROM social_operation_proposals WHERE intent_id=? AND account_id=? AND state='pending'",arguments:[id.uuidString,accountID.rawValue])==1 else { throw OperationWorkError.invalidTransition }
            try db.execute(sql:"UPDATE social_operation_proposals SET state='cancelled' WHERE intent_id=?",arguments:[id.uuidString])
        }
    }
    public nonisolated func socialProposalUpdates() -> AsyncThrowingStream<[SocialOperationProposal],any Error> {
        return databasePool.values { db in try Row.fetchAll(db,sql:"SELECT * FROM social_operation_proposals WHERE state='pending' ORDER BY local_sequence LIMIT 2000").map(Self.decodeSocialProposal) }
    }
}
