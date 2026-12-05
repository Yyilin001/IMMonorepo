import Foundation
import FluentKit
import IMActorContracts
import IMCore
@testable import IMServerApplication
@testable import IMServerContracts
@testable import IMServerInfrastructure
import SQLKit
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("accepted imports release policy before finalization and recover without owners or strategy tables",
          arguments: ["direct", "group"], [false, true])
    func policyForwardAcceptedRecovery(kind: String, corrupt: Bool) async throws {
        let group = kind == "group"
        try await withForwardOwnerDatabases(mode: .standard) { control, owner, controlSQL, ownerSQL, groupRoom in
            let now = Date(), profile = try forwardImportTestProfile(), limits = try MessageCommandLimits(maxUTF8Bytes: 64)
            for sql in [controlSQL, ownerSQL] {
                try await sql.raw("UPDATE im.shard_admission_pools SET valid_until=clock_timestamp()+interval '10 minutes'").run()
            }
            let room: RoomID
            if group { room = groupRoom }
            else {
                let opened = try await DirectRoomOperationTestFixture(store: PostgresDirectMessagingStore(database: owner,
                    identityReader: PostgresDirectRoomIdentityReader(database: control), projectionDelivery: SuccessfulProjectionDelivery()),
                    capacityProfile: profile, roomShardID: "room-b", now: { now }).openedIdentity(actorUserID: senderID,
                        operationID: .init(uuid: UUID()), targetUserID: .init(uuid: memberTwoUUID),
                        firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
                room = opened.roomID
            }
            let exports = try await policyFactoryExports(database: control, target: room, profile: profile, now: now)

            let owners = PostgresPolicyOwnerDirectory(journal: .init(database: control),
                dispatcher: .init(database: control, projectionDelivery: SuccessfulProjectionDelivery()))
            let policies = RoomPolicyAuthorizationService(roomDatabase: owner,
                policyOwners: owners, endpoint: "room-b", maximumRooms: 1)
            let write = PostgresRoomWriteStore(database: owner,
                strangerMessagePolicy: try .init(maximumMessagesPerWindow: 10, window: 86_400), contentReviewMode: .disabled)
                .usingControlDatabase(control).usingPolicyAuthorizations(policies)
            do {
                try await withRoomActivation(database: owner, roomID: room, shardID: "room-b") { token in
                    try await policyRecoveryRound(write: write, token: token, export: exports[0], owners: owners,
                        control: control, controlSQL: controlSQL, owner: owner, ownerSQL: ownerSQL,
                        profile: profile, limits: limits, corrupt: corrupt)
                }
                try await policies.shutdown(); await owners.shutdown()
            } catch { try? await policies.shutdown(); await owners.shutdown(); throw error }
        }
    }

    private func policyRecoveryRound(write: PostgresRoomWriteStore, token: RoomActivationToken, export: ForwardExport,
        owners: PostgresPolicyOwnerDirectory,
        control: any Database, controlSQL: any SQLDatabase, owner: any Database, ownerSQL: any SQLDatabase,
        profile: CapacityProfile, limits: MessageCommandLimits, corrupt: Bool) async throws {
        try await ownerSQL.raw("""
            CREATE FUNCTION im.test_hold_policy_forward_finalization() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                IF NEW.state='completed' THEN
                    PERFORM pg_advisory_xact_lock(965551);
                    RAISE EXCEPTION 'injected finalization failure';
                END IF;
                RETURN NEW;
            END $$
            """).run()
        try await ownerSQL.raw("""
            CREATE TRIGGER test_hold_policy_forward_finalization BEFORE UPDATE ON im.message_forward_inbox
            FOR EACH ROW EXECUTE FUNCTION im.test_hold_policy_forward_finalization()
            """).run()
        let held = PolicyRecoveryHold(), finished = PolicyRecoveryFinished()
        let holding = Task {
            try await owner.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("SELECT pg_advisory_xact_lock(965551)").run()
                let pid = try #require(try await sql.raw("SELECT pg_backend_pid()::bigint AS value").first(decoding: PolicyRecoveryCount.self)).value
                await held.wait(pid: pid)
            }
        }
        var importing: Task<ForwardImportOutcome, any Error>?
        var mutation: Task<AccountDisableOutcome, any Error>?
        do {
            try await policyRecoveryObserve { await held.pid != nil }
            let pid = try #require(await held.pid)
            let task = Task {
                let now = Date()
                return try await write.importForwardExport(export, activationToken: token, capacityProfile: profile,
                    limits: limits, identifiers: AcceptanceIDFactory().make(at: now), now: now)
            }; importing = task
            try await policyRecoveryObserve {
                try await ownerSQL.raw("SELECT count(*)::bigint AS value FROM pg_stat_activity WHERE \(bind: pid)::integer=ANY(pg_blocking_pids(pid))").first(decoding: PolicyRecoveryCount.self)?.value ?? 0 > 0
            }
            #expect(try await PostgresForwardInboxStore(database: owner).status(exportID: export.intent.exportID) == .pending(.finalization))
            let disable = try PostgresAccountDisableService(operatorPrincipal: "operator:test", policyOwners: owners)
            let changing = Task {
                let result = try await disable.disable(.init(userID: senderID, operationID: UUID(), reason: .policyEnforcement))
                await finished.mark(); return result
            }; mutation = changing
            // The accepting execution must have settled even though finalization
            // is provably blocked in an actual SQL transaction.
            try await policyRecoveryObserve { await finished.value }
            _ = try await changing.value
            #expect(try await ownerSQL.raw("SELECT count(*)::bigint AS value FROM pg_catalog.pg_class WHERE oid=to_regclass('im.room_policy_authorization_leases')").first(decoding: PolicyRecoveryCount.self)?.value == 0)
            await owners.shutdown()
            await held.release(); try await holding.value
            await #expect(throws: RoomTransactionOutcomeUnknown.self) { try await task.value }
            try await ownerSQL.raw("DROP TRIGGER test_hold_policy_forward_finalization ON im.message_forward_inbox").run()
            try await ownerSQL.raw("DROP FUNCTION im.test_hold_policy_forward_finalization()").run()
            let projectionCount = try await count("im.user_state_event_outbox", on: ownerSQL)
            let holders = try await count("pg_catalog.pg_class WHERE oid=to_regclass('im.policy_authorization_holders')", on: controlSQL)
            let hidden = ["public_user_profiles", "special_accounts", "account_disables", "user_blocks",
                "user_relationships", "user_stranger_message_preferences"]
            for sql in [controlSQL, ownerSQL] {
                for table in hidden { try await sql.raw("ALTER TABLE im.\(unsafeRaw: table) RENAME TO \(unsafeRaw: table + "_recovery_hidden")").run() }
            }
            if corrupt {
                // Explicit disposable-database corruption injection. Recovery
                // must report a missing immutable witness, never issue a send.
                try await ownerSQL.raw("DROP TRIGGER message_send_completions_immutable ON im.message_send_completions").run()
                try await ownerSQL.raw("DELETE FROM im.message_send_completions WHERE room_id=\(bind: export.intent.targetRoomID)").run()
                await #expect(throws: ForwardInboxError.corruptPersistenceState) {
                    try await owner.transaction { transaction in
                        try await RoomWriteForwardInboxPath(activationScope: .init(tokens: [token])).preflight(export: export, transaction: transaction)
                    }
                }
                #expect(try await PostgresForwardInboxStore(database: owner).status(exportID: export.intent.exportID) == .pending(.finalization))
            } else {
                let now = Date()
                let recovered = try await write.importForwardExport(export, activationToken: token, capacityProfile: profile,
                    limits: .init(maxUTF8Bytes: 1), identifiers: AcceptanceIDFactory().make(at: now), now: now)
                guard case .accepted = recovered else { throw ForwardInboxError.corruptPersistenceState }
                #expect(try await write.importForwardExport(export, activationToken: token, capacityProfile: profile,
                    limits: .init(maxUTF8Bytes: 1), identifiers: AcceptanceIDFactory().make(at: now), now: now) == recovered)
            }
            #expect(try await count("im.messages", on: ownerSQL) == 1)
            #expect(try await count("im.user_state_event_outbox", on: ownerSQL) == projectionCount)
            #expect(try await count("pg_catalog.pg_class WHERE oid=to_regclass('im.policy_authorization_holders')", on: controlSQL) == holders)
        } catch {
            await held.release(); _ = await holding.result; _ = await importing?.result; _ = await mutation?.result
            throw error
        }
    }

    private func policyRecoveryObserve(_ check: @Sendable () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while .now < deadline { if try await check() { return }; await Task.yield() }
        throw PolicyAuthorizationLifecycleError.notDrained
    }
}
private struct PolicyRecoveryCount: Decodable { let value: Int64 }
private actor PolicyRecoveryHold {
    private(set) var pid: Int64?
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait(pid: Int64) async { self.pid = pid; if !released { await withCheckedContinuation { waiter = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
private actor PolicyRecoveryFinished {
    private(set) var value = false
    func mark() { value = true }
}
