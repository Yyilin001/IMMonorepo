import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

@MainActor
struct OutboxCancelledMutationTests {
    @Test("already cancelled message mutations neither enqueue nor send", arguments: ["edit", "withdrawal"])
    func cancelledMutation(kind: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "im-app-cancelled-mutation-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account=UserID(uuid:UUID())
        let store = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "state.sqlite"), installationBinding: .init(value: UUID()),userID:account)
        do {
            let room = RoomID(uuid: UUID())
            let message = MessageID(uuid: UUID())
            let remote=AppMessageWorkClient(rejectOld:false)
            let service=MessageMutationOperationService(accountID:account,store:store,client:remote)
            let editor=OperationMessageEditor(service:service)
            let withdrawer=OperationMessageWithdrawer(service:service)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                switch kind {
                case "edit": _ = try await editor.edit(messageID: message.rawValue, in: room.rawValue, expectedMessageRevision: 1, text: "edited")
                default: _ = try await withdrawer.withdraw(messageID: message.rawValue, in: room.rawValue, expectedMessageRevision: 1)
                }
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(try await store.dueOperationWork(now:.distantFuture,kinds:[.editMessage,.withdrawMessage]).isEmpty)
            #expect(await remote.calls==0)
            try await store.close()
        } catch {
            try? await store.close()
            throw error
        }
    }
}
