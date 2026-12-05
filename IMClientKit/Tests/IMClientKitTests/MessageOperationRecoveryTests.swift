import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("Message outcome recovery without replacing the original intent", .serialized)
struct MessageOperationRecoveryTests {
    @Test("expired unresolved sends retain the original identity until acceptance is found")
    func unresolvedThenAccepted() async throws {
        let f=try SendWorkFixture();defer { f.remove() }
        let intent=try f.intent("never duplicate"),created=Date().addingTimeInterval(-90_000)
        try await f.store.freezeMetadataSendIntent(intent,now:created)
        try await f.store.handOffSendIntent(intent.id,now:created)
        let remote=RecoveryMessageClient(),service=MessageSendOperationService(accountID:f.account,store:f.store,client:remote)
        let work=try await f.head()
        guard case .claimed(let submitted)=try await f.store.claimOperationWork(id:work.id,ownerID:UUID(),action:.submit,now:created.addingTimeInterval(1)) else { throw OperationWorkError.invalidTransition }
        try await service.execute(submitted)
        await #expect(throws:ResourceJournalError.conflict) { try await f.store.replaceProvenUnsentSendIntent(intent.id) }
        try await service.resumeConfirmation(intentID:intent.id)
        let original=try await f.store.messageSendCommand(workID:work.id)
        try await service.execute(f.claim(try #require(await f.store.operationWork(id:work.id))))
        #expect(try await f.store.operationWork(id:work.id)?.execution == .awaitingConfirmation)
        #expect(try await f.store.operationWork(id:work.id)?.scheduling == .needsAttention)
        // Expired, unresolved sends require another explicit confirmation.
        // Neither an automatic resubmit nor a new identity proves absence.
        try await service.resumeConfirmation(intentID:intent.id)
        try await service.execute(f.claim(try #require(await f.store.operationWork(id:work.id))))
        #expect(try await f.store.operationWork(id:work.id)?.execution == .committed)
        #expect(await remote.recoveries == 2)
        #expect(try await f.store.messageSendCommand(workID:work.id) == original)
        await #expect(throws:ResourceJournalError.conflict) { try await f.store.replaceProvenUnsentSendIntent(intent.id) }
        try await f.store.close()
    }
    @Test("unknown send blocks its room key without blocking a different room")
    func unknownRoomHead() async throws {
        let f=try SendWorkFixture();defer { f.remove() }
        let first=try f.intent("unknown"),second=try f.intent("successor")
        for intent in [first,second] { try await f.store.freezeMetadataSendIntent(intent);try await f.store.handOffSendIntent(intent.id) }
        let work=try await f.head()
        try await MessageSendOperationService(accountID:f.account,store:f.store,client:f.remote).execute(f.claim(work))
        let independent=try SendIntent(id:UUID(),roomID:.init(uuid:UUID()),clientMessageID:.init(uuid:UUID()),text:"other room",attachmentJobIDs:[])
        try await f.store.freezeMetadataSendIntent(independent);try await f.store.handOffSendIntent(independent.id)
        let due=try await f.store.dueOperationWork(now:.distantFuture,kinds:[.sendMessage])
        #expect(due.contains { $0.intentID==first.id })
        #expect(!due.contains { $0.intentID==second.id })
        #expect(due.contains { $0.intentID==independent.id })
        try await f.store.close()
    }
}
private actor RecoveryMessageClient:MessageSendOperationClient {
    var command:MessageSendOperationCommand?
    var recoveries = 0
    func submit(_ command:MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult {
        self.command=command;throw URLError(.networkConnectionLost)
    }
    func recover(_ request:MessageSendOperationRecoveryRequest) async throws -> MessageSendOperationRecoveryResult {
        recoveries += 1
        if recoveries==1 { return .unresolved }
        guard let command else { return .unresolved }
        return .receipt(try .init(identity:command.identity,fingerprint:command.fingerprint,outcome:.accepted(.init(messageID:.init(uuid:UUID()),roomSequence:1)),resolvedAtMilliseconds:UInt64(Date().timeIntervalSince1970*1_000)))
    }
}
