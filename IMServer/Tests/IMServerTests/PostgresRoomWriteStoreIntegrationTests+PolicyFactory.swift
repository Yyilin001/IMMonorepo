import Foundation
import FluentKit
import IMActorContracts
import IMActorRuntime
import IMCore
@testable import IMServer
@testable import IMServerApplication
@testable import IMServerContracts
@testable import IMServerInfrastructure
import SQLKit
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("remote policy state waits retain no control SQL permit while a warm room commits independently")
    func remotePolicyWaitDoesNotHoldDatabaseAdmission() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(), profile = try forwardImportTestProfile(), gate = PolicyRemotePreparationGate()
            try await sql.raw("UPDATE im.shard_admission_pools SET valid_until=clock_timestamp()+interval '10 minutes'").run()
            var seededRooms: [RoomID] = []
            for recipient in [memberTwoUUID, memberThreeUUID] {
                let room = try await DirectRoomOperationTestFixture(database: database, capacityProfile: profile,
                    roomShardID: "room-a", roomID: .init(uuid: UUID()), now: { now }).openedIdentity(actorUserID: senderID,
                        operationID: .init(uuid: UUID()), targetUserID: .init(uuid: recipient),
                        firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
                seededRooms.append(room.roomID)
            }
            let rooms = seededRooms
            let admission = DatabaseWorkAdmissionController(policy: .init(maximumForegroundWriteInFlight: 1,
                maximumInteractiveReadInFlight: 1, maximumSyncInFlight: 1,
                maximumForegroundWriteQueued: 1, maximumInteractiveReadQueued: 1,
                maximumSyncQueued: 16, timeout: .seconds(5)))
            let owners = PostgresPolicyOwnerDirectory(journal: .init(database: database, stateReadAdmission: admission),
                dispatcher: .init(database: database, projectionDelivery: SuccessfulProjectionDelivery()),
                ownsScope: { $0 != PolicyAuthorizationScope.account(memberThreeUUID).key })
            let remote = PostgresRemotePolicyOwners(clientProvider: {
                await gate.hold()
                throw PolicyAuthorizationLifecycleError.invalidTarget
            }, localOwners: owners, resolve: { _ in throw PolicyAuthorizationLifecycleError.invalidTarget })
            let policies = RoomPolicyAuthorizationService(roomDatabase: database,
                policyOwners: remote, endpoint: "room-a", maximumRooms: 2, roomPreparationAdmission: admission)
            // A fresh room registry has no installed snapshot, but can reuse
            // complete policy facts already owned by this process.
            let freshPolicies = RoomPolicyAuthorizationService(roomDatabase: database,
                policyOwners: remote, endpoint: "room-a-fresh", maximumRooms: 2, roomPreparationAdmission: admission)
            let store = PostgresMessageSendOperationStore(database: database,
                writes: PostgresRoomWriteStore(database: database,
                    strangerMessagePolicy: try .init(maximumMessagesPerWindow: 10, window: 86_400), contentReviewMode: .disabled)
                    .usingControlDatabase(database).usingPolicyAuthorizations(policies))
            @Sendable func command(_ room: RoomID) throws -> MessageSendOperationCommand {
                try .init(command: .init(roomID: room, senderUserID: senderID, clientMessageID: .init(uuid: UUID()),
                    text: "independent room", limits: .init(maxUTF8Bytes: 64)),
                    firstSubmissionDeadlineMilliseconds: UInt64(now.timeIntervalSince1970 * 1000) + 60_000)
            }
            let warmRoom = rooms[0]
            do {
                try await withRoomActivation(database: database, roomID: rooms[0]) { firstToken in
                    try await withRoomActivation(database: database, roomID: rooms[1]) { secondToken in
                        @Sendable func sendWarm() async throws {
                            let prepared = try await policies.prepareOwnerBatches(store: store, requests: [
                                .init(commands: [command(warmRoom)], token: firstToken, deadline: .now + .seconds(10))
                            ], now: Date.init)
                            let results = try await store.executeIndependentRoomTurns(prepared.map { try $0.get() },
                                capacityProfile: profile, identifiers: .init(), now: Date.init)
                            guard case .sendOperation(.receipt(let receipt))? = try results[0].get().first,
                                  case .accepted = receipt.outcome else { throw RoomWriteStoreError.corruptPersistenceState }
                        }
                        guard case .admitted = await admission.acquire(.sync, callerDeadline: .now + .seconds(5)) else {
                            throw PolicyAuthorizationLifecycleError.busy
                        }
                        let warming = Task { try await sendWarm() }
                        var permitHeld = true
                        do {
                            let deadline = ContinuousClock.now + .seconds(5)
                            while await admission.snapshot().sync.queued != 1, .now < deadline { await Task.yield() }
                            let waiting = await admission.snapshot().sync
                            try #require(waiting.queued == 1)
                            // Production registry creation must obtain its
                            // SQL permit before reaching any policy Owner.
                            #expect(await owners.pressure().owners == 0)
                            #expect(await gate.entered == false)
                            await admission.release(.sync)
                            permitHeld = false
                            try await warming.value
                        } catch {
                            if permitHeld { await admission.release(.sync) }
                            _ = await warming.result
                            throw error
                        }
                        let coldCommand = try command(rooms[1])
                        let cold = Task {
                            try await policies.prepareOwnerBatches(store: store, requests: [
                                .init(commands: [coldCommand], token: secondToken, deadline: .now + .seconds(10))
                            ], now: Date.init)
                        }
                        do {
                            let deadline = ContinuousClock.now + .seconds(5)
                            while !(await gate.entered), .now < deadline { await Task.yield() }
                            #expect(await gate.entered)
                            let waiting = await admission.snapshot().value(for: .sync)
                            #expect(waiting.inFlight == 0 && waiting.queued == 0)
                            try await withAdmittedRoomDatabaseWork(admission, workClass: .sync,
                                callerDeadline: .now + .seconds(2)) {
                                let value = try await sql.raw("SELECT 1::bigint AS value").first(decoding: PolicyFactoryCount.self)?.value
                                #expect(value == 1)
                            }
                            try await sendWarm()
                            let fresh = try await freshPolicies.prepareOwnerBatches(store: store, requests: [
                                .init(commands: [command(rooms[0])], token: firstToken, deadline: .now + .seconds(10))
                            ], now: Date.init)
                            let freshResults = try await store.executeIndependentRoomTurns(fresh.map { try $0.get() },
                                capacityProfile: profile, identifiers: .init(), now: Date.init)
                            guard case .sendOperation(.receipt(let freshReceipt))? = try freshResults[0].get().first,
                                  case .accepted = freshReceipt.outcome else { throw RoomWriteStoreError.corruptPersistenceState }
                            #expect(try await sql.raw("SELECT count(*)::bigint AS value FROM im.messages WHERE room_id=\(bind: rooms[0].uuidValue!)").first(decoding: PolicyFactoryCount.self)?.value == 3)
                            #expect(await gate.released == false)
                            await gate.release()
                            let results = try await cold.value
                            guard case .failure = results[0] else { throw RoomWriteStoreError.corruptPersistenceState }
                        } catch { await gate.release(); _ = await cold.result; throw error }
                    }
                }
                try await freshPolicies.shutdown(); try await policies.shutdown(); await owners.shutdown()
            } catch { await gate.release(); try? await freshPolicies.shutdown(); try? await policies.shutdown(); await owners.shutdown(); throw error }
        }
    }

    @Test("policy owner preparation combines rooms while isolating permanent fingerprint conflicts and invalid token bindings")
    func policyPreparationCombinesRooms() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(), profile = try forwardImportTestProfile()
            try await sql.raw("UPDATE im.shard_admission_pools SET valid_until=clock_timestamp()+interval '10 minutes'").run()
            var seededRooms: [RoomID] = []
            for recipient in [memberTwoUUID, memberThreeUUID] {
                let room = try await DirectRoomOperationTestFixture(database: database, capacityProfile: profile,
                    roomShardID: "room-a", roomID: .init(uuid: UUID()), now: { now }).openedIdentity(actorUserID: senderID,
                        operationID: .init(uuid: UUID()), targetUserID: .init(uuid: recipient),
                        firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
                seededRooms.append(room.roomID)
            }

            let rooms = seededRooms
            let owners = PostgresPolicyOwnerDirectory(journal: .init(database: database),
                dispatcher: .init(database: database, projectionDelivery: SuccessfulProjectionDelivery()))
            let policies = RoomPolicyAuthorizationService(roomDatabase: database,
                policyOwners: owners, endpoint: "room-a", maximumRooms: 2)
            let store = PostgresMessageSendOperationStore(database: database,
                writes: PostgresRoomWriteStore(database: database,
                    strangerMessagePolicy: try .init(maximumMessagesPerWindow: 10, window: 86_400), contentReviewMode: .disabled)
                    .usingControlDatabase(database).usingPolicyAuthorizations(policies))
            let operation = ClientMessageID(uuid: UUID()), expiry = UInt64(now.timeIntervalSince1970 * 1000) + 60_000
            @Sendable func command(_ room: RoomID, _ operation: ClientMessageID, _ text: String) throws -> MessageSendOperationCommand {
                try .init(command: .init(roomID: room, senderUserID: senderID, clientMessageID: operation,
                    text: text, limits: .init(maxUTF8Bytes: 64)), firstSubmissionDeadlineMilliseconds: expiry)
            }
            do {
                try await withRoomActivation(database: database, roomID: rooms[0]) { firstToken in
                    try await withRoomActivation(database: database, roomID: rooms[1]) { secondToken in
                        let first = try command(rooms[0], operation, "first room"), second = try command(rooms[1], operation, "second room")
                        let prepared = try await policies.prepareOwnerBatches(store: store, requests: [
                            .init(commands: [first], token: firstToken, deadline: .now + .seconds(5)),
                            .init(commands: [second], token: secondToken, deadline: .now + .seconds(5))
                        ], now: Date.init)
                        let accepted = try await store.executeIndependentRoomTurns(prepared.map { try $0.get() },
                            capacityProfile: profile, identifiers: .init(), now: Date.init)
                        for result in accepted {
                            guard case .sendOperation(.receipt(let receipt))? = try result.get().first,
                                  case .accepted = receipt.outcome else { throw RoomWriteStoreError.corruptPersistenceState }
                        }
                        let changed = try command(rooms[1], operation, "changed content")
                        let fresh = try command(rooms[1], .init(uuid: UUID()), "healthy neighbour")
                        let mixed = try await policies.prepareOwnerBatches(store: store, requests: [
                            .init(commands: [first], token: firstToken, deadline: .now + .seconds(5)),
                            .init(commands: [changed, fresh], token: secondToken, deadline: .now + .seconds(5)),
                            .init(commands: [first], token: secondToken, deadline: .now + .seconds(5))
                        ], now: Date.init)
                        guard case .failure(let error) = mixed[2], error as? RoomCallFailure == .notAccepted(.invalidRequest) else {
                            throw RoomWriteStoreError.corruptPersistenceState
                        }
                        let result = try await store.executeIndependentRoomTurns(mixed.prefix(2).map { try $0.get() },
                            capacityProfile: profile, identifiers: .init(), now: Date.init)
                        #expect(try result[0].get() == accepted[0].get())
                        let secondResults = try result[1].get()
                        #expect(secondResults[0] == .sendOperation(.fingerprintConflict))
                        guard case .sendOperation(.receipt(let receipt)) = secondResults[1], case .accepted = receipt.outcome else {
                            throw RoomWriteStoreError.corruptPersistenceState
                        }
                        #expect(try await sql.raw("SELECT count(*)::bigint AS value FROM pg_catalog.pg_class WHERE oid=to_regclass('im.direct_authorization_intents')").first(decoding: PolicyFactoryCount.self)?.value == 0)
                        #expect(try await sql.raw("SELECT count(*)::bigint AS value FROM im.messages").first(decoding: PolicyFactoryCount.self)?.value == 3)
                    }
                }
                try await policies.shutdown(); await owners.shutdown()
            } catch { try? await policies.shutdown(); await owners.shutdown(); throw error }
        }
    }

    @Test("production room factory isolates group account policy from pair changes and retires authorization", arguments: [false, true])
    func policyAuthorizationFactoryAcceptance(group: Bool) async throws {
        try await withForwardOwnerDatabases(mode: .standard) { control, owner, controlSQL, ownerSQL, groupRoom in
            let profile = try forwardImportTestProfile(), now = Date()
            try await ownerSQL.raw("UPDATE im.shard_admission_pools SET valid_until=clock_timestamp()+interval '10 minutes'").run()
            let roomID: RoomID
            if group { roomID = groupRoom }
            else {
            let room = try await DirectRoomOperationTestFixture(store: PostgresDirectMessagingStore(database: owner,
                identityReader: PostgresDirectRoomIdentityReader(database: control), projectionDelivery: SuccessfulProjectionDelivery()),
                capacityProfile: profile, roomShardID: "room-b", now: { now }).openedIdentity(actorUserID: senderID,
                    operationID: .init(uuid: UUID()), targetUserID: .init(uuid: memberTwoUUID),
                    firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
            roomID = room.roomID
            }
            try await controlSQL.raw("UPDATE im.shard_admission_pools SET valid_until=clock_timestamp()+interval '10 minutes'").run()
            let exports = try await policyFactoryExports(database: control, target: roomID, profile: profile, now: now)

            let coldAdmission = DatabaseWorkAdmissionController(policy: .init(maximumForegroundWriteInFlight: 1,
                maximumInteractiveReadInFlight: 1, maximumSyncInFlight: 1,
                maximumForegroundWriteQueued: 1, maximumInteractiveReadQueued: 1,
                maximumSyncQueued: 2, timeout: .seconds(2)))
            let coldMetrics = SendOperationBatchMetrics()
            let policyOwners = PostgresPolicyOwnerDirectory(journal: .init(database: control, stateReadAdmission: coldAdmission, stateMetrics: coldMetrics),
                dispatcher: .init(database: control, projectionDelivery: SuccessfulProjectionDelivery()))
            let policies = RoomPolicyAuthorizationService(roomDatabase: owner,
                policyOwners: policyOwners, endpoint: "room-b", maximumRooms: 1,
                sendOperationMetrics: coldMetrics)
            let writes = PostgresRoomWriteStore(database: owner,
                strangerMessagePolicy: try .init(maximumMessagesPerWindow: 10, window: 86_400), contentReviewMode: .disabled)
                .usingControlDatabase(control)
            let baseResources = try RoomServerOwnerResources(database: owner, initializationDatabase: owner, sendDatabase: try fixtureMessageWriteDatabase(owner, capacity: 1), writes: writes, membershipIdentities: PostgresMembershipIdentitySnapshotValidator(database: owner),
                invitationIdentities: PostgresGroupInvitationIdentityReader(database: owner),
                invitationSecretIssuer: .init(rawKey: Data(repeating: 0x73, count: 32)),
                receiptProjectionDelivery: SuccessfulProjectionDelivery(), capacityProfile: profile,
                messageLimits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64,
                contentReviewMode: .disabled, queryBatchConfiguration: .init())
            #expect(throws: ActorContractError.invalidConfiguration("room policy authorization required")) {
                try RoomServerActivationFactory(shardID: "room-b", resources: baseResources, safetyActorUserID: senderID)
            }
            let resources = try baseResources.usingPolicyAuthorizations(policies)
            let identity = ActorHostIdentity(hostID: .init(uuid: UUID()), incarnationID: UUID())
            try await withTestRoomCoreAdmission(host: identity, shardID: "room-b") { nativeControl in
            let placement = try await nativeControl.acquire(identity, shard: "room-b")
            let factory = try RoomServerActivationFactory(shardID: "room-b", resources: resources, safetyActorUserID: senderID).runtimeFactory()
            let configuration = try RoomRuntimeConfiguration()
            let host = RoomActivationHost<RoomRequest, RoomResponse>(identity: identity,
                placement: placement.routing, configuration: configuration, budget: .init(configuration: configuration),
                classify: { $0.turnSchedulingClass }, factory: factory)
            await host.start()
            do {
                guard case .ready(let token) = try await host.activate(roomID: roomID,
                    owner: .init(shardID: "room-b", epoch: 0), deadline: .now + .seconds(10)) else {
                    throw RoomCallFailure.notAccepted(.notReady)
                }
                func request(_ text: String) throws -> RoomRequest {
                    .messaging(.sendOperation(try .init(command: .init(roomID: roomID, senderUserID: senderID,
                        clientMessageID: .init(uuid: UUID()), text: text, limits: .init(maxUTF8Bytes: 64)),
                        firstSubmissionDeadlineMilliseconds: UInt64(Date().timeIntervalSince1970 * 1000) + 60_000)))
                }
                let first = try request("factory policy accepted")
                let accepted = try await host.invoke(token: token, request: first, deadline: .now + .seconds(10))
                guard case .messaging(.sendOperation(.receipt(let receipt))) = accepted, case .accepted = receipt.outcome else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                let encodedForwards = try exports.map { value in
                    try RoomRequest.forward(.importExport(ActorForwardExportWire(domain: value)))
                }
                let roomCommandUsage = try await ownerSQL.raw("SELECT command_window_used AS value FROM im.room_admission WHERE room_id=\(bind: roomID.uuidValue!)").first(decoding: PolicyFactoryCount.self)?.value
                let shardCommandUsage = try await ownerSQL.raw("SELECT command_window_used AS value FROM im.shard_admission_pools WHERE room_shard_id='room-b'").first(decoding: PolicyFactoryCount.self)?.value
                #expect(roomCommandUsage == 0)
                #expect(shardCommandUsage == 0)
                #expect(await coldAdmission.snapshot().sync.admittedRequests == (group ? 1 : 2))
                #expect(await coldAdmission.snapshot().syncInFlight == 0)
                let firstForward = try await withAdmittedRoomDatabaseWork(coldAdmission, workClass: .sync,
                    callerDeadline: .now + .seconds(10)) {
                    #expect(await coldAdmission.snapshot().syncInFlight == 1)
                    // Occupy all control preparation capacity. This warm
                    // room must still forward using its cached facts.
                    return try await host.invoke(token: token, request: encodedForwards[0], deadline: .now + .seconds(10))
                }
                guard case .forward(.imported(.accepted)) = firstForward else { throw PolicyFactoryForwardError.unexpectedForward(firstForward) }
                let social = PostgresSocialRelationshipStore(database: control, projectionDelivery: SuccessfulProjectionDelivery(), policyOwners: policyOwners)
                let block = try await social.freezeSocialFixture(actorUserID: senderID, targetUserID: .init(uuid: memberTwoUUID),
                    operation: .userBlock(.init(uuid: UUID())), action: .userBlock(.block), now: Date())
                _ = try await social.submitSocialOperation(block)
                if group {
                    let preferences = PostgresAccountPreferenceOperationStore(database: control,
                        projectionDelivery: SuccessfulProjectionDelivery(), policyOwners: policyOwners)
                    let preference = try await preferences.freezePreferenceFixture(owner: senderID,
                        operation: .strangerMessagePreference(.init(uuid: UUID())), value: .strangerMessage(.deny), now: Date())
                    _ = try await preferences.submit(preference, now: Date())
                    #expect(try await policyOwners.cachedSnapshots(scopes: [.account(senderUUID)])?.first?.version == 1)
                    #expect(try await controlSQL.raw("SELECT revision AS value FROM im.policy_authorization_scopes WHERE scope_key=\(bind: PolicyAuthorizationScope.stranger(senderUUID).key)").first(decoding: PolicyFactoryCount.self)?.value == 2)
                    #expect(try await controlSQL.raw("SELECT count(*)::bigint AS value FROM pg_catalog.pg_class WHERE oid=to_regclass('im.policy_authorization_holders')").first(decoding: PolicyFactoryCount.self)?.value == 0)
                    let hidden = ["public_user_profiles", "special_accounts", "account_disables", "user_blocks",
                        "user_relationships", "user_stranger_message_preferences"]
                    for sql in [controlSQL, ownerSQL] {
                        for table in hidden {
                            try await sql.raw("ALTER TABLE im.\(unsafeRaw: table) RENAME TO \(unsafeRaw: table + "_group_hidden")").run()
                        }
                    }
                    let warmRequest = try request("group ignores pair block")
                    let unaffected = try await withAdmittedRoomDatabaseWork(coldAdmission, workClass: .sync,
                        callerDeadline: .now + .seconds(10)) {
                        #expect(await coldAdmission.snapshot().syncInFlight == 1)
                        return try await host.invoke(token: token, request: warmRequest, deadline: .now + .seconds(10))
                    }
                    guard case .messaging(.sendOperation(.receipt(let value))) = unaffected,
                          case .accepted = value.outcome else { throw RoomWriteStoreError.corruptPersistenceState }
                    let groupForward = try await host.invoke(token: token, request: encodedForwards[1], deadline: .now + .seconds(10))
                    guard case .forward(.imported(.accepted)) = groupForward else { throw PolicyFactoryForwardError.cachedImport }
                    #expect(try await controlSQL.raw("SELECT count(*)::bigint AS value FROM pg_catalog.pg_class WHERE oid=to_regclass('im.policy_authorization_holders')").first(decoding: PolicyFactoryCount.self)?.value == 0)
                    try await ownerSQL.raw("UPDATE im.room_memberships SET left_revision=0 WHERE room_id=\(bind: roomID.uuidValue!) AND user_id=\(bind: senderUUID)").run()
                    let nonmember = try await host.invoke(token: token,
                        request: request("former member denied"), deadline: .now + .seconds(10))
                    guard case .messaging(.sendOperation(.receipt(let nonmemberReceipt))) = nonmember,
                          nonmemberReceipt.outcome == .rejected(.permissionDenied) else { throw RoomWriteStoreError.corruptPersistenceState }
                    try await ownerSQL.raw("UPDATE im.room_memberships SET left_revision=NULL WHERE room_id=\(bind: roomID.uuidValue!) AND user_id=\(bind: senderUUID)").run()
                    try await ownerSQL.raw("""
                        INSERT INTO im.room_member_mutes(room_id,user_id,mute_until,actor_user_id,operation_id,created_at)
                        VALUES (\(bind: roomID.uuidValue!),\(bind: senderUUID),clock_timestamp()+interval '1 minute',\(bind: memberTwoUUID),\(bind: UUID()),clock_timestamp())
                        """).run()
                    let muted = try await host.invoke(token: token,
                        request: request("muted member denied"), deadline: .now + .seconds(10))
                    guard case .messaging(.sendOperation(.receipt(let muteReceipt))) = muted,
                          muteReceipt.outcome == .rejected(.permissionDenied) else { throw RoomWriteStoreError.corruptPersistenceState }
                    try await ownerSQL.raw("DELETE FROM im.room_member_mutes WHERE room_id=\(bind: roomID.uuidValue!)").run()
                    for sql in [controlSQL, ownerSQL] {
                        for table in hidden {
                            try await sql.raw("ALTER TABLE im.\(unsafeRaw: table + "_group_hidden") RENAME TO \(unsafeRaw: table)").run()
                        }
                    }
                    let disable = try PostgresAccountDisableService(operatorPrincipal: "operator:test", policyOwners: policyOwners)
                    _ = try await disable.disable(.init(userID: senderID, operationID: UUID(), reason: .policyEnforcement))
                }
                let rejectedForward = try await host.invoke(token: token, request: encodedForwards[group ? 2 : 1], deadline: .now + .seconds(10))
                guard case .forward(.imported(.rejected(let code))) = rejectedForward,
                      code == (group ? "FORBIDDEN" : "DIRECT_MESSAGE_RESTRICTED") else {
                    throw PolicyFactoryForwardError.deniedImport
                }
                #expect(try await host.invoke(token: token, request: encodedForwards[0], deadline: .now + .seconds(10)) == firstForward)
                let denied = try await host.invoke(token: token, request: request("factory policy denied"),
                    deadline: .now + .seconds(10))
                guard case .messaging(.sendOperation(.receipt(let denial))) = denied,
                      denial.outcome == .rejected(group ? .permissionDenied : .directPolicyDenied) else { throw RoomWriteStoreError.corruptPersistenceState }
                #expect(try await host.invoke(token: token, request: first, deadline: .now + .seconds(10)) == accepted)
                #expect(try await controlSQL.raw("SELECT count(*)::bigint AS value FROM pg_catalog.pg_class WHERE oid=to_regclass('im.direct_authorization_intents')").first(decoding: PolicyFactoryCount.self)?.value == 0)
                #expect(try await ownerSQL.raw("SELECT count(*)::bigint AS value FROM pg_catalog.pg_class WHERE oid=to_regclass('im.direct_authorization_receipts')").first(decoding: PolicyFactoryCount.self)?.value == 0)
                #expect(try await ownerSQL.raw("SELECT count(*)::bigint AS value FROM im.messages WHERE room_id=\(bind: roomID.uuidValue!)").first(decoding: PolicyFactoryCount.self)?.value == (group ? 4 : 2))
                let coldDrained = await coldAdmission.snapshot()
                #expect(coldDrained.syncInFlight == 0 && coldDrained.syncQueued == 0)
                let sample = try #require(coldMetrics.sendOperationBatchMetricsSnapshot().stages[.policyOwnerState])
                #expect(sample.count > 0 && sample.inFlight == 0 && sample.totalMilliseconds > 0)
                let proof = try #require(await host.stop(deadline: .now + .seconds(30)).proof)
                try await placement.release(after: proof)
                #expect(try await ownerSQL.raw("SELECT count(*)::bigint AS value FROM pg_catalog.pg_class WHERE oid=to_regclass('im.room_policy_authorization_leases')").first(decoding: PolicyFactoryCount.self)?.value == 0)
                await resources.shutdownDurableSendOperations()
                await policyOwners.shutdown()
            } catch {
                let proof = try #require(await host.stop(deadline: .now + .seconds(30)).proof)
                try await placement.release(after: proof)
                await resources.shutdownDurableSendOperations()
                await policyOwners.shutdown(); throw error
            }
            }
        }
    }
    func policyFactoryExports(database: any Database, target: RoomID, profile: CapacityProfile, now: Date) async throws -> [ForwardExport] {
        let sourceRoom = RoomID(uuid: roomUUID)
        let write = PostgresRoomWriteStore(database: database,
            strangerMessagePolicy: try .init(maximumMessagesPerWindow: 10, window: 86_400), contentReviewMode: .disabled)
        let command = try SendMessageCommand(roomID: sourceRoom, senderUserID: senderID,
            clientMessageID: .init(uuid: UUID()), text: "forward source", limits: .init(maxUTF8Bytes: 64))
        let identifiers = try AcceptanceIDFactory().make(at: now)
        let sourceRoute = try RoomShardRoute(shardID: "room-a", epoch: 0)
        let targetRoute = try RoomShardRoute(shardID: "room-b", epoch: 0)
        let owners = PostgresPolicyOwnerDirectory(journal: .init(database: database),
            dispatcher: .init(database: database, projectionDelivery: SuccessfulProjectionDelivery()))
        let host = PostgresRoomPolicyAuthorizationDirectory(database: database, endpoint: "source-fixture", maximumRooms: 1,
            currentLoader: { _, sender, _, _ in
                try .account(sender: sender, snapshots: await owners.registrationSnapshots(scopes: [.account(sender)]))
            })
        let values: [ForwardExport]
        do {
            values = try await withRoomActivation(database: database, roomID: sourceRoom) { token in
            let runtime = try await host.registry(token: token).runtime(sender: senderUUID, token: token)
            let scoped = write.usingActivationScope(try .init(tokens: [token]))
            let outcome = try await runtime.execute(command: command, callerDeadline: .now + .seconds(5)) { execution in
                try await scoped.usingPolicyExecution(execution).accept(command: command,
                    capacityProfile: profile, identifiers: identifiers, now: now)
            }
            guard case .accepted(let receipt) = outcome else { throw PolicyFactoryForwardError.sourceAccept }
            let reference = try ForwardMessageReference(roomID: sourceRoom, messageID: receipt.messageID, revision: .init(1))
            let exporter = try PostgresForwardExportStore(database: database).usingActivationToken(token)
            var values: [ForwardExport] = []
            for _ in 0..<3 {
                let outcome = try await exporter.prepareForDelivery(actorUserID: senderID, operationID: .init(uuid: UUID()),
                    source: reference, sourceRoute: sourceRoute, targetRoomID: target, targetRoute: targetRoute, now: now)
                guard case .export(let value) = outcome else { throw ForwardExportError.corruptPersistenceState }
                values.append(value)
            }
            return values
            }
        } catch {
            await owners.shutdown()
            throw error
        }
        await owners.shutdown()
        return values
    }
}
private struct PolicyFactoryCount: Decodable { let value: Int64 }
private enum PolicyFactoryForwardError: Error {
    case sourceAccept, cachedImport, deniedImport
    case unexpectedForward(RoomResponse)
}
private actor PolicyRemotePreparationGate {
    private(set) var entered = false
    private(set) var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
