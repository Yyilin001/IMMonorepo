import Foundation
import FluentKit
import FluentPostgresDriver
import SQLKit
import NIOPosix
import Logging
import Testing
import IMServer
import IMServerContracts
import IMServerInfrastructure
import IMActorContracts
import IMServerApplication
import IMServerGateway
import IMCore
@testable import IMServerApp

@Suite("Source catalog database proof", .serialized)
struct GatewayJournalSourceCatalogTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func batchedSourceProofsRejectExpiredReplacedAndForeignSources() async throws {
        try await withCatalogDatabase { database, sql, schema in
            let catalog = try await GatewayJournalSourceCatalog.load(logicalAliases: ["source"], database: database, schema: schema, isAuthenticationSource: false)
            let entry = try catalog.entry(logicalAlias: "source")
            let owner = GatewayRealtimeIdentity(nodeID: "owner", serviceID: "source", incarnationID: UUID())
            let leases = try await entry.store.claim(partitionIDs: [1, 2, 3], identity: owner, token: UUID(), leaseDuration: 30)
            let began = ContinuousClock.now
            let proofs = try await catalog.sourceProofs(logicalAlias: "source", partitionIDs: [1, 2, 3, 4, 1])
            #expect(Set(proofs.keys) == [1, 2, 3])
            for lease in leases {
                let proof = try #require(proofs[lease.partitionID])
                #expect(proof.lease.token == lease.token && proof.lease.identity == owner)
                #expect(proof.value.publishedThrough == 0 && proof.value.trimmedThrough == 0)
                #expect(proof.validUntil > .now && proof.validUntil <= began + .seconds(30))
            }
            try await sql.raw("UPDATE \(unsafeRaw: schema).realtime_journal_publisher_leases SET expires_at=clock_timestamp()-interval '1 second' WHERE partition_id IN(1,2)").run()
            let live = try await catalog.sourceProofs(logicalAlias: "source", partitionIDs: [1, 2, 3])
            #expect(Set(live.keys) == [3])
            let successor = GatewayRealtimeIdentity(nodeID: "new", serviceID: "source", incarnationID: UUID())
            _ = try await entry.store.claim(partitionIDs: [1], identity: successor, token: UUID(), leaseDuration: 30)
            let replaced = try await catalog.sourceProofs(logicalAlias: "source", partitionIDs: [1])
            #expect(replaced[1]?.lease.identity == successor)
            #expect(replaced[1]?.lease.epoch == (proofs[1]?.lease.epoch ?? 0) + 1)
            try await sql.raw("UPDATE \(unsafeRaw: schema).realtime_journal_source_identity SET database_incarnation=\(bind: UUID()) WHERE singleton").run()
            await #expect(throws: GatewayJournalSourceCatalog.CatalogError.identityChanged) {
                _ = try await catalog.sourceProofs(logicalAlias: "source", partitionIDs: [1, 3])
            }
        }
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func productionRecoveryRequiresAcknowledgedCoverageAndCurrentSourceLease() async throws {
        try await withCatalogDatabase(schema: "im") { database, sql, schema in
            let catalog = try await GatewayJournalSourceCatalog.load(logicalAliases: ["source"], database: database, schema: schema, isAuthenticationSource: true)
            let user = UserID(uuid: UUID()), device = DeviceID(uuid: UUID()), connection = UUID()
            let topic = RealtimeTopic(kind: .userSync, id: user.rawValue,
                owner: try .init(shardID: "source", epoch: 1))
            let partition = RealtimeTopicKey(topic).partitionID()
            let host = GatewayRealtimeIdentity(nodeID: "owner", serviceID: "owner", incarnationID: UUID())
            let gateway = GatewayRealtimeIdentity(nodeID: "gateway", serviceID: "gateway", incarnationID: UUID())
            let store = try PostgresRealtimePartitionLeaseStore(database: database, schema: schema)
            let routingLease = try #require(try await store.claim(partitionIDs: [partition], identity: host,
                token: UUID(), leaseDuration: 30).first)
            let token = RealtimeShardToken(partitionID: partition, host: host,
                epoch: routingLease.epoch, leaseToken: routingLease.token)
            let service = RealtimeShardService(send: { _, _ in .accepted })
            await service.install(token: token, deadline: .now + .seconds(routingLease.remainingLeaseSeconds))
            let transport = CatalogRecoveryTransport(service: service,
                descriptor: .init(token: token, endpointReference: Data([1]), address: "127.0.0.1",
                    port: 9001, remainingLeaseMilliseconds: 30_000))
            let coordinator = RealtimeInterestCoordinator(descriptor: .init(identity: gateway,
                endpointReference: Data([1]), address: "127.0.0.1", port: 9000), transport: transport,
                readHeads: { Dictionary(uniqueKeysWithValues: $0.map { ($0, .available(0)) }) },
                recovered: { Set($0.keys) }, coverageLost: { _, _ in })
            let frameLimits = try FrameLimits(maximumPayloadBytes: 4096,
                acceptedVersions: [0, UInt8(IMProtocolVersion.current)])
            let registry = DeviceConnectionRegistry(foregroundFrameLimits: frameLimits)
            let stream = GatewayByteStream(frameLimits: frameLimits,
                session: .init(limits: try .init(maximumInFlightRequests: 1),
                    authenticator: CatalogRecoveryAuthenticator(), capabilityProfile: "base",
                    commandAdmission: CatalogRecoveryAdmission()),
                handler: CatalogRecoveryCommandHandler(), connectionID: connection, registry: registry)
            let receiver = GatewayJournalProjectionReceiver(projection: RealtimeJournalSharedProjection())
            try #require(receiver.configureAuthenticationSources(["source"]))
            let source = try catalog.source(logicalAlias: "source", partitionID: partition)
            let recovery = GatewayJournalAuthorityAssembly.recovery(catalog: catalog, coordinator: coordinator, registry: registry, receiver: receiver)
            var otherUser = UserID(uuid: UUID())
            while RealtimeTopicKey(kind: .userSync, id: otherUser.rawValue).partitionID() != partition { otherUser = UserID(uuid: UUID()) }
            let otherDevice = DeviceID(uuid: UUID()), otherConnection = UUID()
            let otherStream = GatewayByteStream(frameLimits: frameLimits,
                session: .init(limits: try .init(maximumInFlightRequests: 1), authenticator: CatalogRecoveryAuthenticator(),
                    capabilityProfile: "base", commandAdmission: CatalogRecoveryAdmission()),
                handler: CatalogRecoveryCommandHandler(), connectionID: otherConnection, registry: registry)
            var newUser = UserID(uuid: UUID())
            while RealtimeTopicKey(kind: .userSync, id: newUser.rawValue).partitionID() != partition { newUser = UserID(uuid: UUID()) }
            let newDevice = DeviceID(uuid: UUID()), newConnection = UUID()
            let newTopic = RealtimeTopic(kind: .userSync, id: newUser.rawValue, owner: topic.owner)
            let newStream = GatewayByteStream(frameLimits: frameLimits,
                session: .init(limits: try .init(maximumInFlightRequests: 1), authenticator: CatalogRecoveryAuthenticator(),
                    capabilityProfile: "base", commandAdmission: CatalogRecoveryAdmission()),
                handler: CatalogRecoveryCommandHandler(), connectionID: newConnection, registry: registry)
            let sameUserConnection = UUID(), sameUserDevice = DeviceID(uuid: UUID())
            let sameUserStream = GatewayByteStream(frameLimits: frameLimits,
                session: .init(limits: try .init(maximumInFlightRequests: 1), authenticator: CatalogRecoveryAuthenticator(),
                    capabilityProfile: "base", commandAdmission: CatalogRecoveryAdmission()),
                handler: CatalogRecoveryCommandHandler(), connectionID: sameUserConnection, registry: registry)
            func selectedReads() -> UInt64 {
                let line = GatewayJournalRecoveryCoordinator.prometheus().split(separator: "\n").first {
                    $0.hasPrefix("im_gateway_journal_recovery_total{reason=\"selectedConnections\"}")
                }
                return line.flatMap { UInt64($0.split(separator: " ").last ?? "0") } ?? 0
            }
            do {
                try #require(await registry.register(stream, connectionID: connection,
                    identity: .init(userID: user, deviceID: device, capabilityProfile: "base"), publicationSuppressed: true))
                try #require(await registry.register(otherStream, connectionID: otherConnection,
                    identity: .init(userID: otherUser, deviceID: otherDevice, capabilityProfile: "base"), publicationSuppressed: true))
                try await sql.raw("INSERT INTO \(unsafeRaw: schema).realtime_control_versions(topic_kind,topic_id,version,session_control_version) VALUES('userSync',\(bind: otherUser.rawValue)::uuid::text,1,1)").run()
                try await sql.raw("INSERT INTO \(unsafeRaw: schema).realtime_control_versions(topic_kind,topic_id,version,session_control_version) VALUES('userSync',\(bind: user.rawValue)::uuid::text,1,1)").run()
                await #expect(throws: GatewayJournalAuthorityError.coverageChanged) {
                    try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                        registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery)
                }
                try await coordinator.activate(topic)
                let coverage = try #require(coordinator.journalCoverage(partitionID: partition))
                #expect(coverage.token == token && coverage.revision > 0)
                let entry = try catalog.entry(logicalAlias: "source")
                let publisher = try #require(try await entry.store.claim(partitionIDs: [partition], identity: host,
                    token: UUID(), leaseDuration: 30).first)
                try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                    registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery)
                let binding = try #require(receiver.bindingSnapshot(source: source))
                #expect(binding.fence.routingLeaseToken == routingLease.token)
                #expect(binding.fence.sourceLeaseToken == publisher.token)
                #expect(binding.fence.sessionID == coverage.sessionID)
                #expect(GatewayJournalRuntime.confirmsControlProgress(coverage, sources: [source], coordinator: coordinator, receiver: receiver))
                #expect(receiver.authenticationBinding(userID: user)?.controlVersion == 1)
                // A new lifecycle in the same routing session reads only itself.
                // Unpublished DB state on an unrelated existing user must stay untouched.
                try await sql.raw("UPDATE \(unsafeRaw: schema).realtime_control_versions SET version=2,session_control_version=2 WHERE topic_kind='userSync' AND topic_id=\(bind: otherUser.rawValue)::uuid::text").run()
                try await sql.raw("INSERT INTO \(unsafeRaw: schema).realtime_control_versions(topic_kind,topic_id,version,session_control_version) VALUES('userSync',\(bind: newUser.rawValue)::uuid::text,1,1)").run()
                try #require(await registry.register(newStream, connectionID: newConnection,
                    identity: .init(userID: newUser, deviceID: newDevice, capabilityProfile: "base"), publicationSuppressed: true))
                try await coordinator.activate(newTopic)
                let updatedCoverage = try #require(coordinator.journalCoverage(partitionID: partition))
                #expect(!GatewayJournalRuntime.confirmsControlProgress(coverage, sources: [source], coordinator: coordinator, receiver: receiver))
                #expect(!GatewayJournalRuntime.confirmsControlProgress(updatedCoverage, sources: [source], coordinator: coordinator, receiver: receiver))
                try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                    registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery)
                #expect(receiver.authenticationBinding(userID: newUser)?.controlVersion == 1)
                #expect(GatewayJournalRuntime.confirmsControlProgress(updatedCoverage, sources: [source], coordinator: coordinator, receiver: receiver))
                #expect(receiver.authenticationBinding(userID: otherUser)?.controlVersion == 1)
                await coordinator.deactivate(newTopic)
                await registry.unregister(connectionID: newConnection); try await newStream.finish()
                let removalDeadline = ContinuousClock.now + .seconds(2)
                while coordinator.journalCoverage(partitionID: partition) == nil, ContinuousClock.now < removalDeadline { await Task.yield() }
                try #require(coordinator.journalCoverage(partitionID: partition) != nil)
                // Refresh the same-session baseline after removal before testing control changes.
                try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                    registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery)
                // A second device of an already-online user changes only the
                // local lifecycle revision, not the routing subscription revision.
                let readsBefore = selectedReads()
                try #require(await registry.register(sameUserStream, connectionID: sameUserConnection,
                    identity: .init(userID: user, deviceID: sameUserDevice, capabilityProfile: "base"), publicationSuppressed: true))
                try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                    registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery)
                #expect(selectedReads() == readsBefore + 1)
                #expect(receiver.authenticationBinding(userID: otherUser)?.controlVersion == 1)
                await registry.unregister(connectionID: sameUserConnection); try await sameUserStream.finish()
                let removalReads = selectedReads()
                try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                    registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery)
                #expect(selectedReads() == removalReads)
                let currentBinding = try #require(receiver.bindingSnapshot(source: source))
                try await sql.raw("UPDATE \(unsafeRaw: schema).realtime_control_versions SET version=2,session_control_version=2 WHERE topic_kind='userSync' AND topic_id=\(bind: user.rawValue)::uuid::text").run()
                // Newer committed state not yet represented by a published control
                // must not make a selective repair read or advance an unrelated user.
                try await sql.raw("UPDATE \(unsafeRaw: schema).realtime_control_versions SET version=2,session_control_version=2 WHERE topic_kind='userSync' AND topic_id=\(bind: otherUser.rawValue)::uuid::text").run()
                try await sql.raw("INSERT INTO \(unsafeRaw: schema).realtime_control_publication_floors(topic_kind,topic_id,published_version) VALUES('userSync',\(bind: user.rawValue)::uuid::text,1)").run()
                try await sql.raw("INSERT INTO \(unsafeRaw: schema).realtime_change_outbox(partition_id,topic_kind,topic_id,change_kind,user_control_version) VALUES(\(bind: partition),'userSync',\(bind: user.rawValue)::uuid::text,'userControl',2)").run()
                let published = try await entry.store.publishPending(lease: publisher, limit: 128)
                #expect(published.publishedThrough == 1)
                #expect(receiver.applyJournalProjection(.init(source: source, fence: currentBinding.fence,
                    payload: .changes(fromExclusive: 0, throughInclusive: 1, entries: [
                        .init(sequence: 1, change: .userControlInvalidation(userID: user, controlVersion: 2, deviceID: nil, membershipRoomID: nil))])),
                    authenticatedServiceID: host.serviceID) == .snapshotRequired)
                var changed = GatewayJournalRecoveryControls(); changed.versions[user] = 2
                // A device without a local socket has no revocation side effect;
                // its hint must settle rather than spin additional owner passes.
                changed.devices = [.init(userID: user.uuidValue!, deviceID: UUID())]
                try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                    registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery,
                    minimumCut: 1, controls: changed)
                #expect(receiver.authenticationBinding(userID: user)?.controlVersion == 2)
                #expect(receiver.authenticationBinding(userID: otherUser)?.controlVersion == 1)
                #expect(await registry.journalUserControlInterests().count == 2)
                try await sql.raw("INSERT INTO \(unsafeRaw: schema).auth_devices(user_id,device_id,created_at,last_active_at) VALUES(\(bind: user.rawValue)::uuid,\(bind: device.rawValue)::uuid,clock_timestamp(),clock_timestamp())").run()
                let sessions = PostgresDeviceSessionService(database: database)
                let operation = UUID()
                #expect(try await sessions.revokeCurrentDevice(actorUserID: user, currentDeviceID: device, operationID: operation) == .applied)
                #expect(try await sessions.revokeCurrentDevice(actorUserID: user, currentDeviceID: device, operationID: operation) == .idempotent)
                changed.versions[user] = 3; changed.devices = [.init(userID: user.uuidValue!, deviceID: device.uuidValue!)]
                try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                    registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery, controls: changed)
                #expect(await registry.journalUserControlInterests().count == 1)
                // A subsequent cold read forgets departed users from receiver floors.
                try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                    registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery)
                #expect(receiver.authenticationBinding(userID: user) == nil)
                try await sql.raw("UPDATE \(unsafeRaw: schema).realtime_journal_publisher_leases SET expires_at=clock_timestamp()-interval '1 second' WHERE partition_id=\(bind: partition)").run()
                let nextPublisher = try #require(try await entry.store.claim(partitionIDs: [partition], identity: host,
                    token: UUID(), leaseDuration: 30).first)
                let nextProof = try #require(try await catalog.sourceProofs(logicalAlias: "source", partitionIDs: [partition])[partition])
                try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                    registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway,
                    recovery: recovery, sourceProof: nextProof)
                #expect(receiver.bindingSnapshot(source: source)?.fence.sourceLeaseEpoch == nextPublisher.epoch)
                #expect(nextPublisher.epoch > publisher.epoch)
                try await sql.raw("UPDATE \(unsafeRaw: schema).realtime_journal_publisher_leases SET expires_at=clock_timestamp()-interval '1 second' WHERE partition_id=\(bind: partition)").run()
                await #expect(throws: GatewayJournalAuthorityError.sourceLeaseChanged) {
                    try await GatewayJournalAuthorityAssembly.refresh(catalog: catalog, coordinator: coordinator,
                        registry: registry, receiver: receiver, source: source, gatewayIdentity: gateway, recovery: recovery, minimumCut: 2)
                }
                await coordinator.deactivate(topic)
                #expect(receiver.bindingSnapshot(source: source) == nil)
                await coordinator.shutdown(); await service.shutdown()
                await registry.unregister(connectionID: newConnection); try? await newStream.finish()
                await registry.unregister(connectionID: sameUserConnection); try? await sameUserStream.finish()
                await registry.unregister(connectionID: otherConnection); try await otherStream.finish()
                await registry.unregister(connectionID: connection); try await stream.finish()
                await recovery.close(); receiver.shutdown(); await registry.shutdownRealtimeRecovery()
            } catch {
                await coordinator.shutdown(); await service.shutdown()
                await registry.unregister(connectionID: newConnection); try? await newStream.finish()
                await registry.unregister(connectionID: sameUserConnection); try? await sameUserStream.finish()
                await registry.unregister(connectionID: otherConnection); try? await otherStream.finish()
                await registry.unregister(connectionID: connection); try? await stream.finish()
                await recovery.close(); receiver.shutdown(); await registry.shutdownRealtimeRecovery()
                throw error
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func uuidTopicPartitionsMatchPersistentSQLForCanonicalAndWireCase() async throws {
        try await withCatalogDatabase { _, sql, schema in
            struct Partition: Decodable { let partition: Int }
            let samples = ["EED841A8-28BD-5C9D-8BDC-896DAEDCF9A3", "F1AC8EC2-EE9A-5147-8238-C7247D64C266",
                "FB97D94E-C7CD-5CFB-B89F-90F55D32299B"]
            for sample in samples {
                let uuid = try #require(UUID(uuidString: sample))
                for kind in [RealtimeTopicKind.userSync, .roomEvents] {
                    let row = try #require(try await sql.raw("""
                        SELECT \(unsafeRaw: schema).realtime_topic_partition(\(bind: kind.rawValue),\(bind: uuid)::uuid::text) AS partition
                        """).first(decoding: Partition.self))
                    let canonical = RealtimeTopicKey(kind: kind, id: uuid.uuidString)
                    let lower = RealtimeTopicKey(kind: kind, id: sample.lowercased())
                    #expect(canonical == lower && canonical.partitionID() == row.partition)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func trustedAuthenticationRoleAggregatesPhysicalAliasesAndProofKeepsInitialDeadline() async throws {
        try await withCatalogDatabase { database, _, schema in
            let catalog = try await GatewayJournalSourceCatalog.load(logicalAliases: ["control", "room-a"], database: database, schema: schema, isAuthenticationSource: true)
            let room = try catalog.entry(logicalAlias: "room-a")
            #expect(room.isAuthenticationSource)
            #expect(try catalog.entry(logicalAlias: "control").isAuthenticationSource)
            #expect(catalog.canonicalAlias == "control")
            #expect(try catalog.entry(logicalAlias: "control").identity == room.identity)
            #expect(throws: GatewayJournalSourceCatalog.CatalogError.unknownSource) { try catalog.entry(logicalAlias: "remote") }
            #expect(throws: GatewayJournalSourceCatalog.CatalogError.invalidConfiguration) { try catalog.authorizedAliases(for: "room-a") }
            #expect(try catalog.authorizedAliases(for: "control") == ["control", "room-a"])
            let leases = try await room.store.claim(partitionIDs: [3],
                identity: .init(nodeID: "source", serviceID: "publisher", incarnationID: UUID()),
                token: UUID(), leaseDuration: 15)
            let lease = try #require(leases.first)
            let began = ContinuousClock.now
            let proof = try #require(try await catalog.sourceProofs(logicalAlias: "room-a", partitionIDs: [3])[3])
            _ = try await room.store.renew([lease], leaseDuration: 30)
            #expect(proof.lease.epoch == lease.epoch)
            #expect(proof.validUntil > .now && proof.validUntil <= began + .seconds(15))

        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func multiSourceCatalogRoutesLogicalAliasesAcrossDistinctSources() async throws {
        try await withCatalogDatabase { primaryDB, _, primarySchema in
            try await withCatalogDatabase { secondaryDB, _, secondarySchema in
                let catalog = try await GatewayJournalSourceCatalog.load(sources: [
                    .init(logicalAliases: ["control", "room-a", "user:u0"], database: primaryDB, schema: primarySchema, isAuthenticationSource: true),
                    .init(logicalAliases: ["room-b", "user:u1"], database: secondaryDB, schema: secondarySchema, isAuthenticationSource: false)
                ])
                #expect(catalog.canonicalAlias == "control")
                #expect(catalog.logicalAliases == ["control", "room-a", "user:u0", "room-b", "user:u1"])
                #expect(catalog.authenticationAliases == ["control", "room-a", "user:u0"])
                let entryA = try catalog.entry(logicalAlias: "room-a")
                let entryB = try catalog.entry(logicalAlias: "room-b")
                #expect(entryA.isAuthenticationSource)
                #expect(!entryB.isAuthenticationSource)
                #expect(entryA.identity != entryB.identity)
                #expect(try catalog.entry(logicalAlias: "user:u1").identity == entryB.identity)
                #expect(try catalog.authorizedAliases(for: "control") == ["control", "room-a", "user:u0"])
                #expect(try catalog.authorizedAliases(for: "room-b") == ["room-b", "user:u1"])
                #expect(throws: GatewayJournalSourceCatalog.CatalogError.invalidConfiguration) {
                    try catalog.authorizedAliases(for: "user:u1")
                }
                await #expect(throws: GatewayJournalSourceCatalog.CatalogError.invalidConfiguration) {
                    _ = try await GatewayJournalSourceCatalog.load(sources: [
                        .init(logicalAliases: ["control", "room-a"], database: primaryDB, schema: primarySchema, isAuthenticationSource: true),
                        .init(logicalAliases: ["room-a", "room-b"], database: secondaryDB, schema: secondarySchema, isAuthenticationSource: false)
                    ])
                }
            }
        }
    }


}

/// Uses only the explicitly disposable test URL; no HTTP service or process
/// is started, and the URL is never logged by this helper.
private struct CatalogRecoveryAdmission: AuthenticatedGatewayCommandAdmitting {
    func admit(identity: AuthenticatedConnection, cost: Int, now: Date) -> Bool { true }
}

private struct CatalogRecoveryAuthenticator: GatewayAuthenticator {
    func authenticateSession(accessToken: String, deviceID: DeviceID) async throws -> GatewayAuthentication {
        throw RealtimeJournalError.invalidInput
    }
}
private struct CatalogRecoveryCommandHandler: GatewayCommandHandler {
    func handle(envelope: IMEnvelope, identity: AuthenticatedConnection) async throws -> IMEnvelope { envelope }
}

private struct CatalogRecoveryTransport: RealtimeShardTransport {
    let service: RealtimeShardService
    let descriptor: RealtimeShardDescriptor
    func resolve(partitionID: Int) async throws -> RealtimeShardDescriptor { descriptor }
    func control(_ descriptor: RealtimeShardDescriptor, request: RealtimeShardControlRequest) async throws -> RealtimeShardControlReply {
        try await service.control(request)
    }
    func publish(_ descriptor: RealtimeShardDescriptor, request: RealtimeShardPublishRequest) async throws -> RealtimeShardPublishReply {
        try await service.publish(request)
    }
    func invalidate(_ descriptor: RealtimeShardDescriptor) async {}
}

private func withCatalogDatabase(schema: String = "catalog_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), _ operation: (any Database, any SQLDatabase, String) async throws -> Void) async throws {
    guard let url = ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_URL"],
          ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1" else { return }
    let resources = DatabaseResources(eventLoopGroup: MultiThreadedEventLoopGroup(numberOfThreads: 1),
        logger: Logger(label: "im.catalog.tests"), ownsEventLoopGroup: true, threadPoolThreads: 1)
    var ownsSchema = false
    do {
        resources.databases.use(try .postgres(url: url, maxConnectionsPerEventLoop: 4), as: .psql, isDefault: true)
        let database = resources.database(.psql)
        let sql = try #require(database as? any SQLDatabase)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for file in ["schema.sql", "realtime-change-journal.sql"] {
            let source = try String(contentsOf: root.appending(path: "IM/sql/" + file), encoding: .utf8)
                .replacingOccurrences(of: "\\bim(?!-)\\b", with: schema, options: .regularExpression)
            for statement in catalogPostgresStatements(in: source) where statement != "BEGIN" && statement != "COMMIT" {
                try await sql.raw("\(unsafeRaw: statement)").run()
                if statement.contains("CREATE SCHEMA " + schema) { ownsSchema = true }
            }
        }
        try await operation(database, sql, schema)
        try await sql.raw("DROP SCHEMA \(unsafeRaw: schema) CASCADE").run()
        try await resources.shutdown()
    } catch {
        if ownsSchema, let sql = resources.database(.psql) as? any SQLDatabase {
            try? await sql.raw("DROP SCHEMA IF EXISTS \(unsafeRaw: schema) CASCADE").run()
        }
        try? await resources.shutdown()
        throw error
    }
}

private func catalogPostgresStatements(in source: String) -> [String] {
    var statements: [String] = []
    var buffer = ""
    var dollarQuote: String?
    var quote: Character?
    var index = source.startIndex
    while index < source.endIndex {
        let character = source[index]
        let next = source.index(after: index)
        if let active = quote {
            buffer.append(character)
            if character == active {
                if next < source.endIndex, source[next] == active {
                    buffer.append(active)
                    index = source.index(after: next)
                    continue
                }
                quote = nil
            }
            index = next
            continue
        }
        if dollarQuote == nil {
            if source[index...].hasPrefix("--") {
                index = source[index...].firstIndex(of: "\n") ?? source.endIndex
                buffer.append("\n")
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                buffer.append(character)
                index = next
                continue
            }
        }
        if character == "$" {
            let remainder = source[index...]
            if let closing = remainder.dropFirst().firstIndex(of: "$") {
                let tag = String(remainder[...closing])
                let isDollarTag = tag.dropFirst().dropLast().allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
                if isDollarTag && (dollarQuote == nil || dollarQuote == tag) {
                    dollarQuote = dollarQuote == nil ? tag : nil
                    buffer.append(contentsOf: tag)
                    index = source.index(after: closing)
                    continue
                }
            }
        }
        if character == ";", dollarQuote == nil {
            let statement = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !statement.isEmpty { statements.append(statement) }
            buffer = ""
        } else {
            buffer.append(character)
        }
        index = next
    }
    let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
    if !tail.isEmpty { statements.append(tail) }
    return statements
}
