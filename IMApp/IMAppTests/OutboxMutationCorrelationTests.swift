import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

@MainActor
struct OutboxMutationCorrelationTests {
    @Test("withdrawal feedback belongs to the current operation", arguments: [false, true])
    func mutationCorrelation(rejectOld: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "im-app-mutation-correlation-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account=UserID(uuid:UUID())
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "state.sqlite"), installationBinding: .init(value: UUID()),userID:account)
        do {
            let room = RoomID(uuid: UUID())
            let oldMessage = MessageID(uuid: UUID())
            let newMessage = MessageID(uuid: UUID())
            let remote=AppMessageWorkClient(rejectOld:rejectOld)
            let service=MessageMutationOperationService(accountID:account,store:store,client:remote)
            let olderID=try await service.enqueueWithdrawal(roomID:room,messageID:oldMessage,expectedRevision:1)
            let older=try #require(try await store.operationWork(id:olderID))
            guard case .claimed(let claim)=try await store.claimOperationWork(id:olderID,ownerID:UUID(),action:.submit,now:older.nextActionAt) else { throw OperationWorkError.invalidTransition }
            try await service.execute(claim)
            let adapter=OperationMessageWithdrawer(service:service)
            #expect(try await adapter.withdraw(messageID:newMessage.rawValue,in:room.rawValue,expectedMessageRevision:1) == .queuedForRetry)
            let current=try #require(try await store.dueOperationWork(now:.now,kinds:[.withdrawMessage]).first)
            #expect(current.id != olderID && current.execution == .prepared)
            #expect(try await store.operationWork(id:olderID)?.execution == (rejectOld ? .rejected : .committed))
            #expect(await remote.calls==1)
            try await store.close()
        } catch {
            try? await store.close()
            throw error
        }
    }
}
