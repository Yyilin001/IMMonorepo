@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
@testable import IMServer
@testable import IMServerInfrastructure
import Testing

@Suite("RoomRef business clients")
struct RoomRefClientsTests {
    @Test("administration preserves actor, operation identity and typed failure")
    func administrationFailure() async throws {
        let room = RoomID(uuid: UUID()), actor = UserID(uuid: UUID()), target = UserID(uuid: UUID())
        let operation = try MembershipOperationID(UUID().uuidString)
        let request = try MembershipIntent(roomID: room, actorUserID: actor,
            operationID: operation, targetUserID: target, action: .add,
            expectedMembershipRevision: 1, confirmedUntilMilliseconds: 1_750_000_120_000)
        let caller = RoomRefUserCaller(timeout: .seconds(5)) { wire, principal, deadline in
            #expect(principal == actor && deadline > .now)
            guard case .administration(.membershipAdmission(let value)) = wire else {
                Issue.record("wrong administration request"); throw RoomCallFailure.outcomeUnknown
            }
            #expect(value.roomID == room && value.operationID == operation && value.actorUserID == actor)
            return .administration(.failure(.membership(.actorNotOwner)))
        }
        let cancelled = RoomRefUserCaller(timeout: .seconds(5)) { _, _, _ in
            throw RoomCallFailure.notAccepted(.cancelled)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await RoomRefAdministrationClient(caller: cancelled).admitMembershipOperation(request)
        }
        let unknown = RoomRefUserCaller(timeout: .seconds(5)) { _, _, _ in
            throw RoomCallFailure.outcomeUnknown
        }
        await #expect(throws: RoomCallFailure.outcomeUnknown) {
            _ = try await RoomRefAdministrationClient(caller: unknown).admitMembershipOperation(request)
        }
        let client = RoomRefAdministrationClient(caller: caller)
        await #expect(throws: RoomMembershipStoreError.actorNotOwner) {
            _ = try await client.admitMembershipOperation(request)
        }
    }

    @Test("an accepted write response for another room is outcome unknown")
    func administrationResultIdentity() async throws {
        let room = RoomID(uuid: UUID()), otherRoom = RoomID(uuid: UUID())
        let actor = UserID(uuid: UUID()), target = UserID(uuid: UUID())
        let request = try MembershipIntent(roomID: room, actorUserID: actor,
            operationID: try .init(UUID().uuidString), targetUserID: target, action: .add,
            expectedMembershipRevision: 1, confirmedUntilMilliseconds: 1_750_000_120_000)
        let wrongIntent = try MembershipIntent(roomID: otherRoom, actorUserID: actor,
            operationID: request.operationID, targetUserID: target, action: .add, expectedMembershipRevision: 1,
            confirmedUntilMilliseconds: request.confirmedUntilMilliseconds)
        let result = try MembershipAdmission(id: .init(uuid: UUID()), identity: wrongIntent.identity,
            intentFingerprint: wrongIntent.fingerprint, action: .add, membershipRevision: 1, targetJoinedRevision: nil,
            issuedAtMilliseconds: 1_750_000_000_000, expiresAtMilliseconds: request.confirmedUntilMilliseconds)
        let caller = RoomRefUserCaller(timeout: .seconds(5)) { _, _, _ in
            .administration(.membershipAdmission(.admitted(result)))
        }
        await #expect(throws: RoomCallFailure.outcomeUnknown) {
            _ = try await RoomRefAdministrationClient(caller: caller).admitMembershipOperation(request)
        }
    }

    @Test("a receipt domain refusal remains a typed refusal")
    func receiptFailure() async throws {
        let room = RoomID(uuid: UUID()), actor = UserID(uuid: UUID())
        let operation = try ReadReceiptOperationID(UUID().uuidString)
        let request = AuthenticatedReadReceipt(roomID: room, actorUserID: actor,
            operationID: operation, readThroughRoomSequence: 2)
        let caller = RoomRefUserCaller(timeout: .seconds(5)) { wire, principal, _ in
            #expect(principal == actor)
            guard case .receipt(.record(let value)) = wire else {
                Issue.record("wrong receipt request"); throw RoomCallFailure.outcomeUnknown
            }
            #expect(value.operationID == operation)
            return .receipt(.recordFailure(.store(.actorNotMember)))
        }
        let client = RoomRefQueryClient(caller: caller)
        await #expect(throws: ReadReceiptStoreError.actorNotMember) {
            _ = try await client.record(request)
        }
    }

    @Test("reader candidates are filtered by current control privacy and refill is bounded")
    func readerPrivacy() async throws {
        let room = RoomID(uuid: UUID()), message = MessageID(uuid: UUID())
        let actor = UserID(uuid: UUID()), hidden = UserID(uuid: UUID()), visible = UserID(uuid: UUID())
        let identity = try PublicIdentity(userID: visible, handle: .init("visible_reader"),
            displayName: "Visible Reader", accountKind: .regular)
        let control = ReaderPrivacyControl(visible: [visible: identity])
        let calls = CandidateCalls()
        let caller = RoomRefUserCaller(timeout: .seconds(5)) { request, principal, deadline in
            #expect(principal == actor && deadline > .now)
            guard case .receiptQuery(.readerCandidates(let query)) = request else {
                Issue.record("non-candidate receipt query"); throw ActorRoomReceiptWireError.invalidResult
            }
            await calls.add(query.cursor)
            let user = query.cursor == nil ? hidden : visible
            let next = query.cursor == nil ? "next-page" : nil
            return .receipt(.readerCandidates(.init(roomID: room, messageID: message,
                candidates: [.init(userID: user, readThroughRoomSequence: 2)], nextCursor: next)))
        }
        let client = RoomRefReadReceiptClient(rooms: .init(caller: caller), control: control)
        let page = try await client.readers(roomID: room, messageID: message,
            actorUserID: actor, cursor: nil, pageSize: 1)
        #expect(page.readers == [.init(userID: visible)])
        #expect(page.nextCursor == nil)
        #expect(await calls.values() == [nil, "next-page"])
        #expect(await control.visibilityCallCount() == 2)
        #expect(await control.ownerReadersCalled() == false)
    }

    @Test("reader refill stops at its candidate scan bound")
    func readerScanBound() async throws {
        let room = RoomID(uuid: UUID()), message = MessageID(uuid: UUID())
        let actor = UserID(uuid: UUID()), hidden = UserID(uuid: UUID())
        let calls = CandidateCalls()
        let caller = RoomRefUserCaller(timeout: .seconds(5)) { request, _, _ in
            guard case .receiptQuery(.readerCandidates(let query)) = request else {
                throw ActorRoomReceiptWireError.invalidResult
            }
            await calls.add(query.cursor)
            let index = (query.cursor.flatMap(Int.init) ?? 0) + 1
            return .receipt(.readerCandidates(.init(roomID: room, messageID: message,
                candidates: [.init(userID: hidden, readThroughRoomSequence: 2)],
                nextCursor: String(index))))
        }
        let client = RoomRefReadReceiptClient(rooms: .init(caller: caller),
            control: ReaderPrivacyControl(visible: [:]))
        let page = try await client.readers(roomID: room, messageID: message,
            actorUserID: actor, cursor: nil, pageSize: 1)
        #expect(page.readers.isEmpty && page.nextCursor == "100")
        #expect(await calls.values().count == 100)
    }

    @Test("recovery starts independent room turns concurrently and retains partial results")
    func recoveryPartialFailure() async throws {
        let first = RoomID(uuid: UUID()), second = RoomID(uuid: UUID())
        let actor = UserID(uuid: UUID())
        let barrier = ClientReadBarrier()
        let caller = RoomRefUserCaller(timeout: .seconds(5)) { request, principal, deadline in
            #expect(principal == actor && deadline > .now)
            guard case .recovery(let query) = request, query.kind == .state else {
                Issue.record("wrong recovery request"); throw ActorRoomRecoveryWireError.invalidResult
            }
            await barrier.enter()
            if query.roomID == first { return .recovery(.state(.unavailable)) }
            throw RoomCallFailure.notAccepted(.unavailable)
        }
        let client = RoomRefQueryClient(caller: caller, maximumConcurrentRooms: 2)
        let values = try await client.states(roomIDs: [first, second], actorUserID: actor)
        #expect(values[first] == .unavailable && values[second] == .retry)
        #expect(await barrier.peak() == 2)
    }

    @Test("recovery rejects a snapshot labeled as another room")
    func recoverySnapshotIdentity() async throws {
        let room = RoomID(uuid: UUID()), other = RoomID(uuid: UUID())
        let actor = UserID(uuid: UUID())
        let state = ActorRoomSynchronizationStateWire(roomID: other, ownerEpoch: 0,
            viewerMembershipRevision: 1, head: 1, trimmedThrough: 0,
            readThrough: 0, latestOwnMessageSequence: 0, unreadCount: 0)
        let caller = RoomRefUserCaller(timeout: .seconds(5)) { _, _, _ in
            .recovery(.state(.state(state)))
        }
        await #expect(throws: ActorRoomRecoveryWireError.invalidResult) {
            _ = try await RoomRefQueryClient(caller: caller).states(roomIDs: [room], actorUserID: actor)
        }
    }

    @Test("nickname failure is typed and never falls through to contact alias storage")
    func profileFailure() async throws {
        let room = RoomID(uuid: UUID()), actor = UserID(uuid: UUID())
        let operation = try GroupNicknameOperationID(UUID().uuidString)
        let caller = RoomRefUserCaller(timeout: .seconds(5)) { request, principal, _ in
            #expect(principal == actor)
            guard case .administration(.groupNickname(let value)) = request else {
                Issue.record("wrong nickname request"); throw RoomCallFailure.outcomeUnknown
            }
            #expect(value.operationID == operation)
            return .administration(.failure(.profile(.forbidden)))
        }
        let client = RoomRefProfilePresentationClient(aliases: UnusedAliases(), caller: caller)
        await #expect(throws: ProfilePresentationError.forbidden) {
            _ = try await client.updateOwnGroupNickname(.init(actorUserID: actor, roomID: room,
                operationID: operation, expectedRevision: nil, nickname: "member",firstSubmissionDeadlineMilliseconds:UInt64(Int64.max))).committedValue
        }
    }

    @Test("contact alias enumeration stays on the user store")
    func contactAliasBoundary() async throws {
        let actor = UserID(uuid: UUID())
        let caller = RoomRefUserCaller(timeout: .seconds(5)) { _, _, _ in
            Issue.record("contact aliases entered a room turn")
            throw RoomCallFailure.outcomeUnknown
        }
        let client = RoomRefProfilePresentationClient(aliases: UnusedAliases(), caller: caller)
        let page = try await client.contactAliases(ownerUserID: actor, afterTargetUserID: nil, limit: 10)
        #expect(page.values.isEmpty && page.nextCursor == nil)
    }
}

