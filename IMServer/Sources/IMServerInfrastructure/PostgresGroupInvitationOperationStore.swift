import IMServerApplication
import IMServerContracts
import Crypto
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import SQLKit

/// The room owner is the single transaction boundary for the domain fact and
/// immutable operation proof. Global quota authority comes from the account coordinator.
public struct PostgresGroupInvitationOperationStore: Sendable {
    private let database: any Database
    private var permissionCommit: RoomPermissionCommit?
    package func usingPermissionCommit(_ commit: RoomPermissionCommit?) -> Self {
        var copy = self; copy.permissionCommit = commit; return copy
    }
    private let activation: RoomActivationWriteScope
    private let primitive: PostgresGroupInvitationStore
    private let issuer: GroupInviteSecretIssuer
    private let policy: GroupInvitationPolicy
    private let capacity: CapacityProfile
    init(database: any Database, activationToken: RoomActivationToken, identities: any GroupInvitationIdentityReading,
         issuer: GroupInviteSecretIssuer, policy: GroupInvitationPolicy, capacity: CapacityProfile, inviteID: GroupInviteID? = nil) throws {
        self.database = database; self.activation = try .init(tokens:[activationToken])
        self.primitive = try .init(database:database,identities:identities,activationToken:activationToken,inviteID:inviteID)
        self.issuer = issuer; self.policy = policy; self.capacity = capacity
    }
    public func baseline(roomID: RoomID, actorUserID: UserID) async throws -> GroupInvitationOperationBaseline {
        try await withPostgresTransactionRetry(database:database,maximumRetryCount:0,useRoomDeadline:true) { tx in
            let sql = try sqlDatabase(tx)
            let revision = try await primitive.usingOperationTransaction(tx).operationMembershipRevision(roomID:roomID,actorUserID:actorUserID,management:true,sql:sql)
            return try .init(roomID:roomID,membershipRevision:revision)
        }
    }
    public func admit(_ intent: GroupInvitationOperationIntent, now: Date = Date()) async throws -> GroupInvitationAdmissionResult {
        try await withPostgresTransactionRetry(database:database,maximumRetryCount:0,classifyCommitFailure:true,useRoomDeadline:true) { tx in
            let sql = try sqlDatabase(tx)
            try await lock(intent,sql:sql); try await activation.require([try intent.roomID.requireUUID()],sql:sql)
            if let receipt = try await receipt(intent,sql:sql) { return receipt.validates(intent:intent) ? .terminal(receipt) : .fingerprintConflict }
            if let stored = try await admission(intent,sql:sql) {
                guard stored.validates(intent:intent) else { return .fingerprintConflict }
                return try milliseconds(now) < stored.expiresAtMilliseconds ? .admitted(stored) : .currentUnavailable(.admissionExpired)
            }
            let ms = try milliseconds(now)
            let maximum = CommandPolicy.registered(for:intent.identity.kind).firstSubmissionWindowMilliseconds!
            guard ms < intent.confirmedUntilMilliseconds, intent.confirmedUntilMilliseconds - ms <= maximum else { return .currentUnavailable(.admissionExpired) }
            let bound = primitive.usingOperationTransaction(tx)
            do {
                let revision = try await bound.operationMembershipRevision(roomID:intent.roomID,actorUserID:intent.identity.accountID,management:intent.action.observedMembershipRevision != nil,sql:sql)
                if let expected = intent.action.observedMembershipRevision, expected != revision { return .currentUnavailable(.membershipChanged(currentRevision:revision)) }
                if let rejection = try await validateTarget(intent,now:now,sql:sql) { return .currentUnavailable(rejection) }
                let value = try GroupInvitationAdmission(id:.init(uuid:UUID()),identity:intent.identity,intentFingerprint:intent.fingerprint,membershipRevision:revision,issuedAtMilliseconds:ms,expiresAtMilliseconds:min(intent.confirmedUntilMilliseconds,ms + 120_000))
                try await PostgresOperationLedger.insertRoomAdmission(domain: .groupInvitation, actorUserID: try intent.identity.accountID.requireUUID(), operationID: operationID(intent), roomID: try intent.roomID.requireUUID(), kind: intent.identity.kind.rawValue, payloadJSON: try json(value), sql: sql)
                return .admitted(value)
            } catch let error as GroupInvitationServiceError {
                guard let reason = rejection(error) else { throw error }; return .currentUnavailable(reason)
            }
        }
    }
    public func submit(_ execution: GroupInvitationExecutionRequest, now: Date = Date()) async throws -> GroupInvitationOperationRecoveryResult {
        try await withRoomPermissionCommit(database: database, permissionCommit: permissionCommit) { tx in
            let sql = try sqlDatabase(tx); let command = execution.command; let intent = command.intent
            try await lock(intent,sql:sql); try await activation.require([try intent.roomID.requireUUID()],sql:sql)
            if let prior = try await receipt(intent,sql:sql) { return prior.validates(intent:intent) ? .receipt(prior) : .fingerprintConflict }
            guard let context = try await admission(intent,sql:sql), context == command.admission else { return try await save(intent,.rejected(.invalidAdmission),now:now,sql:sql) }
            guard try milliseconds(now) < context.expiresAtMilliseconds else { return try await save(intent,.rejected(.admissionExpired),now:now,sql:sql) }
            let bound = primitive.usingOperationTransaction(tx)
            do {
                let revision = try await bound.operationMembershipRevision(roomID:intent.roomID,actorUserID:intent.identity.accountID,management:intent.action.observedMembershipRevision != nil,sql:sql)
                if let expected = intent.action.observedMembershipRevision, expected != revision { return try await save(intent,.rejected(.membershipChanged(currentRevision:revision)),now:now,sql:sql) }
                let value: GroupInvitationOperationValue
                var satisfied = false
                switch intent.action {
                case .create(let lifetime,let uses,_):
                    let request = try creationRequest(command,now:now)
                    let stored = try await bound.create(request)
                    // Compare the immutable database binding, not a subtraction
                    // of decoded floating-point Dates. Encoding either endpoint
                    // can truncate a microsecond when crossing the PG epoch.
                    guard let expectedTimestamps = request.persistedTimestamps,
                          stored.persistedTimestamps == expectedTimestamps else {
                        throw GroupInvitationServiceError.corruptPersistenceState
                    }
                    // The exact persisted binding was checked above. Publish
                    // the original integer times instead of re-encoding Date.
                    value = .inviteCreated(inviteID:stored.inviteID,
                        createdAtMilliseconds:command.admission.issuedAtMilliseconds,
                        expiresAtMilliseconds:command.admission.issuedAtMilliseconds + lifetime * 1_000,
                        maximumApprovedUses:uses)
                case .revoke(let invite,_):
                    try await bound.revoke(inviteID:invite,roomID:intent.roomID,actorUserID:intent.identity.accountID,operationID:.init(intent.identity.operation.rawOperationID),now:now)
                    value = .inviteRevoked(inviteID:invite)
                case .submit(let invite,let digest,let note):
                    guard let wire = execution.quotaIntent else { throw GroupInvitationServiceError.conflict }
                    let quota = try wire.toDomain()
                    guard quota.applicantUserID == (try intent.identity.accountID.requireUUID()), quota.roomID == (try intent.roomID.requireUUID()), quota.inviteID == (try invite.requireUUID()), quota.tokenDigest == digest else { throw GroupInvitationServiceError.conflict }
                    // An existing canonical reservation can represent an already-pending
                    // request; a fresh operation must not silently edit that request's note.
                    if quota.operationID == (try operationID(intent)) && quota.note != note { throw GroupInvitationServiceError.conflict }
                    let outcome = try await bound.applyReservedSubmission(quota,now:now)
                    switch outcome.outcome {
                    case .pending,.approved,.rejected,.cancelled:
                        guard let request = outcome.targetRequestID else { throw GroupInvitationServiceError.corruptPersistenceState }
                        if outcome.outcome == .rejected || outcome.outcome == .cancelled { return try await save(intent,.rejected(.requestAlreadyDecided),now:now,sql:sql) }
                        satisfied = quota.operationID != (try operationID(intent)) || outcome.outcome == .approved
                        value = .requestSubmitted(requestID:.init(uuid:request),inviteID:invite)
                    case .alreadyMember: return try await save(intent,.rejected(.alreadyMember),now:now,sql:sql)
                    case .unavailable: return try await save(intent,.rejected(.inviteUnavailable),now:now,sql:sql)
                    case .permissionDenied: return try await save(intent,.rejected(.permissionDenied),now:now,sql:sql)
                    case .rateLimited: return .deferred(try hint(intent,reason:.rateLimited,milliseconds:1_000))
                    }
                case .cancel(let request):
                    let record = try await bound.cancel(roomID:intent.roomID,requestID:request,applicantUserID:intent.identity.accountID,now:now)
                    guard record.state == .cancelled else { return try await save(intent,.rejected(.requestAlreadyDecided),now:now,sql:sql) }
                    value = .requestCancelled(requestID:request)
                case .decide(let request,let decision,let expected):
                    let operation = try GroupJoinDecisionOperationID(intent.identity.operation.rawOperationID)
                    if decision == .reject {
                        switch try await bound.reject(roomID:intent.roomID,requestID:request,reviewerUserID:intent.identity.accountID,operationID:operation,now:now) {
                        case .rejected: value = .requestDecided(requestID:request,decision:decision,membershipRevision:nil)
                        default: return try await save(intent,.rejected(.requestAlreadyDecided),now:now,sql:sql)
                        }
                    } else {
                        switch try await bound.approve(roomID:intent.roomID,requestID:request,reviewerUserID:intent.identity.accountID,operationID:operation,capacityProfile:capacity,eventID:.init(uuid:UUID()),now:now) {
                        case .approved: value = .requestDecided(requestID:request,decision:decision,membershipRevision:expected + 1)
                        case .rateLimited(let seconds): return .deferred(try hint(intent,reason:.rateLimited,milliseconds:UInt64(max(1,seconds))*1_000))
                        case .memberLimitReached: return try await save(intent,.rejected(.memberLimitReached),now:now,sql:sql)
                        case .unavailable: return .deferred(try hint(intent,reason:.admissionUnavailable,milliseconds:nil))
                        default: return try await save(intent,.rejected(.requestAlreadyDecided),now:now,sql:sql)
                        }
                    }
                }
                return try await save(intent,satisfied ? .alreadySatisfied(value) : .applied(value),now:now,sql:sql)
            } catch let error as GroupInvitationServiceError {
                if error == .rateLimited { return .deferred(try hint(intent,reason:.rateLimited,milliseconds:1_000)) }
                guard let reason = rejection(error) else { throw error }
                return try await save(intent,.rejected(reason),now:now,sql:sql)
            }
        }
    }
    public func recover(_ request: GroupInvitationRecoveryRequest, now: Date = Date()) async throws -> GroupInvitationOperationRecoveryResult {
        try await withPostgresTransactionRetry(database:database,maximumRetryCount:0,classifyCommitFailure:true,useRoomDeadline:true) { tx in
            let sql = try sqlDatabase(tx); let intent = request.intent
            try await lock(intent,sql:sql); try await activation.require([try intent.roomID.requireUUID()],sql:sql)
            if let value = try await receipt(intent,sql:sql) { return value.validates(intent:intent) ? .receipt(value) : .fingerprintConflict }
            if let context = try await admission(intent,sql:sql), !context.validates(intent:intent) { return .fingerprintConflict }
            return request.action == .closeIfAbsent ? try await save(intent,.closed,now:now,sql:sql) : .unresolved
        }
    }
    func creationRequest(_ command: GroupInvitationOperationCommand, now: Date) throws -> GroupInviteCreatePersistenceRequest {
        try groupInvitationCreationRequest(command,issuer:issuer,policy:policy,now:now)
    }
    private func validateTarget(_ intent: GroupInvitationOperationIntent, now: Date, sql: any SQLDatabase) async throws -> GroupInvitationOperationRejection? {
        switch intent.action {
        case .submit(let invite,let digest,_):
            guard let row = try await sql.raw("SELECT COUNT(*)::bigint AS value FROM im.group_invite_links WHERE invite_id = \(bind: try invite.requireUUID()) AND room_id = \(bind: try intent.roomID.requireUUID()) AND token_digest = \(bind: digest) AND state = 'active' AND expires_at > \(bind: now) AND approved_use_count < maximum_approved_uses").first(decoding: Count.self),row.value == 1 else { return .inviteUnavailable }
        case .cancel(let request):
            guard try await sql.raw("SELECT COUNT(*)::bigint AS value FROM im.group_join_requests WHERE request_id = \(bind: try request.requireUUID()) AND room_id = \(bind: try intent.roomID.requireUUID()) AND applicant_user_id = \(bind: try intent.identity.accountID.requireUUID()) AND state = 'pending'").first(decoding:Count.self)?.value == 1 else { return .requestNotFound }
        case .decide(let request,_,_):
            guard try await sql.raw("SELECT COUNT(*)::bigint AS value FROM im.group_join_requests WHERE request_id = \(bind: try request.requireUUID()) AND room_id = \(bind: try intent.roomID.requireUUID()) AND state = 'pending'").first(decoding:Count.self)?.value == 1 else { return .requestAlreadyDecided }
        case .revoke(let invite,_):
            guard try await sql.raw("SELECT COUNT(*)::bigint AS value FROM im.group_invite_links WHERE invite_id = \(bind: try invite.requireUUID()) AND room_id = \(bind: try intent.roomID.requireUUID())").first(decoding:Count.self)?.value == 1 else { return .inviteUnavailable }
        case .create: break
        }
        return nil
    }
    private struct TextRow: Decodable { let value: String }
    private struct Count: Decodable { let value: Int64 }
    private func operationID(_ intent: GroupInvitationOperationIntent) throws -> UUID { try intent.identity.operation.rawOperationID.requireUUID() }
    private func lock(_ intent: GroupInvitationOperationIntent,sql:any SQLDatabase) async throws { try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: (try intent.identity.accountID.requireUUID()).uuidString + ":" + (try operationID(intent)).uuidString),0))").run() }
    private func sqlDatabase(_ db:any Database) throws -> any SQLDatabase { guard let sql = db as? any SQLDatabase else { throw GroupInvitationServiceError.corruptPersistenceState }; return sql }
    private func milliseconds(_ date:Date) throws -> UInt64 { guard postgresTimestampCanEncode(date) else { throw GroupInvitationServiceError.corruptPersistenceState }; guard let value=UInt64(exactly:try gatewayMilliseconds(date)) else { throw GroupInvitationServiceError.corruptPersistenceState }; return value }
    private func json<T:Encodable>(_ value:T) throws -> String { try encodePersistenceJSON(value) }
    private func admission(_ intent:GroupInvitationOperationIntent,sql:any SQLDatabase) async throws -> GroupInvitationAdmission? {
        guard let payload = try await PostgresOperationLedger.loadRoomAdmissionJSON(domain: .groupInvitation, actorUserID: try intent.identity.accountID.requireUUID(), operationID: operationID(intent), sql: sql) else { return nil }
        return try decodePersistenceJSON(GroupInvitationAdmission.self, from: payload)
    }
    private func receipt(_ intent:GroupInvitationOperationIntent,sql:any SQLDatabase) async throws -> GroupInvitationOperationReceipt? {
        guard let payload = try await PostgresOperationLedger.loadRoomReceiptJSON(domain: .groupInvitation, actorUserID: try intent.identity.accountID.requireUUID(), operationID: operationID(intent), sql: sql) else { return nil }
        return try decodePersistenceJSON(GroupInvitationOperationReceipt.self, from: payload)
    }
    private func save(_ intent:GroupInvitationOperationIntent,_ outcome:GroupInvitationOperationTerminalOutcome,now:Date,sql:any SQLDatabase) async throws -> GroupInvitationOperationRecoveryResult {
        let value = try GroupInvitationOperationReceipt(intent:intent,outcome:outcome,resolvedAtMilliseconds:milliseconds(now))
        try await PostgresOperationLedger.insertRoomReceipt(domain: .groupInvitation, actorUserID: try intent.identity.accountID.requireUUID(), operationID: operationID(intent), roomID: try intent.roomID.requireUUID(), kind: intent.identity.kind.rawValue, payloadJSON: try json(value), sql: sql)
        return .receipt(value)
    }
    private func rejection(_ error:GroupInvitationServiceError)->GroupInvitationOperationRejection? {
        switch error { case .permissionDenied:.permissionDenied;case .roomNotFound:.roomNotFound;case .requestNotFound:.requestNotFound;case .inviteNotFound,.creationExpired:.inviteUnavailable;case .conflict:.requestAlreadyDecided;default:nil }
    }
    private func hint(_ intent:GroupInvitationOperationIntent,reason:MessageOperationRetryHint.Reason,milliseconds:UInt64?) throws -> MessageOperationRetryHint { try .init(identity:intent.identity,fingerprint:intent.fingerprint,reason:reason,retryAfterMilliseconds:milliseconds) }
}
