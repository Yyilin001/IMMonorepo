import Foundation
import GRDB
import SwiftUI
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
@testable import IMApp

@MainActor
struct OperationGroupCreatorTests {
    @Test("App saves a creation before any network call and restores the same pending ID")
    func durableBeforeNetwork() async throws {
        let f=try AppCreationFixture();defer { f.remove() }
        let result=try await f.creator.createConversation(title:"Group",initialMemberUserIDs:[])
        guard case .queuedForRetry(let id)=result else { Issue.record("Expected durable creation");return }
        #expect(try await f.creator.restoredCreationStatus() == .queuedForRetry(operationID:id))
        #expect(await f.remote.calls==0)
        #expect(try await f.creator.createConversation(title:"Group",initialMemberUserIDs:[])==result)
        try await f.store.close()
    }
    @Test("cancelled cancellation call preserves the creation without writing a cancel intent")
    func cancelledCancellationCall() async throws {
        let f=try AppCreationFixture();defer { f.remove() }
        let id=try await f.service.enqueue(title:"Group",members:[])
        let task=Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await f.creator.cancelConversationCreation(operationID:id.uuidString)
        }
        await #expect(throws:CancellationError.self) { _ = try await task.value }
        #expect(try await f.service.pending(id:id).cancellationRequested==false)
        #expect(try await f.creator.cancelConversationCreation(operationID:id.uuidString) == .queuedForRetry)
        #expect(try await f.service.pending(id:id).cancellationRequested)
        #expect(await f.remote.calls==0)
        try await f.store.close()
    }
    @Test("an unresolved original creation cannot be replaced by another title")
    func originalIdentityCannotBeReplaced() async throws {
        let f=try AppCreationFixture();defer { f.remove() }
        let id=try await f.service.enqueue(title:"Original",members:[])
        await #expect(throws:OperationWorkError.invalidTransition) {
            _ = try await f.creator.createConversation(title:"Different",initialMemberUserIDs:[])
        }
        #expect(try await f.creator.restoredCreationStatus() == .queuedForRetry(operationID:id.uuidString))
        #expect(await f.remote.calls==0)
        try await f.store.close()
    }
}
private struct AppCreationFixture {
    let url=FileManager.default.temporaryDirectory.appending(path:UUID().uuidString).appending(path:"state.sqlite")
    let store:GRDBLocalSyncStore,remote=UnusedCreationRemote(),service:GroupCreationOperationService,creator:OperationGroupConversationCreator
    init() throws {
        let account=UserID(uuid:UUID())
        store=try .init(databaseURL:url,installationBinding:.init(value:UUID()),userID:account)
        service = .init(accountID:account,store:store,client:remote)
        creator = .init(service:service)
    }
    func remove() { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
}
private actor UnusedCreationRemote:GroupCreationOperationClient {
    var calls=0
    func begin(_ intent:GroupCreationIntent) throws -> GroupCreationOperationResult { calls+=1;throw CancellationError() }
    func append(_ page:GroupCreationAppendRequest) throws -> GroupCreationOperationResult { calls+=1;throw CancellationError() }
    func finalize(_ intent:GroupCreationIntent) throws -> GroupCreationOperationResult { calls+=1;throw CancellationError() }
    func recover(_ intent:GroupCreationIntent,action:OperationRecoveryRequest.Action) throws -> GroupCreationOperationResult { calls+=1;throw CancellationError() }
}


@MainActor
@Suite("Direct chat waits for its own durable confirmation", .timeLimit(.minutes(1)))
struct OperationDirectConversationOpenerTests {
    @MainActor @Test("a contact opens a durable local chat immediately without server confirmation")
    func localFirstOpenDoesNotWaitForReceipt() async throws {
        let f = try DirectOpenFixture(); defer { f.remove() }
        let commandAccount = try await f.store.databasePool.read { db in
            try String.fetchOne(db, sql: "SELECT user_id FROM local_installation WHERE singleton=1")!
        }
        let source = GRDBConversationDataSource(localStore: f.store, requestLatestVisible: { _ in })
        let conversations = ConversationListStore(environment: .init(userID: commandAccount,
            projections: .init(dataSource: source), discovery: .init(directConversationOpener: f.opener)))
        let destination = try #require(await conversations.openLocalFirstDirectConversation(with: f.peer))
        guard case .localDirect(let route) = destination else { Issue.record("Expected a local destination"); return }
        let operationID = try #require(route.operationID.uuidValue)
        #expect(try await f.service.receipt(id: operationID) == nil)
        #expect(await conversations.openLocalFirstDirectConversation(with: f.peer) == destination)
        let navigation = RootNavigationStore()
        navigation.push(ContactsRoute.contact(f.peer.userID))
        navigation.showConversation(destination)
        var expected = NavigationPath(); expected.append(route)
        #expect(navigation.selectedTab == .conversations && navigation.path == expected)
        let local = LocalDirectConversationStore(operationID: operationID, service: f.service, conversations: conversations)
        let oversized = String(repeating: "中", count: 1_366)
        local.draft = oversized
        await local.send()
        #expect(local.draft == oversized)
        #expect(local.feedback?.contains("4096") == true)
        #expect(try await f.service.localMessages(workID: operationID).isEmpty)
        local.draft = "written before connection"
        await local.send()
        #expect(local.draft.isEmpty)
        #expect(try await f.service.localMessages(workID: operationID).map(\.text) == ["written before connection"])
        try await f.store.close()
    }