private actor ClientReadBarrier {
    private var entered = 0
    private var maximum = 0
    private var waiter: CheckedContinuation<Void, Never>?
    func enter() async {
        entered += 1
        maximum = max(maximum, entered)
        if entered == 2 { waiter?.resume(); waiter = nil; return }
        // A watchdog releases a regressed serial caller instead of hanging a
        // test worker; the peak assertion still fails in that schedule.
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(2))
            release()
        }
        await withCheckedContinuation { waiter = $0 }
        watchdog.cancel()
    }
    private func release() { waiter?.resume(); waiter = nil }
    func peak() -> Int { maximum }
}

private actor CandidateCalls {
    private var cursors: [String?] = []
    func add(_ cursor: String?) { cursors.append(cursor) }
    func values() -> [String?] { cursors }
}

private actor ReaderPrivacyControl: ReadReceiptControlStore {
    private let visible: [UserID: PublicIdentity]
    private var visibilityCalls = 0
    private var ownerReadersCalls = 0

    init(visible: [UserID: PublicIdentity]) { self.visible = visible }

    func record(command: RecordReadReceiptCommand, now: Date) throws -> ReadReceiptOutcome {
        throw ReadReceiptStoreError.corruptPersistenceState
    }

    func setPreferences(command: SetReadReceiptPreferencesCommand,
                        now: Date) throws -> SetReadReceiptPreferencesOutcome {
        throw ReadReceiptStoreError.corruptPersistenceState
    }

    func readers(roomID: RoomID, messageID: MessageID, actorUserID: UserID,
                 cursor: String?, pageSize: Int) throws -> ReadReceiptReadersPage {
        ownerReadersCalls += 1
        throw ReadReceiptStoreError.corruptPersistenceState
    }

    func visibleReaderIdentities(actorUserID: UserID,
                                 candidateUserIDs: [UserID]) -> [UserID: PublicIdentity] {
        visibilityCalls += 1
        return visible.filter { candidateUserIDs.contains($0.key) }
    }

    func visibilityCallCount() -> Int { visibilityCalls }
    func ownerReadersCalled() -> Bool { ownerReadersCalls > 0 }
}

