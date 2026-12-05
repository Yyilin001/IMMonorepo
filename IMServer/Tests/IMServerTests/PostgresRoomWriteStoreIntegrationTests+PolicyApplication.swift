import FluentKit
import Foundation
import IMActorContracts
import IMActorRuntime
import IMCore
@testable import IMActorApplication
@testable import IMServer
@testable import IMServerApplication
@testable import IMServerContracts
@testable import IMServerInfrastructure
import SQLKit
import Testing

extension PostgresRoomWriteStoreIntegrationTests {
    @Test("policy actor applications bind production rooms and retain SQL through incomplete shutdown",
          .enabled(if: ProcessInfo.processInfo.environment["IM_POLICY_APPLICATION_TEST_DEPLOYMENT"] != nil),
          arguments: [false, true])
    func policyApplicationLifecycle(holdSQL: Bool) async throws {
        let root = try #require(ProcessInfo.processInfo.environment["IM_POLICY_APPLICATION_TEST_DEPLOYMENT"])
        let hostConfiguration = try RoomActorApplicationConfiguration(
            environment: PolicyApplicationEnvironment(path: root + "/gateway/configuration.json"),
            hostsRooms: true, configuredShardIDs: ["room-a"])
        let callerConfiguration = try RoomActorApplicationConfiguration(
            environment: PolicyApplicationEnvironment(path: root + "/account/configuration.json"),
            hostsRooms: false, configuredShardIDs: ["room-a"])
        try await withSeededRoom { database, sql in
            let profile = try forwardImportTestProfile(), limits = try MessageCommandLimits(maxUTF8Bytes: 128)
            let identity = try #require(hostConfiguration.hostIdentity)
            let hostID = try #require(identity.hostID.uuidValue)
            let document = try #require(hostConfiguration.policyPlacement)
            let placement = try PolicyOwnerPlacement(document)
            try await PostgresPolicyDeploymentPlacementStore(database: database).require(placement)
            let binding = PolicyClusterClientBinding()
            let owners = PostgresPolicyOwnerDirectory(journal: .init(database: database),
                dispatcher: .init(database: database, projectionDelivery: SuccessfulProjectionDelivery()),
                ownerID: identity.incarnationID, ownsScope: { placement.owns($0, hostID: hostID) })
            let remote = PostgresRemotePolicyOwners(clientProvider: { try await binding.client() }, localOwners: owners, resolve: { key in
                try await PostgresPolicyDeploymentRoutes(placement: placement, client: binding.client()).resolveScope(key)
            })
            let policies = RoomPolicyAuthorizationService(roomDatabase: database,
                policyOwners: remote, locator: try .init(hostID: hostID, shardID: "room-a"), maximumRooms: 4)
            let writes = PostgresRoomWriteStore(database: database, contentReviewMode: .disabled)
            let resources = try RoomServerOwnerResources(database: database, initializationDatabase: database, sendDatabase: try fixtureMessageWriteDatabase(database, capacity: 1), writes: writes, membershipIdentities: PostgresMembershipIdentitySnapshotValidator(database: database),
                invitationIdentities: PostgresGroupInvitationIdentityReader(database: database),
                invitationSecretIssuer: .init(rawKey: Data(repeating: 0x73, count: 32)),
                receiptProjectionDelivery: SuccessfulProjectionDelivery(), capacityProfile: profile,
                messageLimits: limits, maximumEditBytes: 128, contentReviewMode: .disabled, queryBatchConfiguration: .init())
                .usingPolicyAuthorizations(policies)
            let pairs = RoomForwardPairService(shardID: "room-a", executor: ActorForwardPairDomainExecutor(database: database,
                write: writes, capacityProfile: profile, limits: limits).usingPolicyAuthorizations(policies))
            let hosted = PolicyHostedServices(placement: document,
                ownership: PolicyOwnershipService(owners: owners, endpoint: "room-a"),
                mutations: PolicyMutationService(owners: owners, endpoint: "room-a"))
                .bindingClient(binding).servingForwardPairs(pairs)
            let sourceRoom = RoomID(uuid: roomUUID)
            try await sql.raw("UPDATE im.shard_admission_pools SET valid_until=clock_timestamp()+interval '10 minutes'").run()
            let now = Date()
            let target = try await DirectRoomOperationTestFixture(database: database, capacityProfile: profile,
                roomShardID: "room-a", now: { now }).openedIdentity(actorUserID: senderID,
                    operationID: .init(uuid: UUID()), targetUserID: .init(uuid: memberTwoUUID),
                    firstSubmissionDeadlineMilliseconds: DirectRoomOperationTestFixture.deadline(now))
            var host: RoomActorApplication?, caller: RoomActorApplication?
            let held = PolicyApplicationSQLHold()
            var holding: Task<Void, any Error>?, sending: Task<RoomResponse, any Error>?
            var phase = "application start"
            do {
                let hostApp = try await RoomActorApplication.start(configuration: hostConfiguration,
                    factory: .init(shardID: "room-a", resources: resources, safetyActorUserID: senderID),
                    qualification: .init(localNodeID: "gateway"),
                    policyServices: hosted, singleCoreEpoch: 1)
                host = hostApp
                let callerApp = try await RoomActorApplication.start(configuration: callerConfiguration)
                caller = callerApp
                #expect(await hostApp.readiness())
                #expect(await callerApp.readiness())
                phase = "production group send"
                let first = try await callerApp.commands.call(policyApplicationRequest(room: sourceRoom, text: "application source"),
                    principal: .user(senderID), deadline: .now + .seconds(10))
                try policyApplicationAccepted(first)
                let source = try #require(try await sql.raw("SELECT message_id AS value FROM im.messages WHERE room_id=\(bind: roomUUID) ORDER BY room_sequence LIMIT 1").first(decoding: PolicyApplicationUUID.self)).value
                let pair = ActorForwardPairWire(actorUserID: senderID, operationID: .init(uuid: UUID()),
                    source: try .init(roomID: sourceRoom, messageID: .init(uuid: source), revision: .init(1)), targetRoomID: target.roomID)
                phase = "application forward pair"
                let forwarded = try await callerApp.forwardPair(pair, deadline: .now + .seconds(10))
                #expect(forwarded.messageID != nil && forwarded.errorCode == nil)
                #expect(try await callerApp.forwardPair(pair, deadline: .now + .seconds(10)) == forwarded)
                phase = "application policy mutation and snapshot publication"
                let social = PostgresSocialRelationshipStore(database: database, projectionDelivery: SuccessfulProjectionDelivery(), policyOwners: try await callerApp.policyMutationExecutor())
                let block = try await social.freezeSocialFixture(actorUserID: senderID, targetUserID: .init(uuid: memberTwoUUID),
                    operation: .userBlock(.init(uuid: UUID())), action: .userBlock(.block), now: Date())
                _ = try await social.submitSocialOperation(block)
                let rejectedPair = ActorForwardPairWire(actorUserID: senderID, operationID: .init(uuid: UUID()), source: pair.source, targetRoomID: target.roomID)
                #expect(try await callerApp.forwardPair(rejectedPair, deadline: .now + .seconds(10)).errorCode == "DIRECT_MESSAGE_RESTRICTED")
                let unaffected = try await callerApp.commands.call(policyApplicationRequest(room: sourceRoom, text: "unrelated group"),
                    principal: .user(senderID), deadline: .now + .seconds(10))
                try policyApplicationAccepted(unaffected)
                if holdSQL {
                    phase = "hold actual room SQL"
                    let transaction = Task {
                        try await database.transaction { transaction in
                            let sql = try #require(transaction as? any SQLDatabase)
                            _ = try await sql.raw("SELECT room_id FROM im.rooms WHERE room_id=\(bind: roomUUID) FOR UPDATE").all()
                            let pid = try #require(try await sql.raw("SELECT pg_backend_pid()::bigint AS value").first(decoding: PolicyApplicationCount.self)).value
                            await held.wait(pid: pid)
                        }
                    }
                    holding = transaction
                    try await policyApplicationObserve { await held.pid != nil }
                    let pid = try #require(await held.pid)
                    let task = Task { try await callerApp.commands.call(policyApplicationRequest(room: sourceRoom, text: "draining SQL"),
                        principal: .user(senderID), deadline: .now + .seconds(10)) }
                    sending = task
                    try await policyApplicationObserve {
                        try await sql.raw("SELECT count(*)::bigint AS value FROM pg_stat_activity WHERE \(bind: pid)::integer=ANY(pg_blocking_pids(pid))").first(decoding: PolicyApplicationCount.self)?.value ?? 0 > 0
                    }
                    phase = "incomplete shutdown retains actual SQL"
                    #expect(try await hostApp.stop(deadline: .now + .milliseconds(100)) == false)
                    #expect(try await callerApp.stop(deadline: .now + .milliseconds(100)) == false)
                    await held.release(); try await transaction.value
                    try policyApplicationAccepted(try await task.value)
                }
                phase = "complete application shutdown"
                #expect(try await callerApp.stop(deadline: .now + .seconds(10)))
                #expect(try await hostApp.stop(deadline: .now + .seconds(10)))
                #expect(await hostApp.readiness() == false)
                let priorToken = try RoomActivationToken(roomID: target.roomID,
                    owner: .init(shardID: "room-a", epoch: 0), activationEpoch: .init(1), host: identity)
                await #expect(throws: RoomCallFailure.notAccepted(.retired)) {
                    try await pairs.forwardPair(pair, token: priorToken, deadline: .now + .seconds(1))
                }
                #expect(await hostApp.roomRuntimeMetricsSnapshot().commands?.reservationCount == 0)
                #expect(try await sql.raw("SELECT count(*)::bigint AS value FROM im.messages").first(decoding: PolicyApplicationCount.self)?.value == (holdSQL ? 4 : 3))
                await resources.shutdownDurableSendOperations()
                await resources.shutdownRoomReadQueries(); await resources.shutdownRoomSubscriptionDelivery()
                await owners.shutdown(); await binding.close()
            } catch {
                Issue.record("Policy application failed during \(phase)")
                await held.release(); _ = await holding?.result; _ = await sending?.result
                if let caller { _ = try? await caller.stop(deadline: .now + .seconds(10)) }
                if let host { _ = try? await host.stop(deadline: .now + .seconds(10)) }
                await resources.shutdownDurableSendOperations()
                await resources.shutdownRoomReadQueries(); await resources.shutdownRoomSubscriptionDelivery()
                await owners.shutdown(); await binding.close(); throw error
            }
        }
    }
}
private struct PolicyApplicationEnvironment: RuntimeEnvironment {
    let path: String
    func value(for key: String) -> String? { key == "IM_ROOM_ACTOR_CONFIGURATION_FILE" ? path : nil }
}
private struct PolicyApplicationCount: Decodable { let value: Int64 }
private struct PolicyApplicationUUID: Decodable { let value: UUID }
private enum PolicyApplicationFailure: Error { case rejected, timeout }
private func policyApplicationRequest(room: RoomID, text: String) throws -> RoomRequest {
    .messaging(.sendOperation(try .init(command: .init(roomID: room, senderUserID: senderID,
        clientMessageID: .init(uuid: UUID()), text: text, limits: .init(maxUTF8Bytes: 128)),
        firstSubmissionDeadlineMilliseconds: UInt64(Date().timeIntervalSince1970 * 1000) + 60_000)))
}
private func policyApplicationAccepted(_ value: RoomResponse) throws {
    guard case .messaging(.sendOperation(.receipt(let receipt))) = value, case .accepted = receipt.outcome else { throw PolicyApplicationFailure.rejected }
}
private actor PolicyApplicationSQLHold {
    private(set) var pid: Int64?
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait(pid: Int64) async { self.pid = pid; if !released { await withCheckedContinuation { waiter = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
private func policyApplicationObserve(_ predicate: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !(try await predicate()) {
        guard .now < deadline else { throw PolicyApplicationFailure.timeout }
        await Task.yield()
    }
}
