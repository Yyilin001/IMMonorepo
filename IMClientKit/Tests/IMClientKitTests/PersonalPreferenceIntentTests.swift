import Foundation
import GRDB
import Testing
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple

struct PersonalPreferenceIntentTests {
    private let primaryRoom = RoomID(uuid: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!)
    private let secondaryRoom = RoomID(uuid: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!)
    private let otherUser = UserID(uuid: UUID(uuidString: "00000000-0000-4000-8000-000000000003")!)
    private func fixture() throws -> (GRDBLocalSyncStore, UserID) {
        let user = UserID(uuid: UUID(uuidString: "00000000-0000-4000-8000-000000000010")!)
        return (try GRDBLocalSyncStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "preferences-\(UUID()).sqlite"),
            installationBinding: .init(value: UUID()), userID: user), user)
    }
    private func claim(_ work: OperationWork, store: GRDBLocalSyncStore, now: Date) async throws -> OperationWorkClaim {
        guard case .claimed(let result) = try await store.claimOperationWork(id: work.id, ownerID: UUID(), action: work.nextAction, now: now) else { throw OperationWorkError.invalidTransition }
        return result
    }
    @Test func queuedIntentFreezesAfterPredecessorReceiptAndOtherKeysProceed() async throws {
        let (store, user) = try fixture(), now = Date()
        let room = primaryRoom
        let firstID = try await store.enqueuePersonalPreference(accountID: user, target: .conversation(roomID: room, isPinned: true, isArchived: false, muteUntil: nil), now: now)
        #expect(try await store.preparePersonalPreferences(accountID: user, now: now) == 1)
        let second = try await store.enqueuePersonalPreference(accountID: user, target: .conversation(roomID: room, isPinned: false, isArchived: true, muteUntil: nil), now: now)
        _ = try await store.enqueuePersonalPreference(accountID: user, target: .conversation(roomID: secondaryRoom, isPinned: true, isArchived: false, muteUntil: nil), now: now)
        #expect(try await store.preparePersonalPreferences(accountID: user, now: now) == 1)
        let due = try await store.dueOperationWork(now: now)
        #expect(due.count == 2)
        let first = try #require(due.first { $0.intentID == firstID })
        let command = try await store.personalPreferenceCommand(workID: first.id)
        #expect(command.expectedRevision == .initial)
        let flight = try await claim(first, store: store, now: now)
        try await store.deferOperationWork(flight, until: now.addingTimeInterval(30), code: "LOST_ACK")
        #expect(try await store.preparePersonalPreferences(accountID: user, now: now) == 0)
        let receipt = try PersonalPreferenceReceipt(identity: first.identity, fingerprint: first.fingerprint,
            outcome: .committed(.conversationState(.init(roomID: room, isPinned: true, isArchived: false, muteUntil: nil, updatedAt: now, revision: .init(rawValue: 1)!))),
            resolvedAtMilliseconds: UInt64(now.timeIntervalSince1970 * 1000))
        try await store.completePersonalPreference(command: command, receipt: receipt, accountID: user, now: now)
        #expect(try await store.preparePersonalPreferences(accountID: user, now: now) == 1)
        let next = try #require(try await store.dueOperationWork(now: now).first { $0.intentID == second })
        #expect(try await store.personalPreferenceCommand(workID: next.id).expectedRevision.rawValue == 1)
        #expect(try await store.operationWork(id: first.id)?.execution == .committed)
        try await store.close()
    }
    @Test func unfrozenTargetCoalescesWithoutRenewingOriginalDeadline() async throws {
        let (store, user) = try fixture(), now = Date(), room = primaryRoom
        let first = try await store.enqueuePersonalPreference(accountID: user,
            target: .conversation(roomID: room, isPinned: true, isArchived: false, muteUntil: nil), now: now)
        let second = try await store.enqueuePersonalPreference(accountID: user,
            target: .conversation(roomID: room, isPinned: false, isArchived: false, muteUntil: nil), now: now.addingTimeInterval(60))
        #expect(second == first)
        let deadline = try await store.databasePool.read { db in
            try Double.fetchOne(db, sql: "SELECT deadline FROM personal_preference_intents WHERE intent_id=?", arguments: [first.uuidString])
        }
        #expect(deadline == now.addingTimeInterval(7 * 86400 - 5).timeIntervalSince1970)
        #expect(try await store.preparePersonalPreferences(accountID: user, now: now.addingTimeInterval(61)) == 1)
        let work = try #require(try await store.dueOperationWork(now: now.addingTimeInterval(61)).first)
        guard case .conversation(let command) = try await store.personalPreferenceCommand(workID: work.id) else { Issue.record("wrong command"); return }
        #expect(!command.isPinned)
        #expect(command.operationID.rawValue == first.uuidString)
        try await store.close()
    }
    @Test func desiredStateUsesLiveIntentAndDoesNotResurrectDiscardedTarget() async throws {
        let (store, user) = try fixture(), now = Date(), room = primaryRoom
        let original: PersonalPreferenceTarget = .conversation(roomID: room, isPinned: false, isArchived: false, muteUntil: nil)
        let changed: PersonalPreferenceTarget = .conversation(roomID: room, isPinned: true, isArchived: false, muteUntil: nil)
        let id = try await store.enqueuePersonalPreference(accountID: user, target: changed, now: now)
        #expect(try await store.personalPreferenceTarget(accountID: user, fallback: original, now: now) == changed)
        try await store.discardPersonalPreference(id: id, accountID: user)
        #expect(try await store.personalPreferenceTarget(accountID: user, fallback: original, now: now) == original)
        try await store.close()
    }
    @Test func unknownCannotBeDiscardedAndExplicitContinuationPreservesCooldown() async throws {
        let (store, user) = try fixture(), now = Date()
        let id = try await store.enqueuePersonalPreference(accountID: user,
            target: .conversation(roomID: primaryRoom, isPinned: true, isArchived: false, muteUntil: nil), now: now)
        #expect(try await store.preparePersonalPreferences(accountID: user, now: now) == 1)
        let work = try #require(try await store.dueOperationWork(now: now).first)
        let flight = try await claim(work, store: store, now: now)
        let floor = now.addingTimeInterval(7200)
        try await store.deferOperationWork(flight, until: floor, code: "RETRY_AFTER", scheduling: .needsAttention)
        await #expect(throws: OperationWorkError.invalidTransition) { try await store.discardPersonalPreference(id: id, accountID: user) }
        await #expect(throws: OperationWorkError.accountMismatch) { try await store.resumePersonalPreference(id: id, accountID: otherUser, now: now) }
        var iterator = store.personalPreferencePendingUpdates(accountID: user).makeAsyncIterator()
        let pending = try #require(try await iterator.next()?.first)
        #expect(pending.id == id && pending.canResume && !pending.canDiscard)
        try await store.resumePersonalPreference(id: id, accountID: user, now: now)
        let resumed = try #require(try await store.operationWork(id: work.id))
        #expect(resumed.identity == work.identity && resumed.fingerprint == work.fingerprint)
        #expect(resumed.nextAction == .reconcile)
        #expect(resumed.nextActionAt.timeIntervalSince1970 == floor.timeIntervalSince1970)
        #expect(resumed.attemptCount == 1)
        try await store.close()
    }
    @Test func unsubmittedDiscardDoesNotDeleteOtherIntent() async throws {
        let (store, user) = try fixture(), now = Date()
        let first = try await store.enqueuePersonalPreference(accountID: user,
            target: .conversation(roomID: primaryRoom, isPinned: true, isArchived: false, muteUntil: nil), now: now)
        let other = try await store.enqueuePersonalPreference(accountID: user,
            target: .conversation(roomID: secondaryRoom, isPinned: true, isArchived: false, muteUntil: nil), now: now)
        try await store.discardPersonalPreference(id: first, accountID: user)
        #expect(try await store.preparePersonalPreferences(accountID: user, now: now) == 1)
        #expect(try await store.dueOperationWork(now: now).map(\.intentID) == [other])
        try await store.close()
    }
    @Test func removingCommittedHistoryPreservesConfirmedValueAheadOfProjection() async throws {
        let (store, user) = try fixture(), now = Date(), room = primaryRoom
        let target: PersonalPreferenceTarget = .conversation(roomID: room, isPinned: true, isArchived: false, muteUntil: nil)
        let fallback: PersonalPreferenceTarget = .conversation(roomID: room, isPinned: false, isArchived: false, muteUntil: nil)
        let id = try await store.enqueuePersonalPreference(accountID: user, target: target, now: now)
        _ = try await store.preparePersonalPreferences(accountID: user, now: now)
        let work = try #require(try await store.dueOperationWork(now: now).first)
        _ = try await claim(work, store: store, now: now)
        let command = try await store.personalPreferenceCommand(workID: work.id)
        let receipt = try PersonalPreferenceReceipt(identity: work.identity, fingerprint: work.fingerprint,
            outcome: .committed(.conversationState(.init(roomID: room, isPinned: true, isArchived: false, muteUntil: nil, updatedAt: now, revision: .init(rawValue: 1)!))), resolvedAtMilliseconds: 1)
        try await store.completePersonalPreference(command: command, receipt: receipt, accountID: user, now: now)
        try await store.discardPersonalPreference(id: id, accountID: user)
        #expect(try await store.operationWork(id: work.id) == nil)
        #expect(try await store.personalPreferenceTarget(accountID: user, fallback: fallback) == target)
        try await store.databasePool.write { db in
            try db.execute(sql: "INSERT INTO conversation_states(room_id,is_pinned,is_archived,mute_until,updated_at,revision) VALUES(?,0,0,0,?,2)", arguments: [room.rawValue, now.timeIntervalSince1970])
        }
        // A newer device's confirmed projection also wins over a stale page.
        #expect(try await store.personalPreferenceTarget(accountID: user, fallback: target) == fallback)
        try await store.close()
    }
    @Test func sharedCapacityIncludesUnfrozenIntentsAndExpiryIsLocalOnly() async throws {
        let (store, user) = try fixture(), now = Date()
        _ = try await store.enqueuePersonalPreference(accountID: user, target: .conversation(roomID: primaryRoom, isPinned: true, isArchived: false, muteUntil: nil), now: now)
        await #expect(throws: OperationWorkError.capacityExceeded) {
            try await store.databasePool.read { db in
                try GRDBLocalSyncStore.requireOperationCapacity(adding: 1, limits: .init(maximumActiveCount: 1), db: db)
            }
        }
        #expect(try await store.preparePersonalPreferences(accountID: user, now: now.addingTimeInterval(7 * 86400 + 1)) == 1)
        #expect(try await store.dueOperationWork(now: now.addingTimeInterval(7 * 86400 + 1)).isEmpty)
        #expect(try await store.personalPreferencePreparationSchedule().nextAttemptAt() == nil)
        try await store.close()
    }
    @Test func admittedDraftCanFreezeAtFullAccountByteQuota() async throws {
        let (store, user) = try fixture(), now = Date()
        let id = try await store.enqueuePersonalPreference(accountID: user,
            target: .conversation(roomID: primaryRoom, isPinned: true, isArchived: false, muteUntil: nil), now: now)
        let reservation = try await store.databasePool.read { db in
            try Int64.fetchOne(db, sql: "SELECT payload_bytes FROM personal_preference_intents WHERE intent_id=?", arguments: [id.uuidString])!
        }
        // Model unrelated admitted work filling every remaining byte. No payload
        // allocation or network call is needed to exercise the admission boundary.
        let blocker = UUID()
        let identity = try OperationIdentity(accountID: user, scope: .account(user), operation: .profileUpdate(.init(uuid: blocker)))
        let fingerprint = try OperationFingerprint(kind: .profileUpdate, fields: [.init("fixture", .text("quota"))])
        try await store.databasePool.write { db in
            _ = try GRDBLocalSyncStore.insertOperationWork(.init(id: blocker, intentID: blocker,
                identity: identity, fingerprint: fingerprint, orderingKey: "quota-blocker",
                payloadBytes: OperationWorkLimits().maximumPayloadBytes - reservation,
                admissionDeadline: nil), now: now, db: db)
            try GRDBLocalSyncStore.requireOperationCapacity(adding: 0, db: db)
        }
        await #expect(throws: OperationWorkError.capacityExceeded) {
            try await store.databasePool.read { db in
                try GRDBLocalSyncStore.requireOperationCapacity(adding: 1, db: db)
            }
        }
        #expect(try await store.preparePersonalPreferences(accountID: user, now: now) == 1)
        let frozen = try #require(try await store.dueOperationWork(now: now).first { $0.intentID == id })
        #expect(try await store.personalPreferenceCommand(workID: frozen.id).expectedRevision == .initial)
        try await store.close()
    }
    @Test func unknownSubmissionRecoversOriginalReceiptWithoutSendingNewIdentity() async throws {
        let (store, user) = try fixture(), now = Date()
        let remote = LostAcknowledgementPreferenceServer(accountID: user)
        let service = PersonalPreferenceService(accountID: user, store: store, transport: remote, recovery: remote)
        _ = try await service.enqueue(.conversation(roomID: primaryRoom, isPinned: true, isArchived: false, muteUntil: nil))
        _ = try await store.preparePersonalPreferences(accountID: user, now: now)
        let work = try #require(try await store.dueOperationWork(now: now).first)
        try await service.execute(claim(work, store: store, now: now))
        let unknown = try #require(try await store.operationWork(id: work.id))
        #expect(unknown.execution == .awaitingConfirmation)
        #expect(unknown.nextAction == .reconcile)
        try await service.execute(claim(unknown, store: store, now: unknown.nextActionAt))
        #expect(try await store.operationWork(id: work.id)?.execution == .committed)
        #expect(await remote.submissions == 1)
        #expect(await remote.queries == 1)
        try await store.close()
    }
    @Test func invalidReceiptNeverSettlesUnknownCommand() async throws {
        let (store, user) = try fixture(), now = Date()
        _ = try await store.enqueuePersonalPreference(accountID: user, target: .conversation(roomID: primaryRoom, isPinned: true, isArchived: false, muteUntil: nil), now: now)
        _ = try await store.preparePersonalPreferences(accountID: user, now: now)
        let work = try #require(try await store.dueOperationWork(now: now).first)
        _ = try await claim(work, store: store, now: now)
        let command = try await store.personalPreferenceCommand(workID: work.id)
        let receipt = try PersonalPreferenceReceipt(identity: work.identity, fingerprint: work.fingerprint,
            outcome: .committed(.conversationState(.init(roomID: primaryRoom, isPinned: false, isArchived: false, muteUntil: nil,
                updatedAt: now, revision: .init(rawValue: 1)!))), resolvedAtMilliseconds: 1)
        await #expect(throws: OperationWorkError.identityConflict) { try await store.completePersonalPreference(command: command, receipt: receipt, accountID: user) }
        #expect(try await store.operationWork(id: work.id)?.scheduling == .claimed)
        try await store.close()
    }

    @Test func staleProjectionCannotRegressRevisionAndEqualRevisionMustAgree() async throws {
        let (store, _) = try fixture()
        let room = primaryRoom
        func apply(sequence: UInt64, revision: Int, pinned: Bool) async throws {
            let payload = try testPersonalSyncPayloadData(projectionKind: "conversation_state", ["room_id": room.rawValue, "is_pinned": pinned,
                "is_archived": false, "mute_until_ms": 0, "updated_at_ms": revision * 1000, "revision": revision])
            _ = try await store.apply(.init(generation: 1,
                records: [.init(sequence: sequence, sourceEventID: .init(UUID().uuidString), projectionKind: "conversation_state", payload: payload)],
                nextSyncToken: .init("token-\(sequence)"), receipt: .init("receipt-\(sequence)"), hasMore: false, capabilityProfile: "base"))
        }
        try await apply(sequence: 1, revision: 2, pinned: true)
        try await apply(sequence: 2, revision: 1, pinned: false)
        #expect(try await store.conversationState(roomID: room)?.revision.rawValue == 2)
        #expect(try await store.conversationState(roomID: room)?.isPinned == true)
        await #expect(throws: (any Error).self) { try await apply(sequence: 3, revision: 2, pinned: false) }
        #expect(try await store.conversationState(roomID: room)?.isPinned == true)
        try await store.close()
    }
}

private actor LostAcknowledgementPreferenceServer: ClientConversationCapabilitiesTransport, PersonalPreferenceRecovering {
    let accountID: UserID
    var receipt: PersonalPreferenceReceipt?
    var submissions = 0, queries = 0
    init(accountID: UserID) { self.accountID = accountID }
    func setConversationState(command: ConversationStateCommand) async throws -> PersonalPreferenceReceipt {
        submissions += 1
        receipt = try .init(identity: command.identity(actorUserID: accountID), fingerprint: command.fingerprint(actorUserID: accountID),
            outcome: .committed(.conversationState(.init(roomID: command.roomID, isPinned: command.isPinned, isArchived: command.isArchived, muteUntil: command.muteUntil,
                updatedAt: Date(), revision: .init(rawValue: command.expectedRevision.rawValue + 1)!))), resolvedAtMilliseconds: 1)
        throw URLError(.networkConnectionLost)
    }
    func recover(_ request: PersonalPreferenceRecoveryRequest) async throws -> PersonalPreferenceRecoveryResult {
        queries += 1
        let receipt = try #require(receipt)
        #expect(request.identity == receipt.identity && request.fingerprint == receipt.fingerprint)
        return .receipt(receipt)
    }
}