private struct UnusedAliases: ProfilePresentationManaging {
    func contactAliases(ownerUserID: UserID, afterTargetUserID: UserID?, limit: Int) async throws -> ContactAliasPage {
        .init(values: [], nextCursor: nil)
    }
    func updateContactAlias(_ command: ContactAliasUpdateCommand) async throws -> ContactAliasUpdateReceipt { throw ProfilePresentationError.corruptPersistenceState }
    func recoverContactAlias(_ request: ContactAliasRecoveryRequest) async throws -> ContactAliasRecoveryResult { throw ProfilePresentationError.corruptPersistenceState }
    func contactAliasSnapshot(ownerUserID: UserID, targetUserID: UserID) async throws -> ContactAliasSnapshot { throw ProfilePresentationError.corruptPersistenceState }
    func groupNicknames(actorUserID: UserID, roomID: RoomID,
                        afterUserID: UserID?, limit: Int) async throws -> GroupNicknamePage {
        throw ProfilePresentationError.corruptPersistenceState
    }
    func updateOwnGroupNickname(_ command: GroupNicknameUpdateCommand) async throws -> GroupNicknameUpdateReceipt { throw ProfilePresentationError.corruptPersistenceState }
    func recoverGroupNickname(_ request: GroupNicknameRecoveryRequest) async throws -> GroupNicknameRecoveryResult { throw ProfilePresentationError.corruptPersistenceState }
    func ownGroupNicknameSnapshot(actorUserID: UserID, roomID: RoomID) async throws -> GroupNicknameSnapshot { throw ProfilePresentationError.corruptPersistenceState }
}
