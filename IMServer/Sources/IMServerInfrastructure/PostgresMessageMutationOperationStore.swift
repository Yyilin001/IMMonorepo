import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import SQLKit

/// Permanent minimal outcomes. Submission and closure hold the same operation lock
/// before the room activation fence; message content remains in its existing lifecycle.
public struct PostgresMessageMutationOperationStore:Sendable {
    private let database:any Database
    private let identities:(any MembershipIdentitySnapshotValidating)?
    private let contentReviewMode:ContentReviewMode
    private let clock:@Sendable () -> Date
    private let committedMessageObserver: (any CommittedMessageBatchObserving)?
    public init(database:any Database,contentReviewMode:ContentReviewMode,identities:(any MembershipIdentitySnapshotValidating)? = nil,clock:@escaping @Sendable () -> Date = Date.init,committedMessageObserver: (any CommittedMessageBatchObserving)? = nil) { self.database=database;self.contentReviewMode=contentReviewMode;self.identities=identities;self.clock=clock;self.committedMessageObserver=committedMessageObserver }
    public func edit(_ command:MessageEditOperationCommand,token:RoomActivationToken,capacityProfile:CapacityProfile,eventID:EventID,now:Date,maximumUTF8Bytes:Int) async throws -> MessageMutationRecoveryResult {
        let identity=try command.identity, fingerprint=try command.fingerprint
        return try await execute(identity:identity,fingerprint:fingerprint,deadline:command.firstSubmissionDeadlineMilliseconds,token:token,now:now) { transaction in
            let outcome=try await PostgresMessageEditPersistence(transaction:transaction,contentReviewMode:contentReviewMode,identities:identities)
                .edit(command:command.domainCommand(maximumUTF8Bytes:maximumUTF8Bytes),capacityProfile:capacityProfile,eventID:eventID,now:now)
            switch outcome {
            case .edited(let value): return .terminal(.committed(try .init(messageID:value.messageID,messageRevision:value.messageRevision,roomSequence:value.roomSequence,eventID:value.eventID)), isNewEvent: true)
            case .idempotent(let value): return .terminal(.committed(try .init(messageID:value.messageID,messageRevision:value.messageRevision,roomSequence:value.roomSequence,eventID:value.eventID)))
            case .revisionConflict(let revision): return .terminal(.rejected(.revisionConflict(current:revision)))
            case .alreadyWithdrawn: return .terminal(.rejected(.alreadyWithdrawn))
            case .idempotencyConflict: throw MessageOperationValidationError.invalidReceipt
            case .rateLimited(let seconds): return .deferred(try .init(identity:identity,fingerprint:fingerprint,reason:.rateLimited,retryAfterMilliseconds:UInt64(min(86_400,max(1,seconds)))*1000))
            case .unavailable: return .deferred(try .init(identity:identity,fingerprint:fingerprint,reason:.admissionUnavailable,retryAfterMilliseconds:nil))
            }
        }
    }
    public func withdraw(_ command:MessageWithdrawalOperationCommand,token:RoomActivationToken,capacityProfile:CapacityProfile,eventID:EventID,now:Date) async throws -> MessageMutationRecoveryResult {
        let identity=try command.identity, fingerprint=try command.fingerprint
        return try await execute(identity:identity,fingerprint:fingerprint,deadline:command.firstSubmissionDeadlineMilliseconds,token:token,now:now) { transaction in
            let outcome=try await PostgresMessageWithdrawalPersistence(transaction:transaction)
                .withdraw(command:command.domainCommand(),capacityProfile:capacityProfile,eventID:eventID,now:now)
            switch outcome {
            case .withdrawn(let value): return .terminal(.committed(try .init(messageID:value.messageID,messageRevision:value.messageRevision,roomSequence:value.roomSequence,eventID:value.eventID)), isNewEvent: true)
            case .idempotent(let value): return .terminal(.committed(try .init(messageID:value.messageID,messageRevision:value.messageRevision,roomSequence:value.roomSequence,eventID:value.eventID)))
            case .revisionConflict(let revision): return .terminal(.rejected(.revisionConflict(current:revision)))
            case .alreadyWithdrawn: return .terminal(.rejected(.alreadyWithdrawn))
            case .idempotencyConflict: throw MessageOperationValidationError.invalidReceipt
            case .rateLimited(let seconds): return .deferred(try .init(identity:identity,fingerprint:fingerprint,reason:.rateLimited,retryAfterMilliseconds:UInt64(min(86_400,max(1,seconds)))*1000))
            case .unavailable: return .deferred(try .init(identity:identity,fingerprint:fingerprint,reason:.admissionUnavailable,retryAfterMilliseconds:nil))
            }
        }
    }
    public func recover(_ request: MessageMutationRecoveryRequest, token: RoomActivationToken,
                        now: Date) async throws -> MessageMutationRecoveryResult {
        try await recoverMessageOperation(database: database, action: request.action, unresolved: .unresolved,
            lock: { try await lockedContext(identity: request.identity, token: token, database: $0).sql },
            existing: { sql in
                if let prior = try await self.existing(identity: request.identity, fingerprint: request.fingerprint, sql: sql) {
                    return prior
                }
                if let deadline = request.firstSubmissionDeadlineMilliseconds {
                    let currentNow = self.clock()
                    let nowMS = try self.timestamp(currentNow)
                    if MessageSendSubmissionWindow.isPastRecoveryRetention(
                        firstSubmissionDeadlineMilliseconds: deadline,
                        nowMilliseconds: nowMS
                    ) {
                        return .receipt(try MessageMutationReceipt(
                            identity: request.identity,
                            fingerprint: request.fingerprint,
                            outcome: .rejected(.expiredUnsubmitted),
                            resolvedAtMilliseconds: nowMS
                        ))
                    }
                }
                return nil
            },
            close: { .receipt(try await self.persist(identity: request.identity, fingerprint: request.fingerprint,
                outcome: .closed, now: now, sql: $0)) })
    }
    private func execute(identity:OperationIdentity,fingerprint:OperationFingerprint,deadline:UInt64,token:RoomActivationToken,now:Date,body:@escaping @Sendable(any Database) async throws -> MutationBodyResult) async throws -> MessageMutationRecoveryResult {
        let committed: (MessageMutationRecoveryResult, Bool) = try await withRoomScopedTransaction(database:database) { transaction in
            let context=try await lockedContext(identity:identity,token:token,database:transaction)
            if let result=try await existing(identity:identity,fingerprint:fingerprint,sql:context.sql) { return (result, false) }
            // The body captures the caller timestamp; validate it only after original proof lookup.
            _ = try timestamp(now)
            let now=clock()
            let nowMS=try timestamp(now)
            if MessageSendSubmissionWindow.isPastRecoveryRetention(
                firstSubmissionDeadlineMilliseconds: deadline,
                nowMilliseconds: nowMS
            ) {
                return (.receipt(try MessageMutationReceipt(
                    identity: identity,
                    fingerprint: fingerprint,
                    outcome: .rejected(.expiredUnsubmitted),
                    resolvedAtMilliseconds: nowMS
                )), false)
            }
            guard deadline>nowMS,deadline-nowMS<=600_000 else {
                return (.receipt(try await persist(identity:identity,fingerprint:fingerprint,outcome:.rejected(.expiredUnsubmitted),now:now,sql:context.sql)), false)
            }
            let result:MutationBodyResult
            do { result=try await body(transaction) }
            catch MessageEditStoreError.roomNotFound { result = .terminal(.rejected(.roomNotFound)) }
            catch MessageEditStoreError.messageNotFound { result = .terminal(.rejected(.messageNotFound)) }
            catch MessageEditStoreError.actorNotAuthor { result = .terminal(.rejected(.permissionDenied)) }
            catch MessageWithdrawalStoreError.roomNotFound { result = .terminal(.rejected(.roomNotFound)) }
            catch MessageWithdrawalStoreError.messageNotFound { result = .terminal(.rejected(.messageNotFound)) }
            catch MessageWithdrawalStoreError.actorNotAuthor { result = .terminal(.rejected(.permissionDenied)) }
            catch RoomWriteStoreError.actorNotEligible { result = .terminal(.rejected(.permissionDenied)) }
            catch RoomWriteStoreError.actorMuted { result = .terminal(.rejected(.permissionDenied)) }
            catch RoomWriteStoreError.roomFrozen { result = .terminal(.rejected(.permissionDenied)) }
            switch result {
            case .terminal(let outcome, let isNewEvent): return (.receipt(try await persist(identity:identity,fingerprint:fingerprint,outcome:outcome,now:now,sql:context.sql)), isNewEvent)
            case .deferred(let hint): return (.deferred(hint), false)
            }
        }
        if committed.1, case .receipt(let receipt) = committed.0, case .committed(let event) = receipt.outcome {
            committedMessageObserver?.observeCommittedRoomSequence(roomID: token.roomID, roomSequence: event.roomSequence, activation: token)
        }
        return committed.0
    }
    private func lockedContext(identity:OperationIdentity,token:RoomActivationToken,database:any Database) async throws -> (sql:any SQLDatabase,room:UUID) {
        guard identity.kind == .editMessage || identity.kind == .withdrawMessage,
              case .message(let roomID,_)=identity.scope,roomID==token.roomID,
              let room=roomID.uuidValue,let actor=identity.accountID.uuidValue,
              let operation=UUID(uuidString:identity.operation.rawOperationID),let sql=database as? any SQLDatabase else { throw RoomCallFailure.notAccepted(.invalidRequest) }
        // Preserve the inner mutation lock ordering while replacing its retained ledger.
        try await lockMessageOperation(actor: actor, operation: operation, token: token, sql: sql)
        return (sql,room)
    }
    private func existing(identity: OperationIdentity, fingerprint: OperationFingerprint, sql: any SQLDatabase) async throws -> MessageMutationRecoveryResult? {
        try await readMessageOperationReceipt(MessageMutationReceipt.self,
            query: "SELECT receipt::text AS receipt FROM im.message_mutation_receipts WHERE actor_user_id=\(bind: try identity.accountID.requireUUID()) AND operation_id=\(bind: try (identity.operation.rawOperationID).requireUUID())",
            sql: sql, validates: { $0.validates(identity: identity, fingerprint: fingerprint) },
            receipt: { .receipt($0) }, conflict: .fingerprintConflict)
    }
    private func persist(identity:OperationIdentity,fingerprint:OperationFingerprint,outcome:MessageMutationTerminalOutcome,now:Date,sql:any SQLDatabase) async throws -> MessageMutationReceipt {
        let receipt=try MessageMutationReceipt(identity:identity,fingerprint:fingerprint,outcome:outcome,resolvedAtMilliseconds:timestamp(now))
        guard case .message(let room,let message)=identity.scope else { throw MessageOperationValidationError.invalidKind }
        let payload=try encodePersistenceJSON(receipt)
        try await sql.raw("""
            INSERT INTO im.message_mutation_receipts(actor_user_id,operation_id,room_id,message_id,kind,fingerprint_version,request_fingerprint,receipt,resolved_at)
            VALUES(\(bind:try identity.accountID.requireUUID()),\(bind:try (identity.operation.rawOperationID).requireUUID()),\(bind:try room.requireUUID()),\(bind:try message.requireUUID()),\(bind:identity.kind.rawValue),\(bind:Int16(fingerprint.version)),\(bind:fingerprint.digest),\(bind:payload)::jsonb,\(bind:now))
            """).run()
        return receipt
    }
    private func timestamp(_ date: Date) throws -> UInt64 {
        try persistenceMilliseconds(date, invalid: MessageOperationValidationError.invalidReceipt)
    }
}

private enum MutationBodyResult:Sendable { case terminal(MessageMutationTerminalOutcome, isNewEvent: Bool = false),deferred(MessageOperationRetryHint) }
