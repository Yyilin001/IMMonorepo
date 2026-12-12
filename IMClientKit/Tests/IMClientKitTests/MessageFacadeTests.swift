import Foundation
import Testing
import IMCore
@testable import IMClientRuntime
@testable import IMClientKit

@Suite(.timeLimit(.minutes(1))) struct MessageFacadeTests {
    @Test("a missing or stale server clock keeps the original frozen send", arguments: [false, true])
    func unavailableClockPreservesSendIdentity(stale: Bool) async throws {
        let f = try Fixture()
        try await f.seed()
        let clock = ServerTimeAnchor()
        let milliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
        if stale {
            try clock.observe(milliseconds: milliseconds, receivedAt: .now - .seconds(3_601))
        }
        await f.store.useCommandTimeAnchor(clock)

        let id = try await f.service.send(in: f.room, text: "offline")
        let due = try await f.store.duePreparedSendIntents()
        #expect(due.map(\.id) == [id])
        let frozen = try #require(due.first)
        let before = try await f.store.pendingResourceSendSnapshot(in: f.room, page: 0)
        #expect(before.preparing.map(\.id) == [id])
        #expect(before.submitted.isEmpty)

        try clock.observe(milliseconds: milliseconds)
        #expect(try await f.store.handOffSendIntent(id) == frozen.clientMessageID)
        #expect(try await f.store.handOffSendIntent(id) == frozen.clientMessageID)
        let after = try await f.store.pendingResourceSendSnapshot(in: f.room, page: 0)
        #expect(after.preparing.isEmpty)
        #expect(after.submitted.map(\.id) == [id])
        try await f.close()
    }

    @Test func reconnectHonorsFifoEvenWhenTheFirstTextIsBackingOff() async throws {
        let f = try Fixture()
        try await f.seed()
        let clock = ServerTimeAnchor()
        await f.store.useCommandTimeAnchor(clock)
        let first = try await f.service.send(in: f.room, text: "A")
        let now = Date()
        try await f.store.deferPreparedSendIntent(first, now: now, consumeAttempt: false)
        try clock.observe(milliseconds: Int64(now.timeIntervalSince1970 * 1_000))
        let second = try await f.service.send(in: f.room, text: "B")
        #expect(try await f.store.duePreparedSendIntents(now: now).isEmpty)
        #expect(try await f.store.dueOperationWork(now: now, kinds: [.sendMessage]).isEmpty)
        await #expect(throws: ResourceJournalError.dependencyNotReady) {
            try await f.store.handOffSendIntent(second)
        }
        let later = now.addingTimeInterval(3)
        #expect(try await f.store.duePreparedSendIntents(now: later).map(\.id) == [first])
        try await f.store.handOffSendIntent(first, now: later)
        #expect(try await f.store.duePreparedSendIntents(now: later).map(\.id) == [second])
        try await f.store.handOffSendIntent(second, now: later)
        let due = try await f.store.dueOperationWork(now: later, kinds: [.sendMessage])
        #expect(due.map(\.intentID) == [first])
        let work = try #require(due.first)
        try await f.store.cancelUnsubmittedOperation(id: work.id, now: later)
        #expect(try await f.store.dueOperationWork(now: later, kinds: [.sendMessage]).map(\.intentID) == [second])
        try await f.close()
    }

    @Test(arguments: ["cancelled", "attention"])
    func stoppedPreparationDoesNotHoldLaterText(_ reason: String) async throws {
        let f = try Fixture()
        try await f.seed()
        let clock = ServerTimeAnchor()
        await f.store.useCommandTimeAnchor(clock)
        let first = try await f.service.send(in: f.room, text: "A")
        if reason == "cancelled" {
            try await f.store.cancelSendIntent(first)
        } else {
            for _ in 0..<5 { try await f.store.deferPreparedSendIntent(first) }
        }
        try clock.observe(milliseconds: Int64(Date().timeIntervalSince1970 * 1_000))
        let second = try await f.service.send(in: f.room, text: "B")
        #expect(try await f.store.dueOperationWork(now: Date(), kinds: [.sendMessage]).map(\.intentID) == [second])
        try await f.close()
    }

    @Test func messageTextLimitIsCheckedInBytesBeforeFreezingSendsAndEdits() async throws {
        let f = try Fixture()
        try await f.seed()
        let boundary = String(repeating: "中", count: 1_365) + "a"
        let oversized = boundary + "b"
        await #expect(throws: ClientCommandError.invalidText) {
            try await f.service.send(in: f.room, text: oversized)
        }
        #expect(throws: ClientCommandError.invalidText) {
            _ = try SendIntent(id: UUID(), roomID: f.room, clientMessageID: .init(uuid: UUID()),
                text: oversized, attachmentJobIDs: [UUID()])
        }
        await #expect(throws: MessageEditValidationError.invalidText) {
            try await f.service.edit(in: f.room, messageID: f.message, expectedRevision: 1, text: oversized)
        }
        let id = try await f.service.send(in: f.room, text: boundary)
        let snapshot = try await f.store.pendingResourceSendSnapshot(in: f.room, page: 0)
        #expect(snapshot.preparing.isEmpty)
        #expect(snapshot.submitted.map(\.id) == [id])
        try await f.service.edit(in: f.room, messageID: f.message, expectedRevision: 1, text: boundary)
        try await f.close()
    }

    @Test func sendsAndRepliesFreezeBeforeDeliveryAndSurviveFacadeClose() async throws {
        let f = try Fixture(); try await f.seed()
        let id = try await f.service.send(in: f.room, text: "offline reply", replyTo: .init(messageID: f.message))
        let before = try await f.store.pendingResourceSendSnapshot(in: f.room, page: 0)
        #expect(before.submitted.contains { $0.id == id })
        await f.service.close()
        await #expect(throws: MessageServiceError.self) { try await f.service.send(in: f.room, text: "late") }
        let after = try await f.store.pendingResourceSendSnapshot(in: f.room, page: 0)
        #expect(after.submitted.map(\.id) == before.submitted.map(\.id))
        try await f.close()
    }
    @Test func mutationAdmissionPreservesIdentityAndRejectsStaleOrForeignReferences() async throws {
        let f = try Fixture(); try await f.seed()
        let first = try await f.service.edit(in: f.room, messageID: f.message, expectedRevision: 1, text: "edited")
        let second = try await f.service.edit(in: f.room, messageID: f.message, expectedRevision: 1, text: "edited")
        #expect(first == second)
        await #expect(throws: MessageServiceError.self) { try await f.service.withdraw(in: f.room, messageID: f.message, expectedRevision: 2) }
        await #expect(throws: MessageServiceError.self) { try await f.service.edit(in: RoomID(uuid: UUID()), messageID: f.message, expectedRevision: 1, text: "wrong room") }
        var updates = await f.service.mutationUpdates(in: f.room).makeAsyncIterator()
        #expect(try await updates.next()?.map(\.work.id) == [first])
        try await f.close()
    }
    @Test func forwardUsesDurablePlan() async throws {
        let f = try Fixture(); try await f.seed()
        let plan = try await f.service.forward(sources: [.init(roomID: f.room, messageID: f.message, revision: .init(1))], to: [f.room])
        #expect(try await f.store.forwardPlanSnapshot(workID: plan).command.actorUserID == f.user)
        try await f.service.cancelForward(plan)
        #expect(try await f.store.forwardPlanSnapshot(workID: plan).cancellationRequested)
        try await f.close()
    }
}

