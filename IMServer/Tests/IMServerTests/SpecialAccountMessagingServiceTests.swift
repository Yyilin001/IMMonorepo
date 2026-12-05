@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("a trusted system-account request uses the proven direct owner and is audited")
    func trustedSystemMessageUsesTheServerOnlyPath() async throws {
        try await withSeededRoom { database, _ in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            let customer = UserID(uuid: memberTwoUUID)
            let specialStore = SpecialAccountStoreSpy(account: .init(userID: senderID, stableKey: "system_notice", kind: .system))
            let bootstrap = try RoomBootstrapDomainExecutor(shardID: "room-a",
                direct: PostgresDirectMessagingStore(database: database, identityReader: PostgresDirectRoomIdentityReader(database: database), projectionDelivery: SuccessfulProjectionDelivery()), group: PostgresGroupMessagingStore(database: database),
                capacityProfile: profile, now: { now })
            let port = ActorCreationBootstrapPort(execute: { command, _ in try await bootstrap.execute(command) },
                stage: { intent, page, _ in try await bootstrap.stage(intent: intent, page: page) })
            let direct = try PostgresDirectRoomOperationStore(database: database,
                routes: PostgresRoomShardRouter(database: database), roomShardID: "room-a", bootstrap: port)
            let messages = SendMessageService(store: PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresRoomWriteStore(database: database), shardID: "room-a", epoch: 0),
                capacityProfile: profile, limits: try .init(maxUTF8Bytes: 64), now: { now })
            let service = TrustedSpecialAccountMessagingService(store: specialStore, directMessaging: direct, messages: messages, now: { now })
            let request = try TrustedSpecialAccountMessage(stableAccountKey: "system_notice", servicePrincipal: "notification-worker",
                operationID: .init(uuid: UUID()), requestFingerprint: "8b548c1791c509d9",
                firstSubmissionDeadlineMilliseconds: 1_750_000_600_000, customerUserID: customer, text: "维护通知")
            let outcome = try await service.send(request)
            guard case .accepted(let accepted) = outcome else { Issue.record("expected accepted special-account message"); return }
            #expect(accepted.senderUserID == senderID)
            #expect(await specialStore.authorizedRoomID() == accepted.roomID)
            #expect(await specialStore.recordedMessageID() == accepted.messageID)
        }
    }
}

private actor SpecialAccountStoreSpy: SpecialAccountMessagingStore {
    private let account: ResolvedSpecialAccount
    private var authorizedRoom: RoomID?
    private var recordedMessage: MessageID?

    init(account: ResolvedSpecialAccount) { self.account = account }

    func resolveActiveAccount(stableKey: String) async throws -> ResolvedSpecialAccount? {
        stableKey == account.stableKey ? account : nil
    }

    func authorizeOutbound(account: ResolvedSpecialAccount, roomID: RoomID, customerUserID _: UserID) async throws {
        guard account == self.account else { throw SpecialAccountMessagingError.deliveryDenied }
        authorizedRoom = roomID
    }

    func record(request _: TrustedSpecialAccountMessage, account _: ResolvedSpecialAccount, roomID _: RoomID, outcome: SendMessageOutcome, now _: Date) async throws {
        switch outcome {
        case .accepted, .idempotent: recordedMessage = outcome.acceptanceReceipt?.messageID
        case .idempotencyConflict, .rateLimited, .unavailable, .denied:
            throw SpecialAccountMessagingError.corruptPersistenceState
        }
    }

    func authorizedRoomID() -> RoomID? { authorizedRoom }
    func recordedMessageID() -> MessageID? { recordedMessage }
}
