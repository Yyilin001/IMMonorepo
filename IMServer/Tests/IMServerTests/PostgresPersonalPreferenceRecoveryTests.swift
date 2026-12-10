@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMCore
import IMRealtimeProtocol
import SQLKit
import SwiftProtobuf
import Testing

@testable import IMServerInfrastructure

extension PostgresRoomWriteStoreIntegrationTests {
    @Test(
        "Room-owned preferences retain original receipts, close atomically and fence stale intents")
    func personalPreferenceRecovery() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, userDatabase, sql, userSQL, _ in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            try await withRoomActivation(database: database, roomID: roomID) { token in
            let service = PostgresConversationCapabilitiesStore(
                database: database, activationScope: try .init(tokens: [token]))
            func command(_ operation: UUID, revision: UInt64, desired: Bool, deadline: UInt64 = UInt64(Int64.max))
                throws -> (
                    OperationIdentity, OperationFingerprint,
                    @Sendable () async throws -> PersonalPreferenceReceipt
                )
            {
                let expected = try #require(PersonalPreferenceRevision(rawValue: revision))
                let value = try ConversationStateCommand(
                    operationID: .init(uuid: operation), roomID: roomID, isPinned: desired, isArchived: desired,
                    muteUntil: nil, expectedRevision: expected, firstSubmissionDeadlineMilliseconds: deadline)
                return (
                    try value.identity(actorUserID: senderID), try value.fingerprint(actorUserID: senderID),
                    { try await service.setConversationState(actorUserID: senderID, command: value, now: now) }
                )
            }
            let priorOutbox = try await count("im.user_state_event_outbox", on: sql)
            let a = try command(UUID(), revision: 0, desired: true)
            #expect(
                try await service.recover(
                    actorUserID: senderID, request: .init(identity: a.0, fingerprint: a.1, action: .query), now: now)
                    == .unresolved)
            let receiptA = try await a.2()
            guard case .committed = receiptA.outcome else { throw CancellationError() }
            let changed = try command(
                try #require(UUID(uuidString: a.0.operation.rawOperationID)), revision: 0, desired: false)
            await #expect(throws: ConversationCapabilitiesStoreError.operationPayloadMismatch) {
                _ = try await changed.2()
            }
            let b = try command(UUID(), revision: 1, desired: false)
            let receiptB = try await b.2()
            guard case .committed = receiptB.outcome else { throw CancellationError() }
            #expect(try await a.2() == receiptA)
            #expect(
                try await service.recover(
                    actorUserID: senderID, request: .init(identity: a.0, fingerprint: a.1, action: .closeIfAbsent),
                    now: now) == .receipt(receiptA))
            let stale = try command(UUID(), revision: 0, desired: true)
            let staleReceipt = try await stale.2()
            #expect(staleReceipt.outcome == .rejected(.revisionConflict(current: .init(rawValue: 2)!)))
            #expect(try await stale.2() == staleReceipt)
            let expired = try command(UUID(), revision: 2, desired: true, deadline: 1)
            #expect(try await expired.2().outcome == .rejected(.expiredUnsubmitted))
            let closed = try command(UUID(), revision: 2, desired: true)
            let close = try await service.recover(
                actorUserID: senderID,
                request: .init(identity: closed.0, fingerprint: closed.1, action: .closeIfAbsent), now: now)
            guard case .receipt(let closure) = close else { throw CancellationError() }
            #expect(closure.outcome == .closed)
            #expect(try await closed.2() == closure)
            let conflict = try OperationFingerprint(version: 1, digest: Data(repeating: 7, count: 32))
            #expect(
                try await service.recover(
                    actorUserID: senderID, request: .init(identity: a.0, fingerprint: conflict, action: .query),
                    now: now) == .fingerprintConflict)
            // No later projection can resurrect the canceled desired state: false has revision two.
            let table = "user_room_preferences"
            let row = try #require(
                try await sql.raw(
                    "SELECT revision AS value FROM im.\(unsafeRaw:table) WHERE user_id=\(bind:senderUUID)"
                ).first(decoding: PreferenceTestRevision.self))
            #expect(row.value == 2)
            #expect(try await count("im.user_state_event_outbox", on: sql) == priorOutbox + 2)
            #expect(try await sql.raw("SELECT COUNT(*) AS value FROM im.profile_operation_receipts WHERE domain='personalPreference'").first(decoding: PreferenceTestRevision.self)?.value == 5)
            // Deliver later B before A to a distinct user database. The snapshot keeps B's
            // false state and revision, including after a reset rebuild.
            let projector = try PostgresUserStateEventProjector(database: userDatabase)
            let desiredKind: UserStateEventKind = .conversationState
            let events = try await frozenUserStateEvents(on: sql, userID: senderUUID, kind: desiredKind)
            #expect(events.count == 2)
            let deliveredRevisions = try events.map {
                Int(try IMPersonalSyncPayload(serializedBytes: $0.payload).conversationState.revision)
            }
            #expect(deliveredRevisions == [2, 1])
            for event in events {
                let sequence = try await projector.project(event)
                #expect(try await projector.project(event) == sequence)
            }
            let worker = PostgresUserProjectionWorker(database: userDatabase)
            let report = try await worker.runOnce(now: Date().addingTimeInterval(2))
            #expect(report.failedRecordCount == 0)
            let snapshot = try #require(
                try await userSQL.raw(
                    "SELECT payload FROM im.user_projection_versions WHERE user_id=\(bind:senderUUID) AND projection_kind=\(bind:desiredKind.rawValue) AND valid_to_sequence IS NULL"
                ).first(decoding: PreferenceTestPayloadRow.self))
            #expect(try IMPersonalSyncPayload(serializedBytes: snapshot.payload).conversationState.revision == 2)
            for _ in 0..<8 {
                let racing = try command(UUID(), revision: 2, desired: true)
                async let submitted = racing.2()
                async let recovery = service.recover(
                    actorUserID: senderID,
                    request: .init(identity: racing.0, fingerprint: racing.1, action: .closeIfAbsent), now: now)
                let (submit, recover) = try await (submitted, recovery)
                #expect(recover == .receipt(submit))
                switch submit.outcome {
                case .closed: break
                case .committed: break
                case .rejected(.revisionConflict): break
                default: Issue.record("unexpected race outcome")
                }
            }
            try await sql.raw("UPDATE im.rooms SET owner_epoch=owner_epoch+1 WHERE room_id=\(bind:roomUUID)").run()
            await #expect(throws: RoomActorStateError.ownerChanged) {
                _ = try await service.recover(
                    actorUserID: senderID, request: .init(identity: a.0, fingerprint: a.1, action: .query), now: now)
            }
            // Permanent receipts cannot be mutated or deleted through ordinary SQL.
            await #expect(throws: (any Error).self) {
                try await sql.raw("DELETE FROM im.profile_operation_receipts WHERE domain='personalPreference'").run()
            }
            await #expect(throws: (any Error).self) {
                try await sql.raw("UPDATE im.profile_operation_receipts SET outcome_kind='closed' WHERE domain='personalPreference'").run()
            }
            }
        }
    }
}
private struct PreferenceTestRevision: Decodable { let value: Int64 }
private struct PreferenceTestPayloadRow: Decodable { let payload: Data }
