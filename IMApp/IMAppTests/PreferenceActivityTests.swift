import Foundation
import Testing
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMApp

@MainActor
struct PreferenceActivityTests {
    @Test func sequentialChangesFromStaleListItemPreserveOtherSavedFields() async throws {
        let f = try Fixture()
        let dataSource = GRDBConversationDataSource(localStore: f.store, requestLatestVisible: { _ in })
        let list = ConversationListStore(environment: .init(userID: f.user.rawValue,
            projections: .init(dataSource: dataSource), messages: .init(stateChanger: f.adapter)))
        let oldItem = ConversationListItem(id: "room", title: "Room", preview: "", lastActivity: Date(),
            isOutgoing: false, kind: .direct(accountKind: .regular))
        await list.updateConversationState(oldItem, isPinned: true)
        await list.updateConversationState(oldItem, isArchived: true)
        let desired = try await f.service.desiredTarget(fallback: .conversation(roomID: .init("room"), isPinned: false, isArchived: false, muteUntil: nil))
        #expect(desired == .conversation(roomID: try .init("room"), isPinned: true, isArchived: true, muteUntil: nil))
        #expect(list.preferenceActivity != nil)
        #expect(try await f.store.preparePersonalPreferences(accountID: f.user) == 1)
        try await f.store.close()
    }
    @Test func savedDraftAppearsAndExplicitDiscardRemovesOnlyLocalDraft() async throws {
        let f = try Fixture()
        let activity = PreferenceActivityStore(manager: f.adapter)
        let observing = Task { await activity.observe() }
        defer { observing.cancel() }
        let id = try await f.service.enqueue(.conversation(roomID: .init("room"), isPinned: true, isArchived: false, muteUntil: nil))
        for _ in 0..<100 where activity.entries.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let entry = try #require(activity.entries.first)
        #expect(entry.id == id && entry.canDiscard && !entry.canResume)
        #expect(PreferenceActivityStore.title(entry).contains("置顶"))
        await activity.discard(id)
        for _ in 0..<100 where !activity.entries.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(activity.entries.isEmpty)
        #expect(try await f.store.preparePersonalPreferences(accountID: f.user) == 0)
        observing.cancel()
        await observing.value
        try await f.store.close()
    }

    @Test func unknownCannotBeRemovedAndContinueKeepsOriginalIdentityAndCooldown() async throws {
        let f = try Fixture()
        let id = try await f.service.enqueue(.conversation(roomID: .init("room"), isPinned: true, isArchived: false, muteUntil: nil))
        #expect(try await f.store.preparePersonalPreferences(accountID: f.user) == 1)
        let original = try #require(try await f.store.dueOperationWork(now: Date()).first)
        guard case .claimed(let claim) = try await f.store.claimOperationWork(id: original.id, ownerID: UUID(), action: .submit, now: Date()) else { Issue.record("missing claim"); return }
        let floor = Date().addingTimeInterval(7200)
        try await f.store.deferOperationWork(claim, until: floor, code: "LOST_REPLY", scheduling: .needsAttention)
        let activity = PreferenceActivityStore(manager: f.adapter)
        let observing = Task { await activity.observe() }
        defer { observing.cancel() }
        for _ in 0..<100 where activity.entries.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let entry = try #require(activity.entries.first)
        #expect(entry.canResume && !entry.canDiscard)
        await activity.discard(id)
        #expect(try await f.store.operationWork(id: original.id)?.scheduling == .needsAttention)
        await activity.resume(id)
        let resumed = try #require(try await f.store.operationWork(id: original.id))
        #expect(resumed.identity == original.identity && resumed.fingerprint == original.fingerprint)
        #expect(resumed.nextAction == .reconcile)
        #expect(resumed.nextActionAt.timeIntervalSince1970 == floor.timeIntervalSince1970)
        #expect(resumed.attemptCount == 1)
        observing.cancel()
        await observing.value
        try await f.store.close()
    }

    private struct Fixture {
        let user = UserID(uuid: UUID())
        let store: GRDBLocalSyncStore
        let service: PersonalPreferenceService
        let adapter: OutboxConversationStateChanger
        init() throws {
            store = try .init(databaseURL: FileManager.default.temporaryDirectory.appending(path: "preference-activity-\(UUID()).sqlite"), installationBinding: .init(value: UUID()), userID: user)
            service = .init(accountID: user, store: store, transport: NoNetwork(), recovery: NoNetwork())
            adapter = .init(service: service)
        }
    }
}

private struct NoNetwork: ClientConversationCapabilitiesTransport, PersonalPreferenceRecovering {
    func setConversationState(command: ConversationStateCommand) async throws -> PersonalPreferenceReceipt { throw URLError(.notConnectedToInternet) }
    func recover(_ request: PersonalPreferenceRecoveryRequest) async throws -> PersonalPreferenceRecoveryResult { throw URLError(.notConnectedToInternet) }
}
