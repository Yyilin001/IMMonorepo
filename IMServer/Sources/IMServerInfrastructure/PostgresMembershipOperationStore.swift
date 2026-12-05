import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import SQLKit

/// Short online admission and permanent original outcomes, owned by the room activation.
public struct PostgresMembershipOperationStore:Sendable {
    private let database:any Database
    private var permissionCommit: RoomPermissionCommit?
    package func usingPermissionCommit(_ commit: RoomPermissionCommit?) -> Self {
        var copy = self; copy.permissionCommit = commit; return copy
    }
    private let clock:@Sendable () -> Date
    public init(database:any Database,clock:@escaping @Sendable () -> Date=Date.init) { self.database=database;self.clock=clock }
    public func admit(_ intent:MembershipIntent,identitySnapshot:MembershipIdentitySnapshot,token:RoomActivationToken) async throws -> MembershipAdmissionResult {
        guard intent.targetUserID.uuidValue != nil else { throw MembershipOperationValidationError.invalidIntent }
        return try await withRoomScopedTransaction(database:database) { transaction in
            let sql=try await lock(identity:intent.identity,token:token,database:transaction)
            if let prior=try await admission(identity:intent.identity,sql:sql) {
                guard prior.validates(intent:intent) else { return .fingerprintConflict }
                return .admitted(prior)
            }
            let observed=try await authorization(intent,identitySnapshot:identitySnapshot,sql:sql)
            switch observed {
            case .failure(let reason):return .currentUnavailable(reason)
            case .success(let state):
                let issued=try milliseconds(clock())
                guard intent.confirmedUntilMilliseconds>issued else { return .currentUnavailable(.confirmationExpired) }
                guard intent.confirmedUntilMilliseconds-issued<=120_000 else { return .currentUnavailable(.invalidConfirmationDeadline) }
                let context=try MembershipAdmission(id:.init(uuid:UUID()),identity:intent.identity,intentFingerprint:intent.fingerprint,action:intent.action,
                    membershipRevision:state.revision,targetJoinedRevision:state.targetJoinedRevision,issuedAtMilliseconds:issued,
                    expiresAtMilliseconds:min(intent.confirmedUntilMilliseconds,issued+120_000))
                try await sql.raw("""
                    INSERT INTO im.membership_operation_admissions(actor_user_id,operation_id,room_id,admission)
                    VALUES(\(bind:intent.actorUserID.uuidValue!),\(bind:intent.operationID.uuidValue!),\(bind:intent.roomID.uuidValue!),\(bind:json(context))::jsonb)
                    """).run()
                return .admitted(context)
            }
        }
    }
    public func submit(_ command:MembershipOperationCommand,token:RoomActivationToken,
                       capacityProfile:CapacityProfile,eventID:EventID,identitySnapshot:MembershipIdentitySnapshot) async throws -> MembershipRecoveryResult {
        guard command.intent.targetUserID.uuidValue != nil else { throw MembershipOperationValidationError.invalidIntent }
        return try await withRoomPermissionCommit(database: database, permissionCommit: permissionCommit) { transaction in
            let sql=try await lock(identity:command.identity,token:token,database:transaction)
            if let prior=try await original(identity:command.identity,fingerprint:command.fingerprint,sql:sql) { return prior }
            var now=clock(),nowMS=try milliseconds(now)
            var outcome:MembershipTerminalOutcome
            guard let context=try await admission(identity:command.identity,sql:sql),context==command.admission else {
                return .receipt(try await persist(command.identity,command.fingerprint,.rejected(.invalidAdmission),at:nowMS,sql:sql))
            }
            guard nowMS<context.expiresAtMilliseconds else {
                return .receipt(try await persist(command.identity,command.fingerprint,.rejected(.admissionExpired),at:nowMS,sql:sql))
            }
            switch try await authorization(command.intent,identitySnapshot:identitySnapshot,sql:sql) {
            case .failure(let reason):
                let rejection:MembershipOperationRejection
                switch reason {
                case .permissionDenied:rejection = .permissionDenied
                case .roomNotFound:rejection = .roomNotFound
                case .targetNotMember:rejection = .targetNotMember
                case .targetAlreadyMember:rejection = .targetAlreadyMember
                case .targetUnavailable:rejection = .targetUnavailable
                case .membershipChanged(let revision):rejection = .membershipChanged(currentRevision:revision)
                default:throw MembershipOperationValidationError.invalidAdmission
                }
                outcome = .rejected(rejection)
            case .success(let state):
                guard state.targetJoinedRevision==context.targetJoinedRevision else {
                    return .receipt(try await persist(command.identity,command.fingerprint,.rejected(.membershipChanged(currentRevision:state.revision)),at:nowMS,sql:sql))
                }
                now=clock();nowMS=try milliseconds(now)
                guard nowMS<context.expiresAtMilliseconds else {
                    return .receipt(try await persist(command.identity,command.fingerprint,.rejected(.admissionExpired),at:nowMS,sql:sql))
                }
                do {
                    let domain=try ChangeRoomMembershipCommand(roomID:command.intent.roomID,actorUserID:command.intent.actorUserID,operationID:command.intent.operationID,targetUserID:command.intent.targetUserID,action:command.intent.action,expectedMembershipRevision:command.intent.expectedMembershipRevision)
                    switch try await PostgresRoomMembershipStore.change(in:sql,command:domain,identitySnapshot:identitySnapshot,activationScope:.init(tokens:[token]),capacityProfile:capacityProfile,eventID:eventID,now:now,writeOperationLedger:false) {
                    case .changed(let result):
                        nowMS=try milliseconds(result.createdAt)
                        outcome = .changed(try .init(membershipRevision:result.membershipRevision,roomSequence:result.roomSequence,eventID:result.eventID))
                    case .revisionConflict(let current):outcome = .rejected(.membershipChanged(currentRevision:current))
                    case .targetAlreadyMember:outcome = .rejected(.targetAlreadyMember)
                    case .targetNotMember:outcome = .rejected(.targetNotMember)
                    case .memberLimitReached:outcome = .rejected(.memberLimitReached)
                    case .rateLimited(let seconds):return .deferred(try .init(identity:command.identity,fingerprint:command.fingerprint,reason:.rateLimited,retryAfterMilliseconds:UInt64(min(86_400,max(1,seconds)))*1000))
                    case .unavailable:return .deferred(try .init(identity:command.identity,fingerprint:command.fingerprint,reason:.admissionUnavailable,retryAfterMilliseconds:nil))
                    case .idempotent,.idempotencyConflict:throw MembershipOperationValidationError.invalidReceipt
                    }
                } catch RoomMembershipStoreError.actorNotOwner { outcome = .rejected(.permissionDenied) }
                  catch RoomMembershipStoreError.targetUnavailable { outcome = .rejected(.targetUnavailable) }


            }
            let receipt=try await persist(command.identity,command.fingerprint,outcome,at:nowMS,sql:sql)
            guard receipt.validates(command:command) else { throw MembershipOperationValidationError.invalidReceipt }
            return .receipt(receipt)
        }
    }
    public func recover(_ request:MembershipRecoveryRequest,token:RoomActivationToken) async throws -> MembershipRecoveryResult {
        try await withRoomScopedTransaction(database:database) { transaction in
            let sql=try await lock(identity:request.identity,token:token,database:transaction)
            if let prior=try await original(identity:request.identity,fingerprint:request.fingerprint,sql:sql) { return prior }
            guard request.action == .closeIfAbsent else { return .unresolved }
            return .receipt(try await persist(request.identity,request.fingerprint,.closed,at:milliseconds(clock()),sql:sql))
        }
    }
    private enum Authorization { case success(State),failure(MembershipAdmissionUnavailable) }
    private struct State { let revision:UInt64;let targetJoinedRevision:UInt64? }
    private func authorization(_ intent:MembershipIntent,identitySnapshot:MembershipIdentitySnapshot,sql:any SQLDatabase) async throws -> Authorization {
        guard identitySnapshot.actorUserID==intent.actorUserID,identitySnapshot.targetUserID==intent.targetUserID else { throw MembershipOperationValidationError.invalidIntent }
        guard identitySnapshot.actorIsActive else { return .failure(.permissionDenied) }
        if intent.action == .add,!identitySnapshot.targetIsActive { return .failure(.targetUnavailable) }
        guard let row=try await sql.raw("SELECT r.room_kind AS kind,r.membership_revision,g.owner_user_id FROM im.rooms r LEFT JOIN im.group_rooms g ON g.room_id=r.room_id WHERE r.room_id=\(bind:intent.roomID.uuidValue!) FOR UPDATE OF r").first(decoding:RoomRow.self) else { return .failure(.roomNotFound) }
        guard row.kind=="group",row.membership_revision>=0,let actor=try await activeMember(intent.actorUserID,intent:intent,revision:row.membership_revision,sql:sql),let role=RoomMembershipRole(rawValue:actor.role) else { return .failure(.permissionDenied) }
        let isSelfExit = intent.action == .remove && intent.actorUserID == intent.targetUserID
        if !isSelfExit {
            let required:GroupPermission=intent.action == .add ? .inviteMembers:.removeMembers
            let configured=try await resolvedGroupPermissions(roomID:intent.roomID.uuidValue!,role:role,sql:sql)
            guard GroupPermissionDefaults.allows(role:role,permission:required,configured:configured) else { return .failure(.permissionDenied) }
        }
        guard UInt64(row.membership_revision)==intent.expectedMembershipRevision else { return .failure(.membershipChanged(currentRevision:UInt64(row.membership_revision))) }
        let target=try await activeMember(intent.targetUserID,intent:intent,revision:row.membership_revision,sql:sql)
        switch intent.action {
        case .add:guard target == nil else { return .failure(.targetAlreadyMember) }
        case .remove:
            guard let target else { return .failure(.targetNotMember) }
            guard let owner = row.owner_user_id, owner != intent.targetUserID.uuidValue!, target.role != "owner" else { return .failure(.permissionDenied) }
            guard target.joined_revision>=0 else { throw RoomMembershipStoreError.corruptPersistenceState }
        }
        return .success(.init(revision:UInt64(row.membership_revision),targetJoinedRevision:target.map{UInt64($0.joined_revision)}))
    }
    private func activeMember(_ user:UserID,intent:MembershipIntent,revision:Int64,sql:any SQLDatabase) async throws -> MemberRow? {
        try await sql.raw("SELECT role,joined_revision FROM im.room_memberships WHERE room_id=\(bind:intent.roomID.uuidValue!) AND user_id=\(bind:user.uuidValue!) AND joined_revision<=\(bind:revision) AND (left_revision IS NULL OR left_revision>\(bind:revision)) ORDER BY joined_revision DESC LIMIT 1 FOR UPDATE").first(decoding:MemberRow.self)
    }
    private func lock(identity:OperationIdentity,token:RoomActivationToken,database:any Database) async throws -> any SQLDatabase {
        guard case .room(let room)=identity.scope,room==token.roomID,let actor=identity.accountID.uuidValue,let operation=UUID(uuidString:identity.operation.rawOperationID),let sql=database as? any SQLDatabase else { throw MembershipOperationValidationError.invalidIntent }
        let key=actor.uuidString+":"+operation.uuidString
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind:key),0))").run()
        try await requireRoomActivation(token:token,sql:sql)
        return sql
    }
    private func admission(identity:OperationIdentity,sql:any SQLDatabase) async throws -> MembershipAdmission? {
        guard let row=try await sql.raw("SELECT admission::text AS payload FROM im.membership_operation_admissions WHERE actor_user_id=\(bind:identity.accountID.uuidValue!) AND operation_id=\(bind:UUID(uuidString:identity.operation.rawOperationID)!)").first(decoding:PayloadRow.self) else { return nil }
        let value=try decodePersistenceJSON(MembershipAdmission.self, from: row.payload)
        return value
    }
    private func original(identity:OperationIdentity,fingerprint:OperationFingerprint,sql:any SQLDatabase) async throws -> MembershipRecoveryResult? {
        guard let row=try await sql.raw("SELECT receipt::text AS payload FROM im.membership_operation_receipts WHERE actor_user_id=\(bind:identity.accountID.uuidValue!) AND operation_id=\(bind:UUID(uuidString:identity.operation.rawOperationID)!)").first(decoding:PayloadRow.self) else { return nil }
        let value=try decodePersistenceJSON(MembershipReceipt.self, from: row.payload)
        guard value.identity==identity,value.fingerprint==fingerprint else { return .fingerprintConflict };return .receipt(value)
    }
    private func persist(_ identity:OperationIdentity,_ fingerprint:OperationFingerprint,_ outcome:MembershipTerminalOutcome,at:UInt64,sql:any SQLDatabase) async throws -> MembershipReceipt {
        let receipt=try MembershipReceipt(identity:identity,fingerprint:fingerprint,outcome:outcome,resolvedAtMilliseconds:at)
        try await sql.raw("INSERT INTO im.membership_operation_receipts(actor_user_id,operation_id,room_id,receipt) VALUES(\(bind:identity.accountID.uuidValue!),\(bind:UUID(uuidString:identity.operation.rawOperationID)!),\(bind:room(identity).uuidValue!),\(bind:json(receipt))::jsonb)").run()
        return receipt
    }
    private func room(_ identity:OperationIdentity) throws -> RoomID { guard case .room(let room)=identity.scope else { throw MembershipOperationValidationError.invalidIntent };return room }
    private func milliseconds(_ date: Date) throws -> UInt64 {
        try persistenceMilliseconds(date, invalid: MembershipOperationValidationError.invalidReceipt)
    }
    private func json<T:Encodable>(_ value:T) throws -> String { try encodePersistenceJSON(value) }
    private struct PayloadRow:Decodable { let payload:String }
    private struct RoomRow:Decodable { let kind:String;let membership_revision:Int64;let owner_user_id:UUID? }
    private struct MemberRow:Decodable { let role:String;let joined_revision:Int64 }
}
