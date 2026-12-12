@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMActorContracts
import IMActorRuntime
import IMServerGateway
import IMCore
@testable import IMServer
@testable import IMServerInfrastructure
import SQLKit
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("shards on one Core share a delivery generation when another room repeatedly unsubscribes",
          .enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func colocatedFactoriesShareDeliverySessions() async throws {
        try await withSeededRoom { database, _ in
            func owner(_ shard: String) throws -> RoomServerOwnerResources {
                try RoomServerOwnerResources(database: database, initializationDatabase: database,
                    sendDatabase: fixtureMessageWriteDatabase(database, capacity: 1),
                    writes: PostgresRoomWriteStore(database: database, contentReviewMode: .disabled),
                    membershipIdentities: PostgresMembershipIdentitySnapshotValidator(database: database),
                    invitationIdentities: PostgresGroupInvitationIdentityReader(database: database),
                    invitationSecretIssuer: .init(rawKey: Data(repeating: 0x73, count: 32)),
                    receiptProjectionDelivery: ActorFactoryProjectionDelivery(), capacityProfile: forwardImportTestProfile(),
                    messageLimits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64,
                    contentReviewMode: .disabled, queryBatchConfiguration: .init())
                    .usingFixturePolicyAuthorizations(endpoint: shard)
            }
            let resources = try ["room-a": owner("room-a"), "room-b": owner("room-b")]
            let factories = try RoomServerActivationFactories(resources: resources, safetyActorUserID: nil)
            let authority = GatewayRoomSubscriptionAuthority()
            let ingress = GatewayRoomSubscriptionIngress(authority: authority, offerEvent: { _, _ in }, offerHead: { _, _ in })
            try await factories.configureRoomSubscriptionDelivery(sendBatch: { _, _, _ in
                throw RoomCallFailure.notAccepted(.unavailable)
            }, sendPulse: { pulse, _, _ in
                await ingress.applyDeliverySession(pulse, authenticatedServiceID: "owner")
            }, hostReady: { true }, invalidations: AsyncStream { $0.finish() }, maximumCalls: 1)
            do {
                let first = try #require(factories.byShard["room-a"]?.deliverySessions)
                let second = try #require(factories.byShard["room-b"]?.deliverySessions)
                let host = ActorHostIdentity(hostID: try .init("core"), incarnationID: UUID())
                let gateway = GatewayRealtimeDescriptor(identity: .init(nodeID: "gateway", serviceID: "gateway", incarnationID: UUID()),
                    endpointReference: Data([1]), address: "127.0.0.1", port: 9000)
                let a = RoomActivationToken(roomID: .init(uuid: UUID()), owner: try .init(shardID: "room-a", epoch: 0),
                    activationEpoch: try .init(1), host: host)
                let b = RoomActivationToken(roomID: .init(uuid: UUID()), owner: try .init(shardID: "room-b", epoch: 0),
                    activationEpoch: try .init(1), host: host)
                let initial = try await first.retain(activation: a, gateway: gateway)
                let held = try await second.retain(activation: b, gateway: gateway)
                #expect(initial == held)
                let fence = RoomSubscriptionFence(activation: b, subscriptionID: UUID(), generation: 1, baselineSequence: 0)
                try #require(await ingress.install(fence: fence, sourceShardID: b.owner.shardID, serviceID: "owner", session: held))
                try #require(await ingress.applyRoomSubscription(.init(fence: fence, deliverySequence: 1, authorizationSequence: 1,
                    payload: .baseline(members: [.init(userID: senderID, memberRevision: 0)])),
                    authenticatedServiceID: "owner", sourceShardID: b.owner.shardID) == .appliedThrough(1))
                for sequence in UInt64(2)...6 {
                    #expect(try await first.retain(activation: a, gateway: gateway) == held)
                    await first.release(activation: a, gateway: gateway.identity)
                    #expect(await ingress.applyRoomSubscription(.init(fence: fence, deliverySequence: sequence,
                        authorizationSequence: 1, payload: .head(highWatermark: sequence)),
                        authenticatedServiceID: "owner", sourceShardID: b.owner.shardID) == .appliedThrough(sequence))
                }
                await second.release(activation: b, gateway: gateway.identity)
                #expect(authority.sessionGate(held, serviceID: "owner")?.isReady() == false)
                let successor = try await first.retain(activation: a, gateway: gateway)
                #expect(successor.generation > held.generation)
                #expect(try await second.retain(activation: b, gateway: gateway) == successor)
            } catch {
                await factories.shutdownRoomSubscriptionDelivery()
                await authority.shutdown()
                for resource in resources.values { await resource.shutdownDurableSendOperations() }
                throw error
            }
            await factories.shutdownRoomSubscriptionDelivery()
            await authority.shutdown()
            for resource in resources.values { await resource.shutdownDurableSendOperations() }
        }
    }

    @Test("concrete room factory sends, reads and recovers the same operation after retirement",
          .enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func actorFactoryRestoresSendAndQueries() async throws {
        try await withSeededRoom { database, sql in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            // The generic write fixture predates recovery's positive membership
            // generation contract. Seed the current creation invariant here.
            try await sql.raw("UPDATE im.rooms SET membership_revision = 1").run()
            try await sql.raw("UPDATE im.room_memberships SET joined_revision = 1").run()
            // Restoration must use its own budget rather than the foreground gate.
            let initializationDatabase = try EventLoopBalancedDatabase(databases: [database], loanPolicy: .init(
                maximumConnections: 1, reservedRenewalConnections: 0,
                maximumQueued: 16, maximumWait: .seconds(5)))
            let database = try EventLoopBalancedDatabase(databases: [database], loanPolicy: .init(
                maximumConnections: 11, reservedRenewalConnections: 2,
                maximumQueued: 16, maximumWait: .seconds(5)))
            // Match the factory's declared review policy. The generic test
            // convenience initializer enables review and forces scalar fallback.
            let writes = PostgresRoomWriteStore(database: database, contentReviewMode: .disabled)
            let admission = DatabaseWorkAdmissionController(policy: .init(
                maximumForegroundWriteInFlight: 1, maximumInteractiveReadInFlight: 1,
                maximumSyncInFlight: 1, maximumForegroundWriteQueued: 2,
                maximumInteractiveReadQueued: 2, maximumSyncQueued: 1,
                timeout: .seconds(1)))
            let sendDatabase = try fixtureMessageWriteDatabase(database, capacity: 1)
            let ownerResources = try RoomServerOwnerResources(database: database, initializationDatabase: initializationDatabase, sendDatabase: sendDatabase, writes: writes,
                membershipIdentities: PostgresMembershipIdentitySnapshotValidator(database: database),
                invitationIdentities: PostgresGroupInvitationIdentityReader(database: database),
                invitationSecretIssuer: try .init(rawKey: Data(repeating: 0x73, count: 32)),
                receiptProjectionDelivery: ActorFactoryProjectionDelivery(), capacityProfile: forwardImportTestProfile(),
                messageLimits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64,
                contentReviewMode: .disabled, queryBatchConfiguration: .init(),
                databaseWorkAdmission: admission)
            let factory = try RoomServerActivationFactory(shardID: "room-a", resources: ownerResources.usingFixturePolicyAuthorizations(endpoint: "room-a"),
                safetyActorUserID: senderID, now: { now }).runtimeFactory()
            let configuration = try RoomRuntimeConfiguration()
            let owner = try RoomDataOwner(shardID: "room-a", epoch: 0)
            let firstIdentity = ActorHostIdentity(hostID: try .init("factory-host"), incarnationID: UUID())
            let foreignToken = try RoomActivationToken(roomID: roomID, owner: .init(shardID: "foreign", epoch: 0),
                activationEpoch: .init(1), host: firstIdentity)
            let recover = try #require(factory.recoveryBatch)
            let wrongRoom = await recover([.init(token: foreignToken,
                query: .init(roomID: roomID, actorUserID: senderID, kind: .state), deadline: .now + .seconds(1))])
            guard case .rolledBack(.invalidRequest) = wrongRoom else {
                Issue.record("A foreign shard token reached room recovery"); return
            }
            let nextIdentity = ActorHostIdentity(hostID: firstIdentity.hostID, incarnationID: UUID())
            try await withTestRoomCoreAdmission(host: firstIdentity, shardID: owner.shardID) { control in
            let firstPlacement = try await control.acquire(firstIdentity, shard: owner.shardID)
            let first = RoomActivationHost<RoomRequest, RoomResponse>(identity: firstIdentity,
                placement: firstPlacement.routing, configuration: configuration, budget: .init(configuration: configuration),
                classify: { $0.turnSchedulingClass }, factory: factory)
            var next: RoomActivationHost<RoomRequest, RoomResponse>?
            await first.start()
            do {
                guard case .ready(let token) = try await first.activate(roomID: roomID, owner: owner,
                    deadline: .now + .seconds(10)) else { throw RoomCallFailure.notAccepted(.notReady) }
                #expect(initializationDatabase.loanMetricsSnapshot().classes[.ordinary]?.granted == 1)
                #expect(database.loanMetricsSnapshot().classes[.activation]?.granted == 0)
                #expect(database.loanMetricsSnapshot().classes[.ordinary]?.granted == 0)
                let staleDataOwner = try RoomDataOwner(shardID: "room-a", epoch: 1)
                let staleToken = RoomActivationToken(roomID: roomID, owner: staleDataOwner,
                    activationEpoch: try .init(1), host: .init(hostID: .init(uuid: UUID()), incarnationID: UUID()))
                await #expect(throws: RoomOwnerFenceError.ownerChanged) {
                    try await restoreRoomSendInitialization(database: database, token: staleToken)
                }
                let command = try MessageSendOperationCommand(command: .init(roomID: roomID, senderUserID: senderID,
                    clientMessageID: .init(uuid: UUID()), text: "factory send", limits: .init(maxUTF8Bytes: 64)),
                    firstSubmissionDeadlineMilliseconds: UInt64(now.timeIntervalSince1970 * 1000) + 600_000)
                let request = RoomRequest.messaging(.sendOperation(command))
                let bytes = try request
                let response = try await first.invoke(token: token, request: bytes,
                    deadline: .now + .seconds(10))
                guard case .messaging(.sendOperation(.receipt(let originalProof))) = response,
                      case .accepted(let receipt) = originalProof.outcome else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                let sendAdmission = await admission.snapshot()
                #expect(sendAdmission.foregroundWrite.admittedRequests == 0)
                #expect(sendAdmission.foregroundWrite.inFlight == 0)
                let durableMetrics = ownerResources.sendOperationMetrics.sendOperationBatchMetricsSnapshot()
                #expect(durableMetrics.attemptedBatches == 1 && durableMetrics.committedCommands == 1)
                #expect(durableMetrics.inFlightBatches == 0)
                // Actor lifetime and prepared authorization replace the former
                // standalone owner fence.
                for source in [RoomSQLContinuationSource.durableFenceRooms] {
                    #expect(durableMetrics.sqlContinuations[source]?.settledToResumedCount == 0)
                }
                let read = try ActorRecordReadReceiptWire(roomID: roomID, actorUserID: senderID,
                    operationID: .init(uuid: UUID()), readThroughRoomSequence: receipt.roomSequence)
                let recorded = try await first.invoke(token: token,
                    request: RoomRequest.receipt(.record(read)),
                    deadline: .now + .seconds(10))
                guard case .receipt(.record(.recorded(let readReceipt))) = recorded else {
                    throw ReadReceiptStoreError.corruptPersistenceState
                }
                #expect(readReceipt.readThroughRoomSequence == receipt.roomSequence)
                let query = RoomRequest.recovery(.init(roomID: roomID, actorUserID: senderID, kind: .state))
                let state = try await first.invoke(token: token, request: query,
                    deadline: .now + .seconds(10))
                guard case .recovery(.state(.state(let value))) = state else {
                    throw RoomRecoveryReadError.corruptPersistence
                }
                #expect(value.roomID == roomID)

                let denied = RoomRequest.roomLog(.subscribe(.init(roomID: roomID, actorUserID: .init(uuid: UUID()))))
                let denial = try await first.invoke(token: token, request: denied,
                    deadline: .now + .seconds(10))
                #expect(denial == .roomLog(.failure(.actorNotMember)))
                // An Account-style direct invoke has no Gateway permit. The
                // physical Host still admits its recovery and room-log SQL.
                // Message sends use physical write capacity directly.
                let admissionSnapshot = await admission.snapshot()
                #expect(admissionSnapshot.foregroundWrite.admittedRequests == 1)
                #expect(admissionSnapshot.interactiveRead.admittedRequests == 2)
                #expect(admissionSnapshot.interactiveRead.inFlight == 0)
                let drained = await first.stop(deadline: .now + .seconds(10))
                #expect(drained.completed)
                try await firstPlacement.release(after: try #require(drained.proof))
                let nextPlacement = try await control.acquire(nextIdentity, shard: owner.shardID)
                let successor = RoomActivationHost<RoomRequest, RoomResponse>(identity: nextIdentity,
                    placement: nextPlacement.routing, configuration: configuration, budget: .init(configuration: configuration),
                    classify: { $0.turnSchedulingClass }, factory: factory)
                next = successor
                await successor.start()
                guard case .ready(let replacement) = try await successor.activate(roomID: roomID, owner: owner,
                    deadline: .now + .seconds(10)) else { throw RoomCallFailure.notAccepted(.notReady) }
                #expect(replacement.activationEpoch.rawValue > token.activationEpoch.rawValue)
                let repeated = try await successor.invoke(token: replacement, request: bytes,
                    deadline: .now + .seconds(10))
                guard case .messaging(.sendOperation(.receipt(let replay))) = repeated,
                      case .accepted(let recovered) = replay.outcome else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                #expect(replay == originalProof)
                #expect(recovered.messageID == receipt.messageID)
                #expect(try await count("im.messages", on: sql) == 1)
                #expect(await successor.stop(deadline: .now + .seconds(10)).completed)
                await ownerResources.shutdownDurableSendOperations()
                let loans = database.loanMetricsSnapshot()
                #expect((loans.classes[.activation]?.granted ?? 0) == 0)
                #expect((loans.classes[.ordinary]?.granted ?? 0) > 0)
                #expect(loans.classes.values.allSatisfy { $0.inFlight == 0 && $0.queued == 0 })
                for source in [DatabaseLoanSource.groupEventSubscribe, .roomRecovery] {
                    let observed = try #require(loans.observations[source])
                    #expect(observed.actualHeldCount > 0)
                    #expect((observed.stages[.sql]?.count ?? 0) > 0)
                    #expect(observed.stages.values.allSatisfy { $0.active == 0 })
                }
                let initializationLoans = initializationDatabase.loanMetricsSnapshot()
                #expect(initializationLoans.classes[.ordinary]?.granted == 2)
                #expect(initializationLoans.classes.values.allSatisfy { $0.inFlight == 0 && $0.queued == 0 })
                let restoration = try #require(initializationLoans.observations[.lifecycle])
                #expect(restoration.sqlPhases[.other]?.count == 2)
                #expect(restoration.sqlPhases[.transactionControl]?.count == 0)
                let messageLoans = sendDatabase.loanMetricsSnapshot()
                #expect(messageLoans.classes.values.allSatisfy { $0.inFlight == 0 && $0.queued == 0 })
                let messageWork = try #require(messageLoans.observations[.durableOwner])
                #expect(messageWork.actualHeldCount > 0 && (messageWork.stages[.sql]?.count ?? 0) > 0)
                #expect((loans.observations[.groupEventSubscribe]?.sqlPhases[.fence]?.count ?? 0) > 0)
                #expect((loans.observations[.groupEventSubscribe]?.sqlPhases[.readBody]?.count ?? 0) > 0)
                let sqlContinuations = ownerResources.sendOperationMetrics.sendOperationBatchMetricsSnapshot().sqlContinuations
                #expect((sqlContinuations[.scalarFenceRooms]?.settledToResumedCount ?? 0) > 0)
                #expect(sqlContinuations.values.allSatisfy { $0.settledNotResumed == 0 && $0.resumedNotDispatched == 0 })
                await database.shutdownLoans()
                await initializationDatabase.shutdownLoans()
            } catch {
                _ = await first.stop(deadline: .now + .seconds(10))
                _ = await next?.stop(deadline: .now + .seconds(10))
                await ownerResources.shutdownDurableSendOperations()
                await database.shutdownLoans()
                await initializationDatabase.shutdownLoans()
                throw error
            }
            }
        }
    }

    @Test("control route selects the physical owner for an Actor-hosted send")
    func actorSendUsesSelectedRemoteOwner() async throws {
        try await withForwardOwnerDatabases(mode: .standard) {
            control, ownerDatabase, controlSQL, ownerSQL, room in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            // The router reads rooms in the control database. This two-database
            // fixture has already provisioned the actual group on its owner.
            let roomUUID = try #require(room.uuidValue)
            try await controlSQL.raw("""
                INSERT INTO im.rooms (room_id, room_shard_id, capacity_profile_id, capacity_class)
                VALUES (\(bind: roomUUID), 'room-b', 'standard', 'standard')
                """).run()
            try await ownerSQL.raw("UPDATE im.rooms SET membership_revision = 1 WHERE room_id = \(bind: roomUUID)").run()
            try await ownerSQL.raw("UPDATE im.room_memberships SET joined_revision = 1 WHERE room_id = \(bind: roomUUID)").run()
            let route = try await PostgresRoomShardRouter(database: control).route(for: room)
            let selectedOwner = try RoomDataOwner(shardID: route.shardID, epoch: route.epoch)
            #expect(selectedOwner.shardID == "room-b")

            let writes = PostgresRoomWriteStore(database: ownerDatabase, contentReviewMode: .disabled)
                .usingControlDatabase(control)
            let admission = DatabaseWorkAdmissionController(policy: .init(
                maximumForegroundWriteInFlight: 1, maximumInteractiveReadInFlight: 1,
                maximumSyncInFlight: 1, maximumForegroundWriteQueued: 2,
                maximumInteractiveReadQueued: 2, maximumSyncQueued: 1,
                timeout: .seconds(1)))
            let resources = try RoomServerOwnerResources(
                database: ownerDatabase, initializationDatabase: ownerDatabase, sendDatabase: try fixtureMessageWriteDatabase(ownerDatabase, capacity: 1), writes: writes, membershipIdentities: PostgresMembershipIdentitySnapshotValidator(database: control),
                invitationIdentities: PostgresGroupInvitationIdentityReader(database: control),
                invitationSecretIssuer: try .init(rawKey: Data(repeating: 0x73, count: 32)),
                receiptProjectionDelivery: ActorFactoryProjectionDelivery(), capacityProfile: forwardImportTestProfile(),
                messageLimits: .init(maxUTF8Bytes: 64), maximumEditBytes: 64,
                contentReviewMode: .disabled, queryBatchConfiguration: .init(),
                databaseWorkAdmission: admission
            )
            let factory = try RoomServerActivationFactory(
                shardID: "room-b", resources: resources.usingFixturePolicyAuthorizations(controlDatabase: control, endpoint: "room-b"), safetyActorUserID: senderID, now: { now }
            ).runtimeFactory()
            let configuration = try RoomRuntimeConfiguration()
            let identity = ActorHostIdentity(hostID: try .init("remote-send-host"), incarnationID: UUID())
            try await withTestRoomCoreAdmission(host: identity, shardID: selectedOwner.shardID) { placementControl in
            let placement = try await placementControl.acquire(identity, shard: selectedOwner.shardID)
            let host = RoomActivationHost<RoomRequest, RoomResponse>(
                identity: identity, placement: placement.routing, configuration: configuration,
                budget: .init(configuration: configuration),
                classify: { _ in .barrier }, factory: factory
            )
            await host.start()
            do {
                guard case .ready(let token) = try await host.activate(
                    roomID: room, owner: selectedOwner, deadline: .now + .seconds(10)
                ) else { throw RoomCallFailure.notAccepted(.notReady) }
                let command = try MessageSendOperationCommand(command: .init(roomID: room, senderUserID: senderID,
                    clientMessageID: .init(uuid: UUID()), text: "remote owner send", limits: .init(maxUTF8Bytes: 64)),
                    firstSubmissionDeadlineMilliseconds: UInt64(now.timeIntervalSince1970 * 1000) + 600_000)
                let request = RoomRequest.messaging(.sendOperation(command))
                let response = try await host.invoke(
                    token: token, request: request,
                    deadline: .now + .seconds(10)
                )
                guard case .messaging(.sendOperation(.receipt(let proof))) = response,
                      case .accepted = proof.outcome else {
                    throw RoomWriteStoreError.corruptPersistenceState
                }
                #expect(try await count("im.messages", on: ownerSQL) == 1)
                #expect(try await count("im.messages", on: controlSQL) == 0)
                #expect(await host.stop(deadline: .now + .seconds(10)).completed)
            } catch {
                _ = await host.stop(deadline: .now + .seconds(10))
                throw error
            }
            }
        }
    }
}

private struct ActorFactoryProjectionDelivery: UserShardProjectionDelivering {
    func deliverToCurrentShard(userID: UserID, sourceEventID: EventID, projectionKinds: Set<String>) async throws -> UInt64? { nil }
}