    @Test("a queued click waits and returns the confirmed room, ignoring an older receipt")
    func waitsForExactRequest() async throws {
        let f = try DirectOpenFixture(); defer { f.remove() }
        let room = RoomID(uuid: UUID())
        let oldID = try await f.service.enqueue(publicIdentity: f.peer)
        try await f.complete(oldID, outcome: .opened(roomID: room, createdAtMilliseconds: 1_750_000_000_000))
        var returned = false
        let opening = Task { let room = try await f.opener.openConversation(with: f.peer); returned = true; return room }
        let request = try await f.pending()
        #expect(request.work.id != oldID)
        #expect(!returned)
        try await f.complete(request.work.id, outcome: .opened(roomID: room, createdAtMilliseconds: 1_750_000_000_000))
        #expect(try await opening.value == room.rawValue)
        #expect(returned)
        try await f.store.close()
    }

    @Test("timeout retains the same original request for a later click")
    func timeoutPreservesRequest() async throws {
        let f = try DirectOpenFixture(); defer { f.remove() }
        let opener = OperationDirectConversationOpener(service: f.service, confirmationTimeout: .milliseconds(30))
        var ids: [UUID] = []
        for _ in 0..<2 {
            do { _ = try await opener.openConversation(with: f.peer); Issue.record("Expected timeout") }
            catch DirectConversationOpeningState.queued(let id) { ids.append(id) }
        }
        #expect(ids.count == 2 && ids[0] == ids[1])
        let request = try await f.pending()
        #expect(request.work.id == ids.first && !request.work.execution.isTerminal)
        try await f.store.close()
    }

    @Test("leaving the profile cancels its waiter without cancelling the durable request")
    func cancellationStopsNavigation() async throws {
        let f = try DirectOpenFixture(); defer { f.remove() }
        let opening = Task { try await f.opener.openConversation(with: f.peer) }
        let request = try await f.pending()
        opening.cancel()
        await #expect(throws: CancellationError.self) { _ = try await opening.value }
        #expect(try await f.store.operationWork(id: request.work.id)?.execution.isTerminal == false)
        try await f.store.close()
    }

    @Test("a closed result ends the wait without producing a chat destination")
    func closedResult() async throws {
        let f = try DirectOpenFixture(); defer { f.remove() }
        let opening = Task { try await f.opener.openConversation(with: f.peer) }
        let request = try await f.pending()
        try await f.complete(request.work.id, outcome: .closed)
        do { _ = try await opening.value; Issue.record("Closed request must not navigate") }
        catch DirectConversationOpeningState.expired { }
        try await f.store.close()
    }
}

private struct DirectOpenFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: "direct-open-\(UUID())")
    let store: GRDBLocalSyncStore
    let service: DirectRoomOperationService
    let peer: PublicIdentity
    var opener: OperationDirectConversationOpener { .init(service: service) }

    init() throws {
        let actor = UserID(uuid: UUID())
        store = try .init(databaseURL: root.appending(path: "state.sqlite"), installationBinding: .init(value: UUID()), userID: actor)
        service = .init(accountID: actor, store: store, client: UnusedDirectOpenRemote())
        peer = try .init(userID: .init(uuid: UUID()), handle: .init("direct_peer"), displayName: "Peer", accountKind: .regular)
    }
    func pending() async throws -> DirectRoomPending {
        for try await values in await service.updates() {
            if let request = values.first(where: { !$0.work.execution.isTerminal }) { return request }
        }
        throw OperationWorkError.invalidRecord
    }
    func complete(_ id: UUID, outcome: DirectRoomOperationTerminalOutcome) async throws {
        guard case .claimed = try await store.claimOperationWork(id: id, ownerID: UUID(), action: .submit, now: .now) else {
            throw OperationWorkError.invalidTransition
        }
        let command = try await store.directRoomCommand(workID: id)
        let receipt = try DirectRoomOperationReceipt(identity: command.identity, fingerprint: command.fingerprint,
            outcome: outcome, resolvedAtMilliseconds: 1_750_000_000_001)
        try await store.completeDirectRoom(receipt, workID: id)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private struct UnusedDirectOpenRemote: DirectRoomOperationClient {
    func submit(_ command: DirectRoomOperationCommand) async throws -> DirectRoomOperationResult { throw CancellationError() }
    func recover(_ command: DirectRoomOperationCommand, action: OperationRecoveryRequest.Action) async throws -> DirectRoomOperationResult { throw CancellationError() }
}
