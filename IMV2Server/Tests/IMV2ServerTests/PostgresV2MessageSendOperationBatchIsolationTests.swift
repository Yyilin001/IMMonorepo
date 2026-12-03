@testable import IMV2ServerApplication
import IMV2ServerContracts
import Foundation
import IMV2ActorContracts
import IMV2Core
@testable import IMV2ServerInfrastructure
import SQLKit
import Synchronization
import Testing

extension PostgresV2RoomWriteStoreIntegrationTests {
    @Test("durable send batch isolates invalid content and preserves neighbouring receipts",
          arguments: [(false, "reply"), (true, "reply"), (false, "mention"),
                      (true, "mention"), (false, "media"), (true, "media")])
    func durableSendBatchIsolatesContentFailure(scenario: (Bool, String)) async throws {
        let (direct, invalidKind) = scenario
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, _ in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            let operationRoom = direct ? RoomID(uuid: UUID()) : roomID
            if direct {
                _ = try await V2DirectRoomOperationTestFixture(database: database, capacityProfile: profile,
                    roomShardID: "room-a", roomID: operationRoom, now: { now }).openedIdentity(
                        actorUserID: senderID, operationID: .init(uuid: UUID()), targetUserID: .init(uuid: memberTwoUUID),
                        firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
            }
            let observer = BatchIsolationMessageObserver()
            let metrics = V2SendOperationBatchMetrics()
            let policies = v2FixtureRoomPolicyAuthorizations(database: database)
            let writes = PostgresV2RoomWriteStore(database: database,
                strangerMessagePolicy: try .init(maximumMessagesPerWindow: 100, window: 86_400),
                contentReviewMode: .disabled).usingControlDatabase(database).usingPolicyAuthorizations(policies)
            let store = PostgresV2MessageSendOperationStore(database: database, writes: writes,
                clock: { now }, committedMessageObserver: observer, sendOperationMetrics: metrics)
            func valid(_ text: String) throws -> V2MessageSendOperationCommand {
                try .init(command: .init(roomID: operationRoom, senderUserID: senderID,
                    clientMessageID: .init(uuid: UUID()), text: text, limits: .init(maxUTF8Bytes: 64)),
                    firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
            }
            // A different member's bad content must not affect either sender's
            // other operations, including an already committed acceptance.
            let invalid = try V2MessageSendOperationCommand(command: .init(roomID: operationRoom,
                senderUserID: .init(uuid: memberTwoUUID), clientMessageID: .init(uuid: UUID()), text: "invalid",
                media: invalidKind == "media" ? [.init(mediaID: .init(uuid: UUID()))] : [],
                mentions: invalidKind == "mention" ? [.user(.init(uuid: UUID()))] : [],
                replyTo: invalidKind == "reply" ? .init(messageID: .init(uuid: UUID())) : nil,
                limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
            let replay = try valid("original"), before = try valid("before"), after = try valid("after")
            try await withRoomActivation(database: database, roomID: operationRoom) { token in
                let batcher = V2DurableSendOperationOwnerBatcher(fixtureStore: store,
                    connectionCapacity: 1, capacityProfile: profile, now: { now },
                    configuration: .init(), maximumRetainedBytes: 4_194_304)
                let executor = try V2RoomMessagingExecutor(token: token,
                    capacityProfile: profile, limits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64,
                    now: { now }, sendOperations: store,
                    sendOperationOwnerBatcher: batcher,
                    directSendPreparation: policies.fixtureSendPreparation(store: store, now: { now }))
                #expect(throws: V2ActorContractError.invalidConfiguration("message send preparation and scheduler required")) {
                    try V2RoomMessagingExecutor(token: token, capacityProfile: profile,
                        limits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64, now: { now }, sendOperations: store)
                }
                guard case .sendOperation(let original) = try await executor.execute(.sendOperation(replay)) else {
                    throw V2RoomWriteStoreError.corruptPersistenceState
                }
                let batch = [replay, before, invalid, after, invalid]
                let results = try await executor.executeSendOperationBatch(batch)
                #expect(results.count == batch.count)
                #expect(results[0] == .sendOperation(original))
                var roomSequences: [UInt64] = []
                for index in [0, 1, 3] {
                    guard case .sendOperation(.receipt(let receipt)) = results[index],
                          case .accepted(let acceptance) = receipt.outcome else {
                        Issue.record("Valid send did not retain its acceptance: \(results[index])")
                        throw V2RoomWriteStoreError.corruptPersistenceState
                    }
                    roomSequences.append(acceptance.roomSequence)
                }
                #expect(roomSequences == [1, 2, 3])
                guard case .sendOperation(.receipt(let rejection)) = results[2] else {
                    Issue.record("Invalid content did not produce its own rejection: \(results[2])")
                    throw V2RoomWriteStoreError.corruptPersistenceState
                }
                #expect(rejection.outcome == .rejected(invalidKind == "mention" ? .permissionDenied : .invalidContent))
                #expect(rejection.validates(identity: try invalid.identity, fingerprint: try invalid.fingerprint))
                #expect(results[4] == results[2])
                #expect(try await executor.execute(.sendOperation(invalid)) == .sendOperation(.receipt(rejection)))
                let recovery = try V2MessageSendOperationRecoveryRequest(identity: invalid.identity,
                    fingerprint: invalid.fingerprint, domainFingerprint: invalid.command.fingerprint)
                #expect(try await store.recover(recovery, token: token) == .receipt(rejection))
                #expect(try await executor.executeSendOperationBatch(batch) == results)
                await batcher.shutdown()
            }
            #expect(try await count("im_v2.messages", on: sql) == 3)
            #expect(try await count("im_v2.message_send_completions", on: sql) == 4)
            #expect(observer.operations == [replay.command.clientMessageID, before.command.clientMessageID, after.command.clientMessageID])
            let stages = metrics.sendOperationBatchMetricsSnapshot().stages
            #expect(stages.values.allSatisfy { $0.inFlight == 0 })
            #expect(try await count("pg_catalog.pg_class WHERE oid=to_regclass('im_v2.direct_authorization_intents')", on: sql) == 0)
            #expect(try await count("pg_catalog.pg_class WHERE oid=to_regclass('im_v2.direct_authorization_receipts')", on: sql) == 0)
            #expect(stages[.ownerCommit, default: .init()].count > 0)
            let used = try #require(try await sql.raw("""
                SELECT command_window_used AS used FROM im_v2.shard_admission_pools
                WHERE room_shard_id='room-a' AND capacity_profile_id=\(bind: profile.id)
                """).first(decoding: BatchIsolationShardUsage.self))
            #expect(used.used == 0)
        }
    }

    @Test("batch content rejection is permanent and result persistence failure rolls back the batch",
          arguments: [false, true])
    func durableSendBatchContentFailureRecovery(receiptWriteFails: Bool) async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, _ in
            let now = Date(timeIntervalSince1970: 1_750_000_000), profile = try forwardImportTestProfile()
            let store = v2FixtureMessageSendOperationStore(database: database,
                writes: PostgresV2RoomWriteStore(database: database), clock: { now })
            let invalid = try V2MessageSendOperationCommand(command: .init(roomID: roomID,
                senderUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "missing reply",
                replyTo: .init(messageID: .init(uuid: UUID())), limits: .init(maxUTF8Bytes: 64)),
                firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
            let valid = try V2MessageSendOperationCommand(command: .init(roomID: roomID,
                senderUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "valid neighbour",
                limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
            if receiptWriteFails {
                try await sql.raw("CREATE FUNCTION im_v2.isolation_fail_completion() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'fixture failure' USING ERRCODE='23514'; END $$").run()
                try await sql.raw("CREATE TRIGGER isolation_fail_completion BEFORE INSERT ON im_v2.message_send_completions FOR EACH ROW EXECUTE FUNCTION im_v2.isolation_fail_completion()").run()
            }
            try await withRoomActivation(database: database, roomID: roomID) { token in
                let results = try? await store.sendBatch([invalid, valid], token: token,
                    capacityProfile: profile, identifiers: .init(), now: { now })
                if !receiptWriteFails {
                    let values = try #require(results)
                    guard case .sendOperation(.receipt(let rejection)) = values[0],
                          case .sendOperation(.receipt(let success)) = values[1], case .accepted = success.outcome else {
                        throw V2MessageOperationValidationError.invalidReceipt
                    }
                    #expect(rejection.outcome == .rejected(.invalidContent))
                } else if let results {
                    for result in results {
                        if case .sendOperation(.receipt(let receipt)) = result, case .accepted = receipt.outcome {
                            Issue.record("A failed completion insert cannot acknowledge success")
                        }
                    }
                }
                let query = try V2MessageSendOperationRecoveryRequest(identity: invalid.identity,
                    fingerprint: invalid.fingerprint, domainFingerprint: invalid.command.fingerprint)
                let recovered = try await store.recover(query, token: token)
                if receiptWriteFails { #expect(recovered == .unresolved) }
                else {
                    guard case .receipt(let rejection) = recovered else { throw V2MessageOperationValidationError.invalidReceipt }
                    #expect(rejection.outcome == .rejected(.invalidContent))
                }
            }
            #expect(try await count("im_v2.messages", on: sql) == (receiptWriteFails ? 0 : 1))
            #expect(try await count("im_v2.message_send_completions", on: sql) == (receiptWriteFails ? 0 : 2))
        }
    }

    @Test("plain durable direct send rejects a third member without publishing provisional writes")
    func durablePlainDirectSendRejectsCorruptMembership() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, _ in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            let directRoom = RoomID(uuid: UUID())
            _ = try await V2DirectRoomOperationTestFixture(database: database, capacityProfile: profile,
                roomShardID: "room-a", roomID: directRoom, now: { now }).openedIdentity(
                    actorUserID: senderID, operationID: .init(uuid: UUID()), targetUserID: .init(uuid: memberTwoUUID),
                    firstSubmissionDeadlineMilliseconds: 1_750_000_600_000)
            let roomUUID = try #require(directRoom.uuidValue)
            // Deliberately corrupt the exact two-member invariant without
            // advancing its revision. Plain scalar persistence must still
            // inspect durable membership, rather than trust the sender alone.
            try await sql.raw("""
                INSERT INTO im_v2.room_memberships (room_id, user_id, joined_revision)
                VALUES (\(bind: roomUUID), \(bind: memberThreeUUID), 1)
                """).run()
            let before = try #require(try await sql.raw("""
                SELECT room_sequence AS value FROM im_v2.rooms WHERE room_id = \(bind: roomUUID)
                """).first(decoding: CountRow.self)).value
            let observer = BatchIsolationMessageObserver()
            let policies = v2FixtureRoomPolicyAuthorizations(database: database)
            let writes = PostgresV2RoomWriteStore(database: database, contentReviewMode: .disabled).usingPolicyAuthorizations(policies)
                .usingControlDatabase(database)
            let store = PostgresV2MessageSendOperationStore(database: database, writes: writes,
                clock: { now }, committedMessageObserver: observer)
            let command = try V2MessageSendOperationCommand(command: .init(roomID: directRoom,
                senderUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "must reject third member",
                limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
            try await withRoomActivation(database: database, roomID: directRoom) { token in
                let batcher = V2DurableSendOperationOwnerBatcher(fixtureStore: store,
                    connectionCapacity: 1, capacityProfile: profile, now: { now },
                    configuration: .init(), maximumRetainedBytes: 4_194_304)
                let executor = try V2RoomMessagingExecutor(token: token,
                    capacityProfile: profile, limits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64,
                    now: { now }, sendOperations: store,
                    sendOperationOwnerBatcher: batcher,
                    directSendPreparation: policies.fixtureSendPreparation(store: store, now: { now }))
                await #expect(throws: V2RoomWriteStoreError.corruptPersistenceState) {
                    _ = try await executor.executeSendOperationBatch([command])
                }
                await batcher.shutdown()
            }
            #expect(try await count("im_v2.messages", on: sql) == 0)
            #expect(try await count("im_v2.message_send_completions", on: sql) == 0)
            #expect(observer.operations.isEmpty)
            #expect(try await sql.raw("""
                SELECT room_sequence AS value FROM im_v2.rooms WHERE room_id = \(bind: roomUUID)
                """).first(decoding: CountRow.self)?.value == before)
        }
    }

    @Test("durable send batch propagates a shared configuration failure", arguments: [false, true])
    func durableSendBatchPropagatesSharedStoreFailure(identicalRetry: Bool) async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, _ in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let profile = try forwardImportTestProfile()
            let policies = v2FixtureRoomPolicyAuthorizations(database: database)
            let writes = PostgresV2RoomWriteStore(database: database, contentReviewMode: .disabled).usingPolicyAuthorizations(policies)
            let metrics = V2SendOperationBatchMetrics()
            let store = PostgresV2MessageSendOperationStore(database: database, writes: writes, clock: { now },
                sendOperationMetrics: metrics)
            let command = try V2MessageSendOperationCommand(command: .init(roomID: roomID,
                senderUserID: senderID, clientMessageID: .init(uuid: UUID()), text: "valid",
                limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: 1_750_000_060_000)
            let next = identicalRetry ? command : try V2MessageSendOperationCommand(command: command.command,
                firstSubmissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds + 1)
            let initialHead = try await sql.raw("SELECT room_sequence AS value FROM im_v2.rooms WHERE room_id=\(bind: roomUUID)").first(decoding: CountRow.self)
            try await withRoomActivation(database: database, roomID: roomID) { token in
                let batcher = V2DurableSendOperationOwnerBatcher(fixtureStore: store,
                    connectionCapacity: 1, capacityProfile: try .init(id: "wrong-deployment-profile", limits: profile.limits), now: { now },
                    configuration: .init(), maximumRetainedBytes: 4_194_304)
                let executor = try V2RoomMessagingExecutor(token: token,
                    capacityProfile: .init(id: "wrong-deployment-profile", limits: profile.limits),
                    limits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64, now: { now }, sendOperations: store,
                    sendOperationOwnerBatcher: batcher,
                    directSendPreparation: policies.fixtureSendPreparation(store: store, now: { now }))
                await #expect(throws: V2RoomWriteStoreError.capacityProfileMismatch) {
                    _ = try await executor.executeSendOperationBatch([command, next])
                }
                await batcher.shutdown()
            }
            let stages = metrics.sendOperationBatchMetricsSnapshot().stages
            #expect(stages.values.allSatisfy { $0.inFlight == 0 })
            #expect(stages[.ownerRollback, default: .init()].count == 1)
            // A folded retry can finish a read-only eligibility transaction before
            // the scalar write rejects the profile. Conflicting fingerprints keep both submissions.
            if !identicalRetry { #expect(stages[.ownerCommit, default: .init()].count == 0) }
            #expect(metrics.sendOperationBatchMetricsSnapshot().ownerCohortAcceptedCommands == 0)
            #expect(try await sql.raw("SELECT room_sequence AS value FROM im_v2.rooms WHERE room_id=\(bind: roomUUID)").first(decoding: CountRow.self)?.value == initialHead?.value)
            #expect(try await count("im_v2.message_send_completions", on: sql) == 0)
            #expect(try await count("im_v2.messages", on: sql) == 0)
        }
    }
}

private struct BatchIsolationShardUsage: Decodable { let used: Int64 }

private final class BatchIsolationMessageObserver: V2CommittedMessageBatchObserving, Sendable {
    private let recorded = Mutex<[ClientMessageID]>([])
    var operations: [ClientMessageID] { recorded.withLock { $0 } }
    func observeCommittedMessages(_ outcomes: [V2SendMessageOutcome], activation: V2RoomActivationToken) {
        recorded.withLock { operations in
            for outcome in outcomes {
                if case .accepted(let message) = outcome { operations.append(message.clientMessageID) }
            }
        }
    }
}
