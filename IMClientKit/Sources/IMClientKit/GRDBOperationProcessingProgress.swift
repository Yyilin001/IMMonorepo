import Foundation
import GRDB
import IMCore

/// A domain constructs this only after validating a bound server progress result against its frozen command.
/// Its full proof belongs in the domain journal, atomically with the shared scheduling update.
struct VerifiedOperationProgress:Sendable {
    let identity:OperationIdentity
    let fingerprint:OperationFingerprint
    let canonicalProof:Data
    init<Proof:Encodable & Sendable>(identity:OperationIdentity,fingerprint:OperationFingerprint,proof:Proof) throws {
        let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        let bytes=try encoder.encode(proof)
        guard !bytes.isEmpty,bytes.count<=1_048_576 else { throw OperationWorkError.invalidRecord }
        self.identity=identity;self.fingerprint=fingerprint;self.canonicalProof=bytes
    }
}
extension GRDBLocalSyncStore {
    /// Returns false when terminal authority already won; callers must then leave their old progress unchanged.
    @discardableResult static func recordProcessingProgress(_ progress:VerifiedOperationProgress,
        claim:OperationWorkClaim,until:Date,scheduling:OperationSchedulingState = .backingOff,db:Database) throws -> Bool {
        guard [.backingOff,.needsAttention].contains(scheduling),progress.identity==claim.work.identity,
            progress.fingerprint==claim.work.fingerprint else { throw OperationWorkError.identityConflict }
        let work=try requireOperationWork(claim.work.id,db:db)
        guard work.identity==progress.identity,work.fingerprint==progress.fingerprint else { throw OperationWorkError.identityConflict }
        if work.execution.isTerminal { return false }
        try requireOperationClaim(claim,db:db)
        guard work.submissionStarted else { throw OperationWorkError.invalidTransition }
        let time=try commandRetryTimestamp(until)
        try db.execute(sql:"""
            UPDATE operation_work SET execution_state='processing',scheduling_state=?,next_action_kind='reconcile',
                next_action_at=MAX(next_action_at,?),claim_id=NULL,claim_owner_id=NULL,claim_until=NULL,
                work_revision=work_revision+1,last_error_code='PROCESSING_RESULT'
            WHERE work_id=?
            """,arguments:[scheduling.rawValue,time,work.id.uuidString])
        return true
    }
}
