import Foundation
import GRDB
import IMCore

/// Persists the original opening request before any network work is admitted.
public actor DirectRoomOperationService {
    let accountID:UserID
    let store:GRDBLocalSyncStore
    private let client:any DirectRoomOperationClient
    private var deadlines:[UUID:ContinuousClock.Instant]=[:]

    public init(accountID:UserID,store:GRDBLocalSyncStore,client:any DirectRoomOperationClient) {
        self.accountID=accountID;self.store=store;self.client=client
    }
    public func enqueue(publicIdentity:PublicIdentity) async throws -> UUID {
        try Task.checkCancellation()
        let monotonicDeadline=ContinuousClock.now.advanced(by:.seconds(600))
        let now=Date(),milliseconds=(now.timeIntervalSince1970*1000).rounded(.towardZero)
        guard milliseconds.isFinite,milliseconds>0,milliseconds<Double(Int64.max)-600_000,
              let time=UInt64(exactly:milliseconds) else { throw DirectRoomOperationValidationError.invalidCommand }
        let command=try DirectRoomOperationCommand(actorUserID:accountID,operationID:.init(UUID().uuidString),targetUserID:publicIdentity.userID,firstSubmissionDeadlineMilliseconds:time+ClientSubmissionWindow.milliseconds(maximum:600_000))
        let id=try await store.enqueueDirectRoomOperation(command,publicIdentity:publicIdentity,now:now)
        let original=try await store.directRoomCommand(workID:id)
        if original.operationID==command.operationID { deadlines[id]=monotonicDeadline }
        return id
    }
    public func updates() -> AsyncThrowingStream<[DirectRoomPending],any Error> { store.directRoomUpdates() }
    public func resume(id:UUID) async throws {
        try Task.checkCancellation()
        let command=try await store.directRoomCommand(workID:id)
        guard command.actorUserID==accountID else { throw OperationWorkError.accountMismatch }
        try await store.retryOperationWorkByUser(id:id,now:Date())
    }
    public func resumeIfNeeded(id:UUID) async throws {
        try Task.checkCancellation()
        guard let work=try await store.operationWork(id:id),work.identity.accountID==accountID,work.identity.kind == .directRoom else { throw OperationWorkError.accountMismatch }
        if work.scheduling == .needsAttention { try await store.retryOperationWorkByUser(id:id,now:Date()) }
    }
    public func receipt(id:UUID) async throws -> DirectRoomOperationReceipt? {
        try await store.directRoomReceipt(workID:id,accountID:accountID)
    }
    public func execute(_ claim:OperationWorkClaim) async throws {
        guard claim.work.identity.accountID==accountID,claim.work.identity.kind == .directRoom else { throw OperationWorkError.accountMismatch }
        let command=try await store.directRoomCommand(workID:claim.work.id)
        guard try command.identity==claim.work.identity,try command.fingerprint==claim.work.fingerprint else { throw OperationWorkError.identityConflict }
        let remaining=max(0,Double(command.firstSubmissionDeadlineMilliseconds)/1000-Date().timeIntervalSince1970)
        let wallDeadline=ContinuousClock.now.advanced(by:.seconds(min(remaining,600)))
        // Either clock may shorten the original window; neither may extend it.
        let deadline=min(deadlines[claim.work.id] ?? wallDeadline,wallDeadline)
        deadlines[claim.work.id]=deadline
        do {
            try Task.checkCancellation()
            let result:DirectRoomOperationResult
            if claim.action == .submit,claim.work.execution != .processing,deadline > .now {
                let client=self.client
                result=try await HTTPRequestDeadline.run(until:min(deadline,.now.advanced(by:.seconds(15))),service:"accountAPI") { try await client.submit(command) }
            } else {
                result=try await client.recover(command,action:deadline <= .now ? .closeIfAbsent:.query)
            }
            try Task.checkCancellation()
            switch result {
            case .receipt(let receipt):
                guard receipt.validates(command:command) else { throw DirectRoomOperationValidationError.invalidReceipt }
                try await store.completeDirectRoom(receipt,workID:claim.work.id)
                deadlines.removeValue(forKey:claim.work.id)
            case .processing(let proof):
                guard proof.validates(command:command) else { throw DirectRoomOperationValidationError.invalidProof }
                try await store.deferOperationWork(claim,until:Date().addingTimeInterval(NetworkWorkPolicy.acceptedResultPollDelay(attempt:claim.work.reconciliationRoundAttempts)),code:"DIRECT_ROOM_PROCESSING",processing:true,nextAction:.reconcile)
            case .unresolved:
                try await store.deferOperationWork(claim,until:Date().addingTimeInterval(NetworkWorkPolicy.acceptedResultPollDelay(attempt:claim.work.reconciliationRoundAttempts)),code:"DIRECT_ROOM_UNRESOLVED",nextAction:deadline > .now && claim.work.execution != .processing ? .submit:.reconcile)
            case .fingerprintConflict:
                try await store.deferOperationWork(claim,until:Date(),code:"DIRECT_ROOM_IDENTITY_CONFLICT",scheduling:.needsAttention)
            case .deferred(let hint):
                try await store.deferCommandRecovery(claim, code: "DIRECT_ROOM_CONFIRMATION_REQUIRED", hint: hint)
            }
        } catch is CancellationError {
            try await store.deferOperationWork(claim,until:Date(),code:"DIRECT_ROOM_INTERRUPTED")
            throw CancellationError()
        } catch {
            try await store.deferCommandRecovery(claim, code: "DIRECT_ROOM_CONFIRMATION_REQUIRED",
                retryNotBefore: (error as? HTTPFailure)?.retryAfter,
                needsAttention: error is OperationWorkError || error is DirectRoomOperationValidationError || error is DecodingError || error is DatabaseError)
            if error is DatabaseError { throw error }
        }
    }
}
