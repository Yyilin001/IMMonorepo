@testable import IMServerApplication
@testable import IMServerContracts
@testable import IMServerInfrastructure
import Foundation
import IMCore
import SQLKit
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("send results survive store replacement; only a new identity may retry a permanent rejection")
    func sendResultsRemainTerminalAcrossStoreReplacement() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000.123)
            let profile = try forwardImportTestProfile()
            let operation = ClientMessageID(uuid: UUID())
            let store = fixtureMessageSendOperationStore(database: database,
                writes: PostgresRoomWriteStore(database: database), clock: { now })
            let expired = try MessageSendOperationCommand(command: .init(roomID: roomID,
                senderUserID: senderID, clientMessageID: operation, text: "expired input",
                limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_749_999_999_000)
            @Sendable func query(_ command: MessageSendOperationCommand) throws -> MessageSendOperationRecoveryRequest {
                try .init(identity: command.identity, fingerprint: command.fingerprint,
                    domainFingerprint: command.command.fingerprint)
            }
            try await withRoomActivation(database: database, roomID: roomID) { token in
                guard case .receipt(let rejection) = try await store.send(expired, token: token,
                    capacityProfile: profile, identifiers: .init(messageID: .init(uuid: UUID()), eventID: .init(uuid: UUID()))) else {
                    throw MessageOperationValidationError.invalidReceipt
                }
                #expect(rejection.outcome == .rejected(.expiredUnsubmitted))
                #expect(try await store.recover(query(expired), token: token) == .receipt(rejection))
                #expect(try await count("im.message_send_completions", on: sql) == 1)
                let retry = try MessageSendOperationCommand(command: .init(roomID: roomID,
                    senderUserID: senderID, clientMessageID: operation, text: "new valid input",
                    limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
                #expect(try await store.send(retry, token: token, capacityProfile: profile,
                    identifiers: .init(messageID: .init(uuid: UUID()), eventID: .init(uuid: UUID()))) == .fingerprintConflict)
                let replacementCommand = try MessageSendOperationCommand(command: .init(roomID: roomID,
                    senderUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "new valid input",
                    limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
                let submitted = try await store.send(replacementCommand, token: token, capacityProfile: profile,
                    identifiers: .init(messageID: .init(uuid: UUID()), eventID: .init(uuid: UUID())))
                guard case .receipt(let accepted) = submitted, case .accepted = accepted.outcome else {
                    throw MessageOperationValidationError.invalidReceipt
                }
                #expect(accepted.resolvedAtMilliseconds == UInt64(now.timeIntervalSince1970 * 1000))
                let replacement = fixtureMessageSendOperationStore(database: database,
                    writes: PostgresRoomWriteStore(database: database), clock: { now.addingTimeInterval(120) })
                #expect(try await replacement.recover(query(replacementCommand), token: token) == submitted)
                #expect(try await replacement.send(replacementCommand, token: token, capacityProfile: profile,
                    identifiers: .init(messageID: .init(uuid: UUID()), eventID: .init(uuid: UUID()))) == submitted)
                let deadlineChanged = try MessageSendOperationCommand(command: replacementCommand.command,
                    firstSubmissionDeadlineMilliseconds: replacementCommand.firstSubmissionDeadlineMilliseconds + 1)
                #expect(try await replacement.recover(query(deadlineChanged), token: token) == .fingerprintConflict)
                #expect(try await replacement.recover(query(expired), token: token) == .receipt(rejection))
                #expect(try await count("im.messages", on: sql) == 1)
                #expect(try await count("im.message_send_completions", on: sql) == 2)
            }
        }
    }
    @Test("Direct policy rejection is permanent across permission changes; resending needs a new identity")
    func directPolicyRejectionClosesIdentityAcrossPermissionChanges() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(), profile = try forwardImportTestProfile()
            try await sql.raw("UPDATE im.shard_admission_pools SET valid_until=clock_timestamp()+interval '10 minutes'").run()
            let recipient = UserID(uuid: memberTwoUUID)
            let room = try await DirectRoomOperationTestFixture(database: database,
                capacityProfile: profile, roomShardID: "room-a", now: { now }).openedIdentity(
                    actorUserID: senderID, operationID: .init(uuid: UUID()), targetUserID: recipient,
                    firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
            try await withFixturePolicyOwners(database: database,
                projectionDelivery: SuccessfulProjectionDelivery()) { owners in
                let preferences = PostgresAccountPreferenceOperationStore(database: database,
                    projectionDelivery: SuccessfulProjectionDelivery(), policyOwners: owners)
                @Sendable func setPermission(_ allowed: Bool) async throws {
                    guard case .receipt(let receipt) = try await preferences.executePreferenceFixture(
                        owner: recipient, operation: .strangerMessagePreference(.init(uuid: UUID())),
                        value: .strangerMessage(allowed ? .allow : .deny), now: Date()),
                          case .applied = receipt.outcome else { throw CancellationError() }
                }
                try await setPermission(false)
                let policies = RoomPolicyAuthorizationService(roomDatabase: database,
                    policyOwners: owners, endpoint: "direct-rejection-test", maximumRooms: 1)
                do {
                    let writes = PostgresRoomWriteStore(database: database).usingPolicyAuthorizations(policies)
                    let store = PostgresMessageSendOperationStore(database: database, writes: writes)
                    try await withRoomActivation(database: database, roomID: room.roomID) { token in
                        let operation = ClientMessageID(uuid: UUID())
                        let denied = try MessageSendOperationCommand(command: .init(roomID: room.roomID,
                            senderUserID: senderID, clientMessageID: operation, text: "denied input",
                            limits: .init(maxUTF8Bytes: 64)),
                            firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
                        let result = try await store.send(denied, token: token, capacityProfile: profile,
                            identifiers: .init(messageID: .init(uuid: UUID()), eventID: .init(uuid: UUID())))
                        guard case .receipt(let rejection) = result else { throw CancellationError() }
                        #expect(rejection.outcome == .rejected(.directPolicyDenied))
                        #expect(try await store.recover(.init(identity: denied.identity,
                            fingerprint: denied.fingerprint, domainFingerprint: denied.command.fingerprint), token: token) == result)
                        #expect(try await count("im.messages", on: sql) == 0)
                        #expect(try await count("im.message_send_completions", on: sql) == 1)
                        try await setPermission(true)
                        #expect(try await store.send(denied, token: token, capacityProfile: profile,
                            identifiers: .init(messageID: .init(uuid: UUID()), eventID: .init(uuid: UUID()))) == result)
                        let retry = try MessageSendOperationCommand(command: .init(roomID: room.roomID,
                            senderUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "allowed input",
                            limits: .init(maxUTF8Bytes: 64)),
                            firstSubmissionDeadlineMilliseconds: denied.firstSubmissionDeadlineMilliseconds)
                        let accepted = try await store.send(retry, token: token, capacityProfile: profile,
                            identifiers: .init(messageID: .init(uuid: UUID()), eventID: .init(uuid: UUID())))
                        guard case .receipt(let success) = accepted, case .accepted = success.outcome else { throw CancellationError() }
                        #expect(try await store.recover(.init(identity: retry.identity, fingerprint: retry.fingerprint,
                            domainFingerprint: retry.command.fingerprint), token: token) == accepted)
                        #expect(try await count("im.messages", on: sql) == 1)
                        #expect(try await count("im.message_send_completions", on: sql) == 2)
                        #expect(try await retiredDirectDenialTableIsAbsent(on: sql))
                    }
                    await policies.shutdown()
                } catch {
                    await policies.shutdown()
                    throw error
                }
            }
        }
    }

}
