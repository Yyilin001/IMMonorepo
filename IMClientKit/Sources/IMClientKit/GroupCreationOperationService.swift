import Foundation
import GRDB
import IMCore

/// Every dispatcher claim advances at most one bounded page or one recovery call.
public actor GroupCreationOperationService {
    private let accountID:UserID
    private let store:GRDBLocalSyncStore
    private let client:any GroupCreationOperationClient
    public init(accountID:UserID,store:GRDBLocalSyncStore,client:any GroupCreationOperationClient) {
        self.accountID=accountID;self.store=store;self.client=client
    }
    public func enqueue(title:String,members:[UserID]) async throws -> UUID {
        try Task.checkCancellation()
        let now=Date(),canonical=try GroupCreationAudience.canonical(members,actorUserID:accountID)
        guard let capacity=GroupCapacityPolicy().capacityClass(forInitialMemberCount:canonical.count+1) else { throw GroupCreationValidationError.invalidIntent }
        let milliseconds=(now.timeIntervalSince1970*1000).rounded(.towardZero)
        guard milliseconds.isFinite,milliseconds>0,milliseconds<Double(Int64.max)-600_000,let time=UInt64(exactly:milliseconds) else { throw GroupCreationValidationError.invalidIntent }
        let intent=try GroupCreationIntent(identity:.init(accountID:accountID,scope:.account(accountID),operation:.groupRoom(.init(uuid:UUID()))),title:title,capacityClass:capacity,initialMemberCount:canonical.count,audienceDigest:GroupCreationAudience.digest(canonical),firstSubmissionDeadlineMilliseconds:time+ClientSubmissionWindow.milliseconds(maximum:600_000))
        return try await store.enqueueGroupCreationOperation(intent,members:canonical,now:now)
    }
    public func updates() -> AsyncThrowingStream<Void,any Error> { store.groupCreationUpdates() }
    public func latest() async throws -> GroupCreationPending? { try await store.latestGroupCreation() }
    public func pending(id:UUID) async throws -> GroupCreationPending { try await store.groupCreationPending(id:id) }
    public func requestCancellation(id:UUID) async throws {
        try Task.checkCancellation()
        try await store.requestGroupCreationCancellation(id:id,accountID:accountID)
        let pending=try await store.groupCreationPending(id:id)
        if pending.work.scheduling == .needsAttention { try await store.retryOperationWorkByUser(id:id,now:Date()) }
    }
    public func resume(id:UUID) async throws {
        try Task.checkCancellation()
        let pending=try await store.groupCreationPending(id:id)
        guard pending.intent.identity.accountID==accountID else { throw OperationWorkError.accountMismatch }
        try await store.retryOperationWorkByUser(id:id,now:Date())
    }
    public func execute(_ claim:OperationWorkClaim) async throws {
        guard claim.work.identity.accountID==accountID,claim.work.identity.kind == .groupRoom else { throw OperationWorkError.accountMismatch }
        let pending=try await store.groupCreationPending(id:claim.work.id)
        guard pending.work.identity==claim.work.identity,pending.work.fingerprint==claim.work.fingerprint else { throw OperationWorkError.identityConflict }
        let intent=pending.intent
        do {
            let open=Date().timeIntervalSince1970*1000<Double(intent.firstSubmissionDeadlineMilliseconds)
            let result:GroupCreationOperationResult
            if pending.cancellationRequested || !open {
                result=try await client.recover(intent,action:.closeIfAbsent)
            } else if claim.action == .reconcile || pending.progress?.phase == .finalizing {
                result=try await client.recover(intent,action:.query)
            } else if let progress=pending.progress {
                if progress.acceptedMemberCount<intent.initialMemberCount {
                    let end=min(intent.initialMemberCount,progress.acceptedMemberCount+GroupCreationAudience.maximumPageMembers)
                    result=try await client.append(.init(intent:intent,offset:progress.acceptedMemberCount,memberUserIDs:Array(pending.members[progress.acceptedMemberCount..<end])))
                } else { result=try await client.finalize(intent) }
            } else { result=try await client.begin(intent) }
            try Task.checkCancellation()
            switch result {
            case .receipt(let receipt):
                if case .created(let room,_,_,_)=receipt.outcome,let progress=pending.progress,progress.roomID != room { throw GroupCreationValidationError.invalidReceipt }
                try await store.completeGroupCreation(receipt,intent:intent)
            case .progress(let progress):
                try await store.saveGroupCreationProgress(progress,claim:claim,nextAction:pending.cancellationRequested || !open || progress.phase == .finalizing ? .reconcile:.submit)
            case .unresolved:
                try await store.deferOperationWork(claim,until:Date().addingTimeInterval(1),code:"GROUP_CREATION_UNRESOLVED",nextAction:open && !pending.cancellationRequested ? .submit:.reconcile)
            case .fingerprintConflict:
                try await store.deferOperationWork(claim,until:Date(),code:"GROUP_CREATION_FINGERPRINT_CONFLICT",scheduling:.needsAttention)
            case .deferred(let hint):
                try await store.deferCommandRecovery(claim, code: "GROUP_CREATION_CONFIRMATION_REQUIRED", hint: hint)
            }
        } catch is CancellationError {
            try await store.deferOperationWork(claim,until:Date(),code:"GROUP_CREATION_INTERRUPTED")
            throw CancellationError()
        } catch {
            try await store.deferCommandRecovery(claim, code: "GROUP_CREATION_CONFIRMATION_REQUIRED",
                retryNotBefore: (error as? HTTPFailure)?.retryAfter,
                needsAttention: error is DatabaseError || error is OperationWorkError || error is GroupCreationValidationError)
            if error is DatabaseError { throw error }
        }
    }
}
