import IMActorContracts
import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import SQLKit

/// Account preference entrypoint. Stranger policy changes always use the bound Owner.
public struct PostgresAccountPreferenceOperationStore: Sendable {
    private let persistence: PostgresAccountPreferencePersistence
    private let policyOwners: any PolicyMutationExecuting

    package init(
        database: any Database,
        projectionDelivery: any UserShardProjectionDelivering,
        policyOwners: any PolicyMutationExecuting,
        wakePublisher: any UserSyncWakePublishing = UserSyncWakeBroadcaster.shared
    ) {
        persistence = .init(database: database, projectionDelivery: projectionDelivery, wakePublisher: wakePublisher)
        self.policyOwners = policyOwners
    }

    public func snapshot(ownerUserID: UserID, kind: OperationKind) async throws -> AccountPreferenceSnapshot {
        try await persistence.snapshot(ownerUserID: ownerUserID, kind: kind)
    }

    public func recover(_ request: AccountPreferenceRecoveryRequest, now: Date) async throws -> AccountPreferenceRecoveryResult {
        try await persistence.recover(request, now: now)
    }

    public func submit(_ command:AccountPreferenceCommand,now:Date) async throws -> AccountPreferenceRecoveryResult {
        let result: AccountPreferenceRecoveryResult
        if command.identity.kind == .strangerMessagePreference {
            do {
                guard case .preference(let value) = try await policyOwners.change(.strangerPreference(command)) else {
                    throw AccountPreferenceValidationError.invalidReceipt
                }
                result = value
            } catch PolicyAuthorizationLifecycleError.identityConflict { result = .fingerprintConflict }
        } else {
            return try await persistence.submit(command, now: now)
        }
        try await persistence.deliver(result,identity:command.identity)
        return result
    }
}

