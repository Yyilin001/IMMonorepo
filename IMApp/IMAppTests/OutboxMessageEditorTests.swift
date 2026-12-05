import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

@MainActor
@Suite("App durable message editor")
struct OperationMessageEditorTests {
    @Test("older completion cannot change the current page enqueue outcome",arguments:[false,true])
    func editOutcomeCorrelation(rejectOld:Bool) async throws {
        let f=try AppMessageWorkFixture(rejectOld:rejectOld);defer { f.remove() }
        let oldID=try await f.mutation.enqueueEdit(roomID:f.room,messageID:.init(uuid:UUID()),expectedRevision:1,text:"old")
        let old=try #require(try await f.store.operationWork(id:oldID))
        try await f.mutation.execute(f.claim(old))
        let editor=OperationMessageEditor(service:f.mutation)
        #expect(try await editor.edit(messageID:MessageID(uuid:UUID()).rawValue,in:f.room.rawValue,expectedMessageRevision:1,text:"new") == .queuedForRetry)
        let pending=try await f.store.dueOperationWork(now:.now,kinds:[.editMessage])
        #expect(pending.count==1 && pending[0].id != old.id)
        guard case .edit(let saved)=try await f.store.messageMutationPayload(workID:pending[0].id) else { Issue.record("missing edit");return }
        #expect(saved.text=="new")
        #expect(await f.remote.calls==1)
        try await f.store.close()
    }
}
