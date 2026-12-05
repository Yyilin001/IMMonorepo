import Foundation
import GRDB
import IMCore

public struct InvitationConfirmationWindow:Sendable {
    public let intent:GroupInvitationOperationIntent
    public let deadline:ContinuousClock.Instant
    let activationID:UUID
}

/// Account-owned preparation; an unlocked bearer is needed only to admit/submit,
/// never to query or close the original immutable identity.
public actor InvitationOperationService {
    private let accountID:UserID
    private let activationID:UUID
    private let store:GRDBLocalSyncStore
    private let client:any InvitationOperationClient
    private let secrets:any InvitationSecretStoring
    private var confirmations:[String:ContinuousClock.Instant]=[:]
    private var roundEnds:[String:ContinuousClock.Instant]=[:]
    private var preparing=false
    public init(accountID:UserID,activationID:UUID,store:GRDBLocalSyncStore,client:any InvitationOperationClient,secrets:any InvitationSecretStoring) {
        self.accountID=accountID;self.activationID=activationID;self.store=store;self.client=client;self.secrets=secrets
    }
    public func baseline(roomID:RoomID) async throws -> GroupInvitationOperationBaseline {
        let client=self.client
        return try await HTTPRequestDeadline.run(until:.now.advanced(by:.seconds(15)),service:"accountAPI") {try await client.baseline(roomID:roomID)}
    }
    public func confirmation(roomID:RoomID,action:GroupInvitationOperationAction,operationID:UUID=UUID()) throws -> InvitationConfirmationWindow {
        let reference:OperationReference
        switch action.kind {
        case .groupInvite:reference = .groupInvite(.init(uuid:operationID))
        case .groupJoinRequest:reference = .groupJoinRequest(.init(uuid:operationID))
        case .groupJoinDecision:reference = .groupJoinDecision(.init(uuid:operationID))
        default:throw OperationWorkError.invalidRecord
        }
        let milliseconds=(Date().timeIntervalSince1970*1000).rounded(.towardZero)
        guard milliseconds>=0,milliseconds<Double(Int64.max)-120_000,let timestamp=UInt64(exactly:milliseconds) else {throw OperationWorkError.invalidRecord}
        let identity=try OperationIdentity(accountID:accountID,scope:.room(roomID),operation:reference)
        return .init(intent:try .init(identity:identity,action:action,confirmedUntilMilliseconds:timestamp+ClientSubmissionWindow.confirmationMilliseconds),deadline:.now.advanced(by:.seconds(ClientSubmissionWindow.confirmationSeconds)),activationID:activationID)
    }
    @discardableResult public func enqueue(_ confirmation:InvitationConfirmationWindow,authorization:GroupInvitationSecretAuthorization?=nil) async throws -> UUID {
        try Task.checkCancellation()
        guard confirmation.activationID==activationID,confirmation.intent.identity.accountID==accountID,confirmation.deadline > .now else {throw InvitationPreparationError.confirmationRequired}
        let reference:UUID?
        if case .submit = confirmation.intent.action {
            guard let authorization,authorization.validates(intent:confirmation.intent) else {throw GroupInvitationOperationValidationError.invalidSecretBinding}
            reference=UUID();try secrets.save(authorization,reference:reference!,accountID:accountID)
        } else {guard authorization==nil else {throw GroupInvitationOperationValidationError.invalidSecretBinding};reference=nil}
        let key=confirmation.intent.identity.storageKey
        confirmations[key]=confirmation.deadline
        let id:UUID
        do {id=try await store.enqueueInvitation(confirmation.intent,activationID:activationID,secretReference:reference)}
        catch {confirmations.removeValue(forKey:key);if let reference {try? secrets.remove(reference:reference,accountID:accountID)};throw error}
        // Idempotent reuse owns the original reference. Never leak a newly saved
        // bearer, and never delete the durable reference on a later DB read error.
        if let reference,let pending=try? await store.invitationPending(id:id),pending.secretReference != reference {try? secrets.remove(reference:reference,accountID:accountID)}
        return id
    }
    public func updates(roomID:RoomID) -> AsyncThrowingStream<[InvitationPending],any Error> {store.invitationUpdates(roomID:roomID)}
    public func discard(id:UUID) async throws {try await store.discardInvitationDraft(id:id,accountID:accountID);try await releaseSecrets()}
    public func resume(id:UUID) async throws {
        let pending=try await store.invitationPending(id:id)
        guard pending.intent.identity.accountID==accountID,let work=pending.work else {throw InvitationPreparationError.confirmationRequired}
        try await store.retryOperationWorkByUser(id:work.id,now:Date())
    }
    public func closeOriginal(id:UUID) async throws {
        let pending=try await store.invitationPending(id:id)
        guard pending.intent.identity.accountID==accountID else {throw OperationWorkError.accountMismatch}
        let workID=try await store.trackInvitationRecovery(id:id)
        if let work=try await store.invitationPending(id:id).work,work.scheduling == .needsAttention {try await store.retryOperationWorkByUser(id:workID,now:Date())}
    }
    public func reconfirm(id:UUID,confirmation:InvitationConfirmationWindow) async throws -> UUID {
        let pending=try await store.invitationPending(id:id)
        guard pending.intent.identity.accountID==accountID,confirmation.activationID==activationID,confirmation.deadline > .now else {throw InvitationPreparationError.confirmationRequired}
        let key=confirmation.intent.identity.storageKey;confirmations[key]=confirmation.deadline
        do {return try await store.replaceInvitationDraft(id:id,intent:confirmation.intent,activationID:activationID,now:Date())}
        catch {confirmations.removeValue(forKey:key);throw error}
    }
    public func runPreparation() async throws {
        try await releaseSecrets()
        let schedule=await store.roomDraftPreparationSchedule(.invitation)
        try await CommandRetryScheduler(schedule:schedule,flush:{_ = try await self.prepareNext()}).run()
    }
    private func authorization(_ pending:InvitationPending) throws -> GroupInvitationSecretAuthorization? {
        guard case .submit = pending.intent.action else {return nil}
        guard let reference=pending.secretReference else {throw InvitationSecretStoreError.missing}
        let value=try secrets.load(reference:reference,accountID:accountID)
        guard value.validates(intent:pending.intent) else {throw GroupInvitationOperationValidationError.invalidSecretBinding};return value
    }
    @discardableResult public func prepareNext() async throws -> Bool {
        guard !preparing else {return false};preparing=true;defer {preparing=false}
        guard let pending=try await store.beginInvitationPreparation() else {return false}
        let key=pending.intent.identity.storageKey
        guard pending.intent.identity.accountID==accountID else {throw OperationWorkError.accountMismatch}
        guard pending.confirmationActivationID==activationID,let end=confirmations[key],end > .now else {
            try await store.pauseRoomDraftPreparation(.invitation, id:pending.id,code:"CONFIRMATION_REQUIRED");return true
        }
        let round=roundEnds[key] ?? min(end,.now.advanced(by:.seconds(60)));roundEnds[key]=round
        do {
            guard round > .now else {throw InvitationPreparationError.confirmationRequired}
            let request=try GroupInvitationAdmissionRequest(intent:pending.intent,secretAuthorization:authorization(pending)),client=self.client
            let result=try await NetworkWorkScope.$context.withValue(.init(service:"accountAPI",priority:.recovery,isRetry:pending.preparationAttempts>1)) {
                try await HTTPRequestDeadline.run(until:min(round,.now.advanced(by:.seconds(15))),service:"accountAPI") {try await client.admit(request)}
            }
            try Task.checkCancellation()
            switch result {
            case .admitted(let admission):
                guard round > .now else {throw InvitationPreparationError.confirmationRequired}
                _ = try await store.freezeInvitation(id:pending.id,admission:admission)
            case .terminal(let receipt):
                guard receipt.validates(intent:pending.intent) else {throw GroupInvitationOperationValidationError.invalidReceipt}
                // The dispatcher performs a real original-identity query under its
                // durable reconciliation claim before installing the proof.
                _ = try await store.trackInvitationRecovery(id:pending.id)
            case .currentUnavailable,.fingerprintConflict:try await store.pauseRoomDraftPreparation(.invitation, id:pending.id,code:"ADMISSION_CONFIRMATION_REQUIRED")
            }
            if case .admitted = result {} else {confirmations.removeValue(forKey:key)}
            roundEnds.removeValue(forKey:key);return true
        } catch is CancellationError {throw CancellationError()}
        catch {
            let now=Date(),floor=(error as? HTTPFailure)?.retryAfter ?? now
            let retry=max(now.addingTimeInterval(min(8,pow(2,Double(pending.preparationAttempts)))),floor)
            let paused=round <= .now || pending.preparationAttempts>=5 || retry.timeIntervalSince1970*1000>=Double(pending.intent.confirmedUntilMilliseconds) || error is InvitationSecretStoreError || error is InvitationPreparationError || error is DatabaseError
            try await store.pauseRoomDraftPreparation(.invitation, id:pending.id,until:retry,code:"ADMISSION_CONFIRMATION_REQUIRED",paused:paused)
            if error is DatabaseError {throw error};return false
        }
    }
    public func execute(_ claim:OperationWorkClaim) async throws {
        guard claim.work.identity.accountID==accountID,[.groupInvite,.groupJoinRequest,.groupJoinDecision].contains(claim.work.identity.kind) else {throw OperationWorkError.accountMismatch}
        let pending=try await store.invitationPending(workID:claim.work.id)
        let wallOpen=Date().timeIntervalSince1970*1000<Double(pending.command?.admission.expiresAtMilliseconds ?? pending.intent.confirmedUntilMilliseconds)
        let open=wallOpen && (confirmations[pending.intent.identity.storageKey].map {$0 > .now} ?? true)
        do {
            let result:GroupInvitationOperationRecoveryResult
            if claim.action == .submit,open,let command=pending.command {
                let submission=try GroupInvitationSubmission(command:command,secretAuthorization:authorization(pending)),client=self.client
                result=try await HTTPRequestDeadline.run(until:min(confirmations[pending.intent.identity.storageKey] ?? .now.advanced(by:.seconds(15)),.now.advanced(by:.seconds(15))),service:"accountAPI",certainty:.outcomeUnknown) {try await client.submit(submission)}
            } else {
                // No frozen command means the user requested only recovery/close,
                // or admission already exposed an original terminal receipt.
                // Existing proof wins over close without acquiring new authority.
                result=try await client.recover(pending.intent,action:pending.command == nil || !open ? .closeIfAbsent:.query)
            }
            switch result {
            case .receipt(let receipt):try await store.completeInvitation(receipt,intent:pending.intent);confirmations.removeValue(forKey:pending.intent.identity.storageKey);try await releaseSecrets()
            case .fingerprintConflict:try await store.deferOperationWork(claim,until:Date(),code:"INVITATION_FINGERPRINT_CONFLICT",scheduling:.needsAttention)
            case .unresolved:try await store.deferOperationWork(claim,until:Date().addingTimeInterval(NetworkWorkPolicy.acceptedResultPollDelay(attempt:claim.work.reconciliationRoundAttempts)),code:"INVITATION_UNRESOLVED",nextAction:open && pending.command != nil ? .submit:.reconcile)
            case .deferred(let hint):
                try await store.deferCommandRecovery(claim, code: "INVITATION_CONFIRMATION_REQUIRED", hint: hint)
            }
        } catch is CancellationError {try await store.deferOperationWork(claim,until:Date(),code:"INVITATION_INTERRUPTED");throw CancellationError()}
        catch {
            try await store.deferCommandRecovery(claim, code: "INVITATION_CONFIRMATION_REQUIRED",
                retryNotBefore: (error as? HTTPFailure)?.retryAfter,
                needsAttention: error is DatabaseError || error is OperationWorkError || error is InvitationSecretStoreError)
            if error is DatabaseError {throw error}
        }
    }
    public func releaseProtectedSecrets() async throws {try await releaseSecrets()}
    private func releaseSecrets() async throws {
        while true {
            try Task.checkCancellation()
            let values=try await store.invitationSecretsForRelease()
            var released=0
            for pending in values {
                try Task.checkCancellation()
                guard pending.intent.identity.accountID==accountID,let reference=pending.secretReference else {continue}
                do {try secrets.remove(reference:reference,accountID:accountID);try await store.markInvitationSecretReleased(id:pending.id);released+=1}
                catch is InvitationSecretStoreError {continue}
            }
            if values.count<100 || released==0 {return}
        }
    }
}