private struct Fixture: Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("message-facade-" + UUID().uuidString)
    let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID()), message = MessageID(uuid: UUID())
    let store: GRDBLocalSyncStore
    let service: MessageService
    let remote = OfflineRemote()
    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try GRDBLocalSyncStore(databaseURL: root.appendingPathComponent("local.sqlite"), installationBinding: .init(value: UUID()), userID: user)
        service = .init(accountID: user, store: store,
            sends: .init(accountID: user, store: store, client: remote), mutations: .init(accountID: user, store: store, client: remote),
            forwards: .init(accountID: user, store: store, client: remote))
    }
    func seed() async throws {
        try await store.databasePool.write { db in
            try db.execute(sql: "INSERT INTO room_profile_projections(room_id,source_event_id,title,owner_user_id,capacity_class,created_at) VALUES (?, ?, 'Group', ?, 'standard', 1)", arguments: [room.rawValue, UUID().uuidString, user.rawValue])
            try db.execute(sql: "INSERT INTO room_event_authorizations VALUES (?, 1)", arguments: [room.rawValue])
            try db.execute(sql: "INSERT INTO message_projections(message_id,source_event_id,room_id,room_sequence,timeline_sequence,message_revision,sender_user_id,text_body,server_created_at) VALUES (?, ?, ?, 1, 1, 1, ?, 'source', 1)", arguments: [message.rawValue, UUID().uuidString, room.rawValue, user.rawValue])
        }
    }
    func close() async throws { await service.close(); try await store.close(); try FileManager.default.removeItem(at: root) }
}
private actor OfflineRemote: MessageSendOperationClient, MessageMutationOperationClient, ForwardPlanOperationClient {
    func submit(_ command: MessageSendOperationCommand) throws -> MessageSendOperationRecoveryResult { throw URLError(.notConnectedToInternet) }
    func recover(_ request: MessageSendOperationRecoveryRequest) throws -> MessageSendOperationRecoveryResult { throw URLError(.notConnectedToInternet) }
    func submit(_ payload: MessageMutationPayload) throws -> MessageMutationRecoveryResult { throw URLError(.notConnectedToInternet) }
    func recover(_ request: MessageMutationRecoveryRequest) throws -> MessageMutationRecoveryResult { throw URLError(.notConnectedToInternet) }
    func submit(_ command: ForwardPlanOperationCommand) throws -> ForwardPlanRecoveryResult { throw URLError(.notConnectedToInternet) }
    func recover(_ command: ForwardPlanOperationCommand, action: ForwardPlanRecoveryAction) throws -> ForwardPlanRecoveryResult { throw URLError(.notConnectedToInternet) }
}
