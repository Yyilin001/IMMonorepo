import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("durable message moderation")
struct MessageModerationWorkTests {
    @Test("lost submit response recovers original proof after restart without another submission")
    func lostResponseRecoversOriginal() async throws {
        let fixture=try ModerationFixture();defer { fixture.remove() }
        let store=try fixture.open(),remote=ModerationRemote()
        let service=MessageModerationOperationService(accountID:fixture.account,activationID:UUID(),store:store,client:remote)
        let id=try await service.enqueue(baseline:fixture.baseline,reason:.init("policy_violation"))
        try await service.execute(fixture.claim(store,id:id)) // Admission only.
        let original=try await store.messageModerationPending(id:id)
        #expect(original.admission != nil)
        try await service.execute(fixture.claim(store,id:id)) // Server commits; response is lost.
        #expect(try await store.messageModerationPending(id:id).work.execution == .awaitingConfirmation)
        try await store.close()
        let restarted=try fixture.open()
        let recovery=MessageModerationOperationService(accountID:fixture.account,activationID:UUID(),store:restarted,client:remote)
        try await recovery.execute(fixture.claim(restarted,id:id))
        let result=try await restarted.messageModerationPending(id:id)
        #expect(result.work.execution == .committed)
        #expect(result.intent==original.intent)
        #expect(result.admission==original.admission)
        #expect(await remote.submissions()==1)
        try await restarted.close()
    }

    @Test("restart before admission closes the original confirmation without acquiring new authority")
    func unfrozenRestartDoesNotReadmit() async throws {
        let fixture=try ModerationFixture();defer { fixture.remove() }
        let store=try fixture.open(),remote=ModerationRemote()
        let original=MessageModerationOperationService(accountID:fixture.account,activationID:UUID(),store:store,client:remote)
        let id=try await original.enqueue(baseline:fixture.baseline,reason:.init("policy_violation"))
        try await store.close()
        let restarted=try fixture.open()
        let service=MessageModerationOperationService(accountID:fixture.account,activationID:UUID(),store:restarted,client:remote)
        try await service.execute(fixture.claim(restarted,id:id))
        #expect(try await restarted.messageModerationPending(id:id).work.execution == .closed)
        #expect(await remote.admissions()==0)
        #expect(await remote.submissions()==0)
        try await restarted.close()
    }

    @Test("a second confirmation cannot replace an unknown operation for the same message")
    func unknownCannotBeReplaced() async throws {
        let fixture=try ModerationFixture();defer { fixture.remove() }
        let store=try fixture.open(),remote=ModerationRemote()
        let service=MessageModerationOperationService(accountID:fixture.account,activationID:UUID(),store:store,client:remote)
        let id=try await service.enqueue(baseline:fixture.baseline,reason:.init("policy_violation"))
        let before=try await store.messageModerationPending(id:id)
        await #expect(throws:OperationWorkError.invalidTransition) {
            try await service.enqueue(baseline:fixture.baseline,reason:.init("another_reason"))
        }
        #expect(try await store.messageModerationPending(id:id)==before)
        try await store.close()
    }
}

private struct ModerationFixture {
    let account=UserID(uuid:UUID())
    let url=FileManager.default.temporaryDirectory.appending(path:"moderation-\(UUID().uuidString).sqlite")
    let binding=LocalInstallationBinding(value:UUID())
    let baseline:MessageModerationBaseline
    init() throws { baseline=try .init(roomID:.init(uuid:UUID()),messageID:.init(uuid:UUID()),messageRevision:1,membershipRevision:5,isRedacted:false) }
    func open() throws -> GRDBLocalSyncStore { try .init(databaseURL:url,installationBinding:binding,userID:account) }
    func remove() { for suffix in ["","-wal","-shm"] { try? FileManager.default.removeItem(atPath:url.path+suffix) } }
    func claim(_ store:GRDBLocalSyncStore,id:UUID) async throws -> OperationWorkClaim {
        let work=try #require(await store.operationWork(id:id))
        guard case .claimed(let claim)=try await store.claimOperationWork(id:id,ownerID:binding.value,action:work.nextAction,now:max(Date(),work.nextActionAt)) else { throw OperationWorkError.invalidTransition }
        return claim
    }
}
private actor ModerationRemote:MessageModerationOperationClient {
    private var admissionCount=0,submitCount=0
    private var committed:MessageModerationReceipt?
    func baseline(roomID:RoomID,messageID:MessageID) throws -> MessageModerationBaseline { throw OperationWorkError.invalidTransition }
    func admit(_ intent:MessageModerationIntent) throws -> MessageModerationAdmissionResult {
        admissionCount+=1
        return .admitted(try .init(id:.init(uuid:UUID()),identity:intent.identity,intentFingerprint:intent.fingerprint,actorJoinedRevision:1,issuedAtMilliseconds:intent.confirmedUntilMilliseconds-120_000,expiresAtMilliseconds:intent.confirmedUntilMilliseconds))
    }
    func submit(_ command:MessageModerationCommand) throws -> MessageModerationRecoveryResult {
        submitCount+=1
        committed=try .init(identity:command.identity,fingerprint:command.fingerprint,outcome:.redacted(messageID:command.intent.messageID,messageRevision:command.intent.expectedMessageRevision+1,roomSequence:9,eventID:.init(uuid:UUID())),resolvedAtMilliseconds:command.admission.issuedAtMilliseconds)
        throw URLError(.networkConnectionLost)
    }
    func recover(_ intent:MessageModerationIntent,action:OperationRecoveryRequest.Action) throws -> MessageModerationRecoveryResult {
        if let committed { return .receipt(committed) }
        guard action == .closeIfAbsent else { return .unresolved }
        return .receipt(try .init(identity:intent.identity,fingerprint:intent.fingerprint,outcome:.closed,resolvedAtMilliseconds:intent.confirmedUntilMilliseconds))
    }
    func admissions()->Int { admissionCount }
    func submissions()->Int { submitCount }
}
