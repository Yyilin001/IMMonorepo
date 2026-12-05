@testable import IMServerApplication
import Foundation
import IMActorContracts
import IMCore
@testable import IMServerInfrastructure
import Testing

@Suite("Logical messaging client")
struct RoomRefMessagingClientTests {
    @Test("typed send preserves frozen identity within a single total budget")
    func sendIdentity() async throws {
        let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let command = try MessageSendOperationCommand(command: .init(roomID: room, senderUserID: user,
            clientMessageID: .init(uuid: UUID()), text: "test", limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
        let started = ContinuousClock.now
        let client = RoomRefMessagingClient(callTimeout: try .init(2_000)) { request, assertedUser, deadline in
            #expect(assertedUser == user)
            #expect(deadline >= started && deadline <= .now + .seconds(2))
            guard case .messaging(.sendOperation(let frozen)) = request else { throw RoomCallFailure.outcomeUnknown }
            #expect(frozen == command)
            return .messaging(.sendOperation(.fingerprintConflict))
        }
        #expect(try await client.sendOperation(command) == .fingerprintConflict)
        #expect(client.managesForegroundWriteAdmission)
    }

    @Test("send recovery verifies the committed result from the fixed Core")
    func recoveryBypassesActor() async throws {
        let command = try MessageSendOperationCommand(command: .init(roomID: .init(uuid: UUID()),
            senderUserID: .init(uuid: UUID()), clientMessageID: .init(uuid: UUID()),
            text: "lost response", limits: .init(maxUTF8Bytes: 64)),
            firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
        let request = try MessageSendOperationRecoveryRequest(identity: command.identity,
            fingerprint: command.fingerprint, domainFingerprint: command.command.fingerprint)
        let receipt = try MessageSendOperationReceipt(identity: request.identity,
            fingerprint: request.fingerprint,
            outcome: .accepted(.init(messageID: .init(uuid: UUID()), roomSequence: 1)),
            resolvedAtMilliseconds: 1_750_000_000_000)
        let client = RoomRefMessagingClient(callTimeout: try .init(1_000)) { command, actor, _ in
            guard case .messaging(.recoverSendOperation(let actual)) = command else { throw RoomCallFailure.outcomeUnknown }
            #expect(actual == request && actor == request.identity.accountID)
            return .messaging(.sendOperation(.receipt(receipt)))
        }
        #expect(try await client.recoverSendOperation(request) == .receipt(receipt))
    }

    @Test("typed rejections survive the boundary and unexpected responses remain unknown")
    func failures() async throws {
        let command = try MessageWithdrawalOperationCommand(command: .init(roomID: .init(uuid: UUID()),
            actorUserID: .init(uuid: UUID()), operationID: .init(uuid: UUID()), messageID: .init(uuid: UUID()),
            expectedMessageRevision: 1), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
        let rejected = RoomRefMessagingClient(callTimeout: try .init(1_000)) { _, _, _ in
            .messaging(.failure(.withdrawalStore(.actorNotAuthor)))
        }
        await #expect(throws: MessageWithdrawalStoreError.actorNotAuthor) { _ = try await rejected.withdrawOperation(command) }
        let cancelled = RoomRefMessagingClient(callTimeout: try .init(1_000)) { _, _, _ in
            throw RoomCallFailure.notAccepted(.cancelled)
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.withdrawOperation(command) }
        let unknown = RoomRefMessagingClient(callTimeout: try .init(1_000)) { _, _, _ in
            throw RoomCallFailure.outcomeUnknown
        }
        await #expect(throws: RoomCallFailure.outcomeUnknown) { _ = try await unknown.withdrawOperation(command) }
        let wrong = RoomRefMessagingClient(callTimeout: try .init(1_000)) { _, _, _ in
            .messaging(.sendOperation(.fingerprintConflict))
        }
        await #expect(throws: RoomCallFailure.outcomeUnknown) { _ = try await wrong.withdrawOperation(command) }
    }
}