/// Account preference effects, their durable propagation intents, and original proof commit together.
package struct PostgresAccountPreferencePersistence:Sendable {
    private let database:any Database
    private let delivery:any UserShardProjectionDelivering
    private let wakePublisher:any UserSyncWakePublishing
    package init(
        database:any Database,
        projectionDelivery:any UserShardProjectionDelivering,
        wakePublisher:any UserSyncWakePublishing = UserSyncWakeBroadcaster.shared
    ) {
        self.database=database
        self.delivery=projectionDelivery
        self.wakePublisher=wakePublisher
    }
    public func snapshot(ownerUserID:UserID,kind:OperationKind) async throws -> AccountPreferenceSnapshot {
        try await withPostgresTransactionRetry(database:database) { transaction in
            guard let sql=transaction as? any SQLDatabase,let owner=ownerUserID.uuidValue else { throw AccountPreferenceValidationError.invalidSnapshot }
            try await stateLock(owner,kind:kind,sql:sql)
            guard try await active(owner,sql:sql) else { throw SocialRelationshipStoreError.actorInactive }
            return try await .init(ownerUserID:ownerUserID,value:readValue(owner,kind:kind,sql:sql),revision:revision(owner,kind:kind,sql:sql))
        }
    }
    package func submit(_ command: AccountPreferenceCommand, now: Date) async throws -> AccountPreferenceRecoveryResult {
        guard command.identity.kind != .strangerMessagePreference else {
            throw AccountPreferenceValidationError.invalidCommand
        }
        let started = ContinuousClock.now
        let (result, committedSequence) = try await withPostgresTransactionRetry(database: database) { transaction in
            try await applyPreference(command, now: now, started: started, transaction: transaction, policyMutation: nil)
        }
        try await deliver(result, identity: command.identity, fallbackSequence: committedSequence)
        return result
    }
    package func applyPolicyOperation(_ command: AccountPreferenceCommand, now: Date,
                                      context: PolicyMutationContext) async throws -> AccountPreferenceRecoveryResult {
        guard command.identity.kind == .strangerMessagePreference else { throw AccountPreferenceValidationError.invalidCommand }
        let mutation = DurablePolicyMutation.strangerPreference(command)
        try context.require(scope: mutation.scope, operationKey: mutation.operationKey, fingerprint: mutation.fingerprint)
        return try await applyPreference(command, now: now, started: .now,
            transaction: context.transaction, policyMutation: context).result
    }

    private func applyPreference(_ command: AccountPreferenceCommand, now: Date, started: ContinuousClock.Instant,
        transaction: any Database, policyMutation: PolicyMutationContext?) async throws -> (result: AccountPreferenceRecoveryResult, committedSequence: UInt64?) {
            guard let sql=transaction as? any SQLDatabase else { throw AccountPreferenceValidationError.invalidCommand }
            try await operationLock(command.identity,sql:sql)
            if let prior=try await original(command.identity,fingerprint:command.fingerprint,sql:sql) { return (prior, nil) }
            let owner=try command.identity.accountID.requireUUID()
            try await stateLock(owner,kind:command.identity.kind,sql:sql)
            let duration=started.duration(to:.now).components
            let sampled=now.addingTimeInterval(Double(duration.seconds)+Double(duration.attoseconds)/1e18)
            guard postgresTimestampCanEncode(sampled),let row=try await sql.raw("SELECT \(bind:sampled)::timestamptz AS value").first(decoding:PreferenceDateRow.self) else { throw AccountPreferenceValidationError.invalidReceipt }
            let clock=row.value,ms=try gatewayMilliseconds(clock)
            guard ms>0 else { throw AccountPreferenceValidationError.invalidReceipt }
            let outcome:AccountPreferenceTerminalOutcome
            var committedSequence: UInt64?
            if command.firstSubmissionDeadlineMilliseconds<=UInt64(ms) { outcome = .rejected(.firstSubmissionExpired) }
            else if command.firstSubmissionDeadlineMilliseconds-UInt64(ms)>120_000 { outcome = .rejected(.invalidDeadline) }
            else if !(try await active(owner,sql:sql)) { outcome = .rejected(.permissionDenied) }
            else {
                let observed=try await revision(owner,kind:command.identity.kind,sql:sql)
                if observed != command.expectedRevision { outcome = .rejected(.revisionConflict(currentRevision:observed)) }
                else {
                    guard observed < UInt64(Int64.max) else { throw AccountPreferenceValidationError.invalidReceipt }
                    let targetRevision = observed + 1
                    let operation=try (command.identity.operation.rawOperationID).requireUUID()
                    switch command.value {
                    case .strangerMessage(let permission):
                        guard let policyMutation else {
                            throw ActorContractError.invalidConfiguration("stranger preference policy execution required")
                        }
                        committedSequence = try await applyStrangerPreference(command, permission: permission, revision: targetRevision, context: policyMutation, now: clock)
                        try await advance(owner,kind:command.identity.kind,sql:sql)
                    case .userAdd(let permission):
                        let store=PostgresDirectMessagingStore(database:transaction,identityReader:PostgresDirectRoomIdentityReader(database:database),projectionDelivery:delivery,wakePublisher:wakePublisher)
                        let applied = try await store.applyUserAddPermissionWithSequence(command:.init(actorUserID:command.identity.accountID,operationID:.init(uuid:operation),permission:permission),revision:targetRevision,transaction:transaction,now:clock)
                        guard case .updated = applied.outcome else { throw AccountPreferenceValidationError.invalidReceipt }
                        committedSequence = applied.syncSequence
                        try await advance(owner,kind:command.identity.kind,sql:sql)
                    case .readReceipt(let direct,let group):
                        committedSequence = try await PostgresReadReceiptStore(database:transaction,projectionDelivery:delivery,wakePublisher:wakePublisher).applyAccountReadReceiptPreferencesWithSequence(command:.init(actorUserID:command.identity.accountID,operationID:.init(uuid:operation),allowsDirectReadReceipts:direct,allowsGroupReadReceipts:group),transaction:transaction,now:clock).syncSequence
                    case .liveActivity(let online,let typing):
                        _ = try await PostgresLiveActivityStore(database:transaction).applyAccountLiveActivityPreferences(command:.init(actorUserID:command.identity.accountID,operationID:.init(uuid:operation),allowsOnlinePresence:online,allowsTypingIndicators:typing),transaction:transaction,now:clock)
                        try await advance(owner,kind:command.identity.kind,sql:sql)
                        guard let sequence=try await sql.raw("INSERT INTO im.user_sync_sequences(user_id,next_sequence) VALUES(\(bind:owner),1) ON CONFLICT(user_id) DO UPDATE SET next_sequence=im.user_sync_sequences.next_sequence+1 WHERE im.user_sync_sequences.next_sequence<\(bind:Int64.max) RETURNING next_sequence AS value").first(decoding:PreferenceIntegerRow.self), sequence.value > 0 else { throw AccountPreferenceValidationError.invalidReceipt }
                        var livePayload = IMPersonalLiveActivityPreferencesPayload()
                        livePayload.allowsOnlinePresence = online
                        livePayload.allowsTypingIndicators = typing
                        livePayload.revision = targetRevision
                        livePayload.updatedAtMs = ms
                        var wire = IMPersonalSyncPayload()
                        wire.liveActivityPreferences = livePayload
                        let payloadData = try wire.serializedDeterministicData()
                        try await sql.raw("INSERT INTO im.user_sync_log(user_id,user_sync_sequence,source_event_id,projection_kind,payload,created_at) VALUES(\(bind:owner),\(bind:sequence.value),\(bind:operation),'live_activity_preferences',\(bind:payloadData),\(bind:clock))").run()
                        committedSequence = UInt64(sequence.value)
                    }
                    guard try await revision(owner,kind:command.identity.kind,sql:sql)==targetRevision else { throw AccountPreferenceValidationError.invalidReceipt }
                    outcome = .applied(value:command.value,revision:targetRevision)
                }
            }
            let receipt=try await persist(command.identity,command.fingerprint,outcome,at:UInt64(ms),sql:sql)
            guard receipt.validates(command:command) else { throw AccountPreferenceValidationError.invalidReceipt }
            return (.receipt(receipt), committedSequence)
    }

    private func applyStrangerPreference(_ command: AccountPreferenceCommand,
        permission: StrangerMessagePermission, revision: UInt64, context: PolicyMutationContext, now: Date) async throws -> UInt64 {
        guard let sql = context.transaction as? any SQLDatabase,
              let owner = command.identity.accountID.uuidValue,
              let operation = UUID(uuidString: command.identity.operation.rawOperationID),
              revision > 0, Int64(exactly: revision) != nil,
              postgresTimestampCanEncode(now) else { throw AccountPreferenceValidationError.invalidReceipt }
        let requested = permission == .allow
        try await sql.raw("""
            INSERT INTO im.user_stranger_message_preferences (user_id, allows_stranger_messages, updated_at)
            VALUES (\(bind: owner), \(bind: requested), \(bind: now))
            ON CONFLICT (user_id) DO UPDATE SET allows_stranger_messages=EXCLUDED.allows_stranger_messages,
                updated_at=EXCLUDED.updated_at
            """).run()
        guard let version = try await sql.raw("""
            INSERT INTO im.user_direct_send_policy_versions AS version (user_id, revision, updated_at)
            VALUES (\(bind: owner), 2, \(bind: now))
            ON CONFLICT (user_id) DO UPDATE SET revision=version.revision+1, updated_at=EXCLUDED.updated_at
            WHERE version.revision<\(bind: Int64.max) RETURNING 1 AS value
            """).first(decoding: PreferenceIntegerRow.self), version.value == 1 else {
            throw AccountPreferenceValidationError.invalidReceipt
        }
        guard let sequence = try await sql.raw("""
            INSERT INTO im.user_sync_sequences (user_id, next_sequence) VALUES (\(bind: owner), 1)
            ON CONFLICT (user_id) DO UPDATE SET next_sequence=im.user_sync_sequences.next_sequence+1
            WHERE im.user_sync_sequences.next_sequence<\(bind: Int64.max) RETURNING next_sequence AS value
            """).first(decoding: PreferenceIntegerRow.self), sequence.value > 0 else { throw AccountPreferenceValidationError.invalidReceipt }
        var strangerPayload = IMPersonalStrangerMessagePermissionPayload()
        strangerPayload.allowsStrangerMessages = requested
        strangerPayload.revision = revision
        strangerPayload.updatedAtMs = try gatewayMilliseconds(now)
        var wire = IMPersonalSyncPayload()
        wire.strangerMessagePermission = strangerPayload
        let payloadData = try wire.serializedDeterministicData()
        try await sql.raw("""
            INSERT INTO im.user_sync_log (user_id,user_sync_sequence,source_event_id,projection_kind,payload,created_at)
            VALUES (\(bind: owner),\(bind: sequence.value),\(bind: operation),'stranger_message_permission',
                \(bind: payloadData),\(bind: now))
            """).run()
        return UInt64(sequence.value)
    }

    public func recover(_ request:AccountPreferenceRecoveryRequest,now:Date) async throws -> AccountPreferenceRecoveryResult {
        let result:AccountPreferenceRecoveryResult=try await withPostgresTransactionRetry(database:database) { transaction in
            guard let sql=transaction as? any SQLDatabase else { throw AccountPreferenceValidationError.invalidCommand }
            try await operationLock(request.identity,sql:sql)
            if let prior=try await original(request.identity,fingerprint:request.fingerprint,sql:sql) { return prior }
            guard request.action == .closeIfAbsent else { return .unresolved }
            let ms=try gatewayMilliseconds(now)
            guard ms>0 else { throw AccountPreferenceValidationError.invalidReceipt }
            return .receipt(try await persist(request.identity,request.fingerprint,.closed,at:UInt64(ms),sql:sql))
        }
        try await deliver(result,identity:request.identity)
        return result
    }
    fileprivate func deliver(_ result:AccountPreferenceRecoveryResult,identity:OperationIdentity,fallbackSequence:UInt64? = nil) async throws {
        guard case .receipt(let receipt)=result,case .applied=receipt.outcome else { return }
        let kind:String=switch identity.kind { case .strangerMessagePreference:"stranger_message_permission";case .userAddPreference:"user_add_permission";case .readReceiptPreference:"read_receipt_preferences";case .liveActivityPreference:"live_activity_preferences";default:throw AccountPreferenceValidationError.invalidReceipt }
        let liveSequence = try await delivery.deliverToCurrentShard(userID:identity.accountID,sourceEventID:.init(identity.operation.rawOperationID),projectionKinds:[kind])
        if !(delivery is PostgresUserShardProjectionDelivery), let watermark = liveSequence ?? fallbackSequence {
            await wakePublisher.notifyCommitted(userID: identity.accountID, highWatermark: watermark)
        }
    }
    private func stateLock(_ owner:UUID,kind:OperationKind,sql:any SQLDatabase) async throws {
        let key:String=switch kind {
        case .strangerMessagePreference:"stranger-message-preference:"+owner.uuidString.lowercased()
        case .userAddPreference:"user-add-preference:"+owner.uuidString.lowercased()
        case .readReceiptPreference:"read-receipt-preference:"+owner.uuidString
        case .liveActivityPreference:"live-activity-preference:"+owner.uuidString
        default:throw AccountPreferenceValidationError.invalidCommand
        }
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind:key),0))").run()
    }
    private func operationLock(_ identity:OperationIdentity,sql:any SQLDatabase) async throws {
        guard identity.accountID.uuidValue != nil,UUID(uuidString:identity.operation.rawOperationID) != nil else { throw AccountPreferenceValidationError.invalidCommand }
        let key="account-preference:"+identity.kind.rawValue+":"+identity.accountID.rawValue+":"+identity.operation.rawOperationID
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind:key),0))").run()
    }
    private func active(_ owner:UUID,sql:any SQLDatabase) async throws -> Bool { try await sql.raw("SELECT EXISTS(SELECT 1 FROM im.public_user_profiles AS profile WHERE profile.user_id=\(bind:owner) AND profile.state='active' AND NOT EXISTS(SELECT 1 FROM im.account_disables AS disabled WHERE disabled.user_id=profile.user_id)) AS value").first(decoding:PreferenceBooleanRow.self)?.value ?? false }
    private func revision(_ owner:UUID,kind:OperationKind,sql:any SQLDatabase) async throws -> UInt64 {
        let value:Int64
        if kind == .readReceiptPreference { value=try await sql.raw("SELECT preference_revision AS value FROM im.user_read_receipt_preferences WHERE user_id=\(bind:owner)").first(decoding:PreferenceIntegerRow.self)?.value ?? 0 }
        else { value=try await sql.raw("SELECT revision AS value FROM im.account_preference_revisions WHERE user_id=\(bind:owner) AND kind=\(bind:kind.rawValue)").first(decoding:PreferenceIntegerRow.self)?.value ?? 0 }
        guard value>=0 else { throw AccountPreferenceValidationError.invalidSnapshot };return UInt64(value)
    }
    private func readValue(_ owner:UUID,kind:OperationKind,sql:any SQLDatabase) async throws -> AccountPreferenceValue {
        switch kind {
        case .strangerMessagePreference:return .strangerMessage((try await sql.raw("SELECT allows_stranger_messages AS value FROM im.user_stranger_message_preferences WHERE user_id=\(bind:owner)").first(decoding:PreferenceBooleanRow.self)?.value ?? true) ? .allow:.deny)
        case .userAddPreference:return .userAdd((try await sql.raw("SELECT allows_being_added AS value FROM im.user_add_preferences WHERE user_id=\(bind:owner)").first(decoding:PreferenceBooleanRow.self)?.value ?? true) ? .allow:.deny)
        case .readReceiptPreference:
            let row=try await sql.raw("SELECT allows_direct_read_receipts AS first,allows_group_read_receipts AS second FROM im.user_read_receipt_preferences WHERE user_id=\(bind:owner)").first(decoding:PreferencePairRow.self)
            return .readReceipt(allowsDirectReadReceipts:row?.first ?? true,allowsGroupReadReceipts:row?.second ?? true)
        case .liveActivityPreference:
            let row=try await sql.raw("SELECT allows_online_presence AS first,allows_typing_indicators AS second FROM im.user_live_activity_preferences WHERE user_id=\(bind:owner)").first(decoding:PreferencePairRow.self)
            return .liveActivity(allowsOnlinePresence:row?.first ?? true,allowsTypingIndicators:row?.second ?? true)
        default:throw AccountPreferenceValidationError.invalidSnapshot
        }
    }
    private func advance(_ owner:UUID,kind:OperationKind,sql:any SQLDatabase) async throws { try await sql.raw("INSERT INTO im.account_preference_revisions(user_id,kind,revision) VALUES(\(bind:owner),\(bind:kind.rawValue),1) ON CONFLICT(user_id,kind) DO UPDATE SET revision=im.account_preference_revisions.revision+1").run() }
    private func original(_ identity:OperationIdentity,fingerprint:OperationFingerprint,sql:any SQLDatabase) async throws -> AccountPreferenceRecoveryResult? {
        guard let payload = try await PostgresOperationLedger.loadAccountReceiptJSON(domain: .accountPreference, actorUserID: try identity.accountID.requireUUID(), operationID: try (identity.operation.rawOperationID).requireUUID(), kind: identity.kind.rawValue, sql: sql) else { return nil }
        let receipt=try decodePersistenceJSON(AccountPreferenceReceipt.self, from: payload)
        guard receipt.identity==identity,receipt.fingerprint==fingerprint else { return .fingerprintConflict };return .receipt(receipt)
    }
    private func persist(_ identity:OperationIdentity,_ fingerprint:OperationFingerprint,_ outcome:AccountPreferenceTerminalOutcome,at:UInt64,sql:any SQLDatabase) async throws -> AccountPreferenceReceipt {
        let receipt=try AccountPreferenceReceipt(identity:identity,fingerprint:fingerprint,outcome:outcome,resolvedAtMilliseconds:at)
        let json=try encodePersistenceJSON(receipt)
        try await PostgresOperationLedger.insertAccountReceipt(domain: .accountPreference, actorUserID: try identity.accountID.requireUUID(), operationID: try (identity.operation.rawOperationID).requireUUID(), kind: identity.kind.rawValue, payloadJSON: json, sql: sql);return receipt
    }
}
private struct PreferenceDateRow:Decodable { let value:Date }
private struct PreferenceIntegerRow:Decodable { let value:Int64 }
private struct PreferenceBooleanRow:Decodable { let value:Bool }
private struct PreferencePairRow:Decodable { let first:Bool;let second:Bool }
private struct PreferenceReceiptRow:Decodable { let payload:String }
