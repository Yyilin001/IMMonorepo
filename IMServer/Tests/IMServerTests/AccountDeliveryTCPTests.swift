import Foundation
import Synchronization
import IMCore
import IMRealtimeProtocol
import IMActorContracts
import IMActorRuntime
import IMServerContracts
import IMServerApplication
import IMServerInfrastructure
import SQLKit
@testable import IMServer
@testable import IMServerGateway
@preconcurrency import NIOCore
@preconcurrency import NIOPosix
@preconcurrency import NIOSSL
import Testing

@Suite("Account delivery over loopback TCP", .timeLimit(.minutes(1)))
struct AccountDeliveryTCPTests {
    @Test("PostgreSQL Owner drains a post-Ready commit through its pump to both TCP devices",
        .enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func postgresOwnerAutomaticCoverage() async throws {
        try await withUserEventDatabase { database, sql, schema in
            let room = RoomID(uuid: UUID()), user = UserID(uuid: UUID())
            try await sql.raw("CREATE TABLE \(unsafeRaw: schema).realtime_control_versions(topic_kind text NOT NULL,topic_id text NOT NULL,version bigint NOT NULL,membership_discovery_version bigint NOT NULL DEFAULT 0,session_control_version bigint NOT NULL DEFAULT 0,PRIMARY KEY(topic_kind,topic_id))").run()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).rooms(room_id,room_shard_id,capacity_profile_id,owner_epoch,membership_revision) VALUES(\(bind: room.uuidValue!),'tcp-rooms','standard',1,1)").run()
            try await sql.raw("INSERT INTO \(unsafeRaw: schema).room_memberships(room_id,user_id,joined_revision) VALUES(\(bind: room.uuidValue!),\(bind: user.uuidValue!),1)").run()
            let dataOwner = try RoomDataOwner(shardID: "tcp-rooms", epoch: 1)
            try await withRoomActivationLifetime(database: database, roomID: room, shardID: "tcp-rooms", epoch: 1) { token, lifetime in
                let source = try PostgresRoomSubscriptionSource(database: database, activation: token, lifetime: lifetime, schema: schema)
                let topology = try PostgresRoomRecoveryTopology(database: database, schema: schema,
                    shardID: "tcp-rooms", storeIdentity: schema)
                let directory = UserRoomDirectoryService(snapshotSource: topology,
                    cursorCodec: try .init(key: Data(repeating: 7, count: 32)))
                let key = try AccessTokenHMACKey(rawBytes: Data(repeating: 71, count: 32))
                let owner = try await RoomSubscriptionOwner.restore(source: source, roomID: room, owner: dataOwner,
                    activation: token, deadline: .now + .seconds(5), trackedUserIDs: [user])
                do {
                    try await exercise(store: PostgresDeviceRoomProgressStore(database: database, schema: schema),
                        user: user, rooms: [room], actorRouting: true, foregroundSubscription: true, automaticOwner: (owner, token, lifetime),
                        directoryPage: { user, cursor in
                            try await directory.list(actorUserID: user, cursor: cursor, pageSize: 100)
                        },
                        commitOnline: { _ in
                            try await database.transaction { db in
                                let transaction = try #require(db as? any SQLDatabase)
                                let messageID = UUID()
                                let payload = try TestWirePayloads.roomAcceptedData(
                                    roomID: room.uuidValue!,
                                    messageID: messageID,
                                    roomSequence: 1,
                                    timelineSequence: 1,
                                    senderUserID: user.uuidValue!
                                )
                                try await transaction.raw("UPDATE \(unsafeRaw: schema).rooms SET room_sequence=1 WHERE room_id=\(bind: room.uuidValue!)").run()
                                try await transaction.raw("INSERT INTO \(unsafeRaw: schema).room_events(event_id,room_id,room_sequence,event_type,message_id,message_revision,payload,committed_membership_revision,created_at) VALUES(\(bind: UUID()),\(bind: room.uuidValue!),1,'message.accepted',\(bind: messageID),1,\(bind: payload),1,clock_timestamp())").run()
                            }
                            let page = try await source.read(roomID: room, owner: dataOwner, afterRoomSequence: 0,
                                trackedUserIDs: [user], limit: 64)
                            let record = try #require(page.records.first)
                            try #require(record.hasOnlineBody)
                            return record.event
                        }, authenticator: try PostgresGatewayAuthenticator(database: database, tokenKey: key, schema: schema),
                        credentials: { device in
                            let issued = Date(), expires = issued.addingTimeInterval(3_600)
                            let token = try SessionTicketCodec.issue(
                                userID: user,
                                deviceID: device,
                                issuedAt: issued,
                                expiresAt: expires,
                                credentialControlVersion: 0,
                                key: key
                            )
                            try await sql.raw("INSERT INTO \(unsafeRaw: schema).auth_devices(user_id,device_id,created_at,last_active_at,session_expires_at) VALUES(\(bind: user.uuidValue!),\(bind: device.uuidValue!),\(bind: issued),\(bind: issued),\(bind: expires))").run()
                            return token
                        })
                    try await owner.close()
                } catch {
                    try? await owner.close()
                    throw error
                }
            }
        }
    }

    @Test("signed remote membership projections retain the target room on both Gateway nodes")
    func signedMembershipTargetsAcrossGateways() async throws {
        let limits = try FrameLimits(maximumPayloadBytes: 4096,
            acceptedVersions: [0, UInt8(IMProtocolVersion.current)])
        let registries = (0..<2).map { _ in DeviceConnectionRegistry(foregroundFrameLimits: limits) }
        var ingresses: [GatewayRoomSubscriptionIngress] = []
        for registry in registries {
            let authority = GatewayRoomSubscriptionAuthority()
            try await registry.installDeviceRoomProgressStore(TCPDeviceProgressStore(), states: TCPProgressStates(authority: authority))
            ingresses.append(try await registry.configureRoomSubscriptionIngress(authority: authority))
        }
        let handlers = [TCPMembershipProjectionProbe(), TCPMembershipProjectionProbe()]
        let router = try await TCPAccountClusterRouter.start(ingresses: ingresses, journalHandlers: handlers)
        let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        do {
            for index in handlers.indices {
                #expect(try await router.sendMembership(user: user, room: room, gateway: index) == .snapshotRequired)
                #expect(handlers[index].entries.withLock { $0 } == [
                    .init(sequence: 1, change: .userControlInvalidation(userID: user, controlVersion: 1,
                        deviceID: nil, membershipRoomID: room))])
            }
        } catch {
            await router.stop()
            for registry in registries { await registry.shutdownRealtimeRecovery() }
            throw error
        }
        await router.stop()
        for registry in registries { await registry.shutdownRealtimeRecovery() }
    }

    @Test("TCP account startup is independent of an explicitly requested foreground room")
    func foregroundSubscriptionOverTCP() async throws {
        try await exercise(store: TCPDeviceProgressStore(), foregroundSubscription: true)
    }

    @Test("two TLS devices rebuild the account epoch without reinstalling their foreground room", arguments: [false, true])
    func coverageRecoveryOverTLS(separateGateways: Bool) async throws {
        let tls = try makeGatewayTestTLSContexts()
        try await exercise(store: TCPDeviceProgressStore(), separateGateways: separateGateways, actorRouting: separateGateways,
            foregroundSubscription: true, tls: tls, rebuildCoverage: true)
    }

    @Test("two online devices receive two unopened rooms and confirm independently")
    func unopenedRoomsAcrossDevices() async throws {
        try await exercise(store: TCPDeviceProgressStore(), rooms: [.init(uuid: UUID()), .init(uuid: UUID())])
    }

    @Test("devices on separate Gateway registries receive all unopened rooms")
    func unopenedRoomsAcrossGateways() async throws {
        try await exercise(store: TCPDeviceProgressStore(), separateGateways: true)
    }

    @Test("remote distributed callbacks deliver unopened rooms to two Gateway TCP nodes")
    func unopenedRoomsAcrossActorGateways() async throws {
        try await exercise(store: TCPDeviceProgressStore(), separateGateways: true, actorRouting: true)
    }

    @Test("remote Actor delivery rejects an old activation fence while new events reach both Gateway devices")
    func oldActivationRejectedAcrossActorGateways() async throws {
        try await exercise(store: TCPDeviceProgressStore(), separateGateways: true,
            actorRouting: true, foregroundSubscription: true, injectOldActivation: true)
    }

    @Test("TCP device confirmations persist through the production PostgreSQL store",
        .enabled(if: ProcessInfo.processInfo.environment["IM_POSTGRES_TEST_DATABASE_IS_DISPOSABLE"] == "1"))
    func postgresDeviceConfirmations() async throws {
        try await withUserEventDatabase { database, _, schema in
            try await exercise(store: PostgresDeviceRoomProgressStore(database: database, schema: schema))
        }
    }

    func exercise(store: any DeviceRoomProgressStoring, user: UserID = .init(uuid: UUID()),
                  rooms: [RoomID] = [.init(uuid: UUID())],
                  committed: (activation: RoomActivationToken, event: RealtimeRoomEvent,
                              member: RoomSubscriptionMember)? = nil,
                  separateGateways: Bool = false, actorRouting: Bool = false, foregroundSubscription: Bool = false,
                  injectOldActivation: Bool = false, retiredActivation: RoomActivationToken? = nil,
                  automaticOwner: (owner: RoomSubscriptionOwner, activation: RoomActivationToken, lifetime: RoomActivationLifetime)? = nil,
                  automaticHost: RoomSubscriptionHost? = nil,
                  directoryPage: (@Sendable (UserID, String?) async throws -> UserRoomDirectoryPage)? = nil,
                  messageCommands: GatewayMessageCommands? = nil,
                  commitOnline: (@Sendable (Int) async throws -> RealtimeRoomEvent)? = nil,
                  authenticator: (any GatewayAuthenticator)? = nil,
                  tls: (server: NIOSSLContext, client: NIOSSLContext)? = nil, rebuildCoverage: Bool = false,
                  credentials: @escaping @Sendable (DeviceID) async throws -> String = { _ in "tcp-test" }) async throws {
        let version = UInt8(IMProtocolVersion.current)
        let limits = try FrameLimits(maximumPayloadBytes: 4096, acceptedVersions: [0, version])
        let authenticator = authenticator ?? TCPAccountAuthenticator(user: user)
        let registries = (0..<(separateGateways ? 2 : 1)).map { _ in DeviceConnectionRegistry(foregroundFrameLimits: limits) }
        var ingresses: [GatewayRoomSubscriptionIngress] = []
        for registry in registries {
            let authority = GatewayRoomSubscriptionAuthority()
            try await registry.installDeviceRoomProgressStore(store, states: TCPProgressStates(authority: authority))
            ingresses.append(try await registry.configureRoomSubscriptionIngress(authority: authority))
        }
        let subscriptions = Mutex(0)
        let subscribedAccounts = Mutex([UserID]())
        let installedFences = Mutex<[String: RoomSubscriptionFence]>([:])
        var ownerPumps: [RoomSubscriptionDeliveryPump] = []
        var router: TCPAccountClusterRouter?
        let fixtureHost = ActorHostIdentity(hostID: try .init("tcp-owner"), incarnationID: UUID())
        var gatewayIdentities: [GatewayRealtimeIdentity] = []
        let automaticFences = try Dictionary(uniqueKeysWithValues: (foregroundSubscription ? rooms : []).map { room in
            let activation = try automaticOwner?.activation ?? RoomActivationToken(roomID: room, owner: .init(shardID: "tcp-rooms", epoch: 1),
                activationEpoch: try .init(1), host: fixtureHost)
            return (room, RoomSubscriptionFence(activation: activation, subscriptionID: UUID(), generation: 1, baselineSequence: 0))
        })
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        var clients: [any Channel] = []
        var listeners: [any Channel] = []
        do {
        if foregroundSubscription {
            precondition(committed == nil && (automaticOwner == nil || !separateGateways))
            if actorRouting { router = try await TCPAccountClusterRouter.start(ingresses: ingresses) }
            let deliveryRouter = router
            for gatewayIndex in registries.indices {
            let registry = registries[gatewayIndex], ingress = ingresses[gatewayIndex]
            let gateway = await deliveryRouter?.descriptor(gateway: gatewayIndex) ?? GatewayRealtimeDescriptor(identity: .init(nodeID: "tcp-gateway-\(gatewayIndex)", serviceID: "tcp-gateway-\(gatewayIndex)", incarnationID: UUID()),
                endpointReference: Data([1]), address: "127.0.0.1", port: 9000)
            gatewayIdentities.append(gateway.identity)
            let sendDelivery: RoomSubscriptionDeliveryPump.Send = { delivery, shard, _ in
                let result: RoomSubscriptionDeliveryResult
                if let deliveryRouter { result = try await deliveryRouter.send(delivery, gateway: gatewayIndex) }
                else { result = await ingress.applyRoomSubscription(delivery, authenticatedServiceID: "owner", sourceShardID: shard) }
                #expect(result != .stale)
                return result
            }
            let pump: RoomSubscriptionDeliveryPump
            if let automaticHost {
                try await automaticHost.configure(sendBatch: { batch, shard, target in
                    var receipts: [RoomSubscriptionBatchReceipt] = []
                    for delivery in batch.deliveries {
                        receipts.append(.init(fence: delivery.fence,
                            result: try await sendDelivery(delivery, shard, target)))
                    }
                    return .init(receipts: receipts)
                }, maximumCalls: 1)
                pump = try #require(await automaticHost.currentPump())
                let automaticOwner = try #require(automaticOwner)
                try await automaticHost.register(automaticOwner.owner, token: automaticOwner.activation, lifetime: automaticOwner.lifetime)
            } else {
                pump = RoomSubscriptionDeliveryPump(send: sendDelivery)
                await pump.start()
            }
            ownerPumps.append(pump)
            try await registry.configureRoomSubscriptionPorts(.init(gateway: gateway,
                publisher: { .init(host: automaticOwner?.activation.host ?? fixtureHost, authenticatedServiceID: "owner") },
                subscribe: { command, deadline in
                    let token = automaticFences[command.roomID]!.activation
                    subscriptions.withLock { $0 += 1 }
                    subscribedAccounts.withLock { $0.append(command.actorUserID) }
                    if let automaticOwner {
                        let grant = try await automaticOwner.owner.subscribe(gateway: gateway.identity, userID: user,
                            token: token, deadline: deadline)
                        installedFences.withLock { $0["\(gatewayIndex):\(command.roomID.rawValue)"] = grant.fence }
                        return .granted(.init(fence: grant.fence, memberRevision: grant.memberRevision,
                            userBaselineSequence: grant.baselineSequence, deliverySession: testDeliverySession(fence: grant.fence, gateway: gateway.identity, authority: ingress.authority)))
                    }
                    let key = "\(gatewayIndex):\(command.roomID.rawValue)"
                    let generation = installedFences.withLock { ($0[key]?.generation ?? 0) + 1 }
                    let fence = RoomSubscriptionFence(activation: token, subscriptionID: UUID(), generation: generation, baselineSequence: 0)
                    installedFences.withLock { $0["\(gatewayIndex):\(command.roomID.rawValue)"] = fence }
                    return .granted(.init(fence: fence, memberRevision: 1,
                        userBaselineSequence: 0, deliverySession: testDeliverySession(fence: fence, gateway: gateway.identity, authority: ingress.authority)))
                }, reset: { _, _ in .failure(.unavailable) },
                activate: { command, deadline in
                    let token = automaticFences[command.roomID]!.activation
                    if let automaticOwner {
                        try #require(try await automaticOwner.owner.activate(to: pump, descriptor: gateway, userID: user,
                            fence: command.fence, token: token, deadline: deadline))
                        return .activated
                    }
                    let result = await ingress.applyRoomSubscription(.init(fence: command.fence, deliverySequence: 1,
                        authorizationSequence: 1, payload: .baseline(members: [.init(userID: user, memberRevision: 1)])),
                        authenticatedServiceID: "owner", sourceShardID: "tcp-rooms")
                    #expect(result == .appliedThrough(1))
                    return .activated
                }, unsubscribe: { _, _ in .unsubscribed }), ingress: ingress)
            let service = AccountRoomChangeService()
            await registry.configureAccountRoomChanges(service)
            }
        }
            if actorRouting && router == nil { router = try await TCPAccountClusterRouter.start(ingresses: ingresses) }
            for registry in registries {
                let listener = try await ServerBootstrap(group: group).childChannelInitializer { channel in
                    do {
                        let connectionID = UUID()
                        let stream = GatewayByteStream(frameLimits: limits,
                            session: .init(limits: try .init(maximumInFlightRequests: 4),
                                authenticator: authenticator, capabilityProfile: "base",
                                commandAdmission: AllowingGatewayCommandAdmission()),
                            handler: TCPAccountCommands(registry: registry, connectionID: connectionID, messages: messageCommands), connectionID: connectionID, registry: registry)
                        if let tls { try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls.server)) }
                        try channel.pipeline.syncOperations.addHandler(NIOGatewayChannelHandler(stream: stream,
                            maximumQueuedInboundBytes: 16_384, maximumQueuedInboundChunks: 16,
                            authenticationTimeoutMilliseconds: 30_000, idleTimeoutMilliseconds: 30_000,
                            transportMetrics: GatewayTransportMetrics()))
                        return channel.eventLoop.makeSucceededFuture(())
                    } catch { return channel.eventLoop.makeFailedFuture(error) }
                }.bind(host: "127.0.0.1", port: 0).get()
                listeners.append(listener)
            }
            var receivers: [AsyncThrowingStream<IMEnvelope, Error>.Iterator] = []
            var devices: [DeviceID] = []
            var coverageEpochs: [Data] = []
            for index in 0..<2 {
                let port = try #require(listeners[index % listeners.count].localAddress?.port)
                let output = AsyncThrowingStream<IMEnvelope, Error>.makeStream()
                let client = try await ClientBootstrap(group: group).channelInitializer { channel in
                    do {
                        if let tls { try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: tls.client, serverHostname: "localhost")) }
                        try channel.pipeline.syncOperations.addHandler(TCPAccountFrameReader(limits: limits, output: output.continuation))
                        return channel.eventLoop.makeSucceededFuture(())
                    } catch { return channel.eventLoop.makeFailedFuture(error) }
                }.connect(host: "127.0.0.1", port: port).get()
                clients.append(client)
                let device = DeviceID(uuid: UUID()); devices.append(device)
                var reader = output.stream.makeAsyncIterator()
                var hello = IMEnvelope(); hello.requestID = 1
                hello.clientHello.deviceID = try device.requireWireBytes()
                hello.clientHello.supportedProtocolVersions = [UInt32(version)]
                hello.clientHello.supportedCapabilityProfiles = ["base"]
                try await send(hello, version: 0, limits: limits, channel: client)
                guard case .serverHello? = try await reader.next()?.body else { throw RoomRecoveryReadError.corruptPersistence }
                var auth = IMEnvelope(); auth.requestID = 2; auth.protocolVersion = UInt32(version)
                auth.authenticate.accessToken = try await credentials(device); auth.authenticate.deviceID = try device.requireWireBytes()
                try await send(auth, version: version, limits: limits, channel: client)
                guard case .authenticated? = try await reader.next()?.body else { throw RoomRecoveryReadError.corruptPersistence }
                if foregroundSubscription {
                    var start = IMEnvelope(); start.requestID = 10; start.protocolVersion = UInt32(version)
                    start.accountRoomChangesStart = .init()
                    var ready = false
                    let deadline = ContinuousClock.now + .seconds(3)
                    while !ready, ContinuousClock.now < deadline {
                        try await send(start, version: version, limits: limits, channel: client)
                        while let response = try await reader.next() {
                            if case .accountRoomChangesReady(let grant) = response.body { coverageEpochs.append(grant.connectionEpoch); ready = true; break }
                            if case .error = response.body {
                                try #require(response.error.code == "UNAVAILABLE" && response.error.retryable)
                                break
                            }
                            guard case .realtimeCoverage = response.body else { throw RoomRecoveryReadError.corruptPersistence }
                        }
                        start.requestID += 1
                        await Task.yield()
                    }
                    try #require(ready)
                    if index == 0 { #expect(subscriptions.withLock { $0 } == 0) }
                    try #require(rooms.count == 1, "foreground fixture has one visible room")
                    var subscribe = IMEnvelope(); subscribe.requestID = 30; subscribe.protocolVersion = UInt32(version)
                    subscribe.groupEventSubscribe.roomID = try rooms[0].requireWireBytes()
                    subscribe.groupEventSubscribe.afterRoomSequence = 0
                    try await send(subscribe, version: version, limits: limits, channel: client)
                    var subscribed = false
                    while let response = try await reader.next() {
                        if case .groupEventSubscribed = response.body { subscribed = true; break }
                        if case .error = response.body { Issue.record("foreground subscription rejected: \(response.error.code)"); break }
                    }
                    try #require(subscribed)
                }
                receivers.append(reader)
            }
            if foregroundSubscription {
                #expect(subscriptions.withLock { $0 } == rooms.count * registries.count, "subscribed accounts: \(subscribedAccounts.withLock { $0 })")
            }
            if rebuildCoverage {
                // The foreground subscription stays live across the account reset.
                func isForegroundBaseline(_ frame: IMEnvelope) -> Bool {
                    guard case .groupEventAvailable(let hint) = frame.body else { return false }
                    return rooms.contains { $0.wireBytes == hint.roomID }
                        && !hint.hasSingleEvent && hint.liveEvents.isEmpty && hint.highWatermark == 0
                }
                for registry in registries { await registry.invalidateAccountRoomCoverage() }
                for index in clients.indices {
                    var resetReceived = false
                    while let frame = try await receivers[index].next() {
                        if case .accountRoomResyncRequired(let reset) = frame.body {
                            #expect(reset.connectionEpoch == coverageEpochs[index])
                            resetReceived = true; break
                        }
                        if case .realtimeCoverage = frame.body { continue }
                        guard isForegroundBaseline(frame) else {
                            throw RoomRecoveryReadError.corruptPersistence
                        }
                    }
                    try #require(resetReceived)
                    var start = IMEnvelope(); start.protocolVersion = UInt32(version); start.requestID = 100
                    start.accountRoomChangesStart = .init()
                    var ready = false
                    let deadline = ContinuousClock.now + .seconds(3)
                    while !ready, ContinuousClock.now < deadline {
                        try await send(start, version: version, limits: limits, channel: clients[index])
                        while let response = try await receivers[index].next() {
                            if case .accountRoomChangesReady(let grant) = response.body {
                                #expect(grant.connectionEpoch != coverageEpochs[index])
                                ready = true; break
                            }
                            if case .error(let error) = response.body {
                                try #require(error.code == "UNAVAILABLE" && error.retryable); break
                            }
                            if isForegroundBaseline(response) { continue }
                            guard case .realtimeCoverage = response.body else { throw RoomRecoveryReadError.corruptPersistence }
                        }
                        start.requestID += 1
                        await Task.yield()
                    }
                    try #require(ready)
                    #expect(clients[index].isActive)
                }
                #expect(subscriptions.withLock { $0 } == rooms.count * registries.count)
            }
            let committedOnline = try await commitOnline?(try #require(listeners.first?.localAddress?.port))
            if let automaticOwner, automaticHost == nil {
                let report = try await automaticOwner.owner.drain(token: automaticOwner.activation, deadline: .now + .seconds(5))
                try #require(report.consumedThrough == 1)
                try #require(report.observedHighWatermark == 1)
                await automaticOwner.owner.signalDelivery()
            }
            var fences: [RoomSubscriptionFence] = []
            var oldFences: [Int: RoomSubscriptionFence] = [:]
            for room in rooms {
                let activation = try automaticFences[room]?.activation ?? committed?.activation ?? RoomActivationToken(roomID: room, owner: .init(shardID: "tcp-rooms", epoch: 1),
                    activationEpoch: try .init(1), host: .init(hostID: try .init("tcp-owner"), incarnationID: UUID()))
                let shard = activation.owner.shardID
                #expect(activation.roomID == room)
                let defaultPayload = try TestWirePayloads.roomAcceptedData(
                    roomID: room.uuidValue ?? UUID(),
                    roomSequence: 1,
                    timelineSequence: 1,
                    senderUserID: user.uuidValue ?? UUID()
                )
                for (index, ingress) in ingresses.enumerated() {
                    var fence = foregroundSubscription ? (installedFences.withLock { $0["\(index):\(room.rawValue)"] } ?? automaticFences[room]!) : RoomSubscriptionFence(activation: activation, subscriptionID: UUID(), generation: 1, baselineSequence: 0)
                    if !foregroundSubscription {
                        #expect(await ingress.installTestSession(fence: fence, sourceShardID: shard, serviceID: "owner"))
                        let member = committed?.member ?? RoomSubscriptionMember(userID: user, memberRevision: 1)
                        let baseline = RoomSubscriptionDelivery(fence: fence, deliverySequence: 1,
                            authorizationSequence: 1, payload: .baseline(members: [member]))
                        if let router { #expect(try await router.send(baseline, gateway: index) == .appliedThrough(1)) }
                        else { #expect(await ingress.applyRoomSubscription(baseline,
                            authenticatedServiceID: "owner", sourceShardID: shard) == .appliedThrough(1)) }
                    }
                    let member = committed?.member ?? RoomSubscriptionMember(userID: user, memberRevision: 1)
                    if injectOldActivation || retiredActivation != nil {
                        let remote = try #require(router)
                        let oldFence = retiredActivation.map { RoomSubscriptionFence(activation: $0,
                            subscriptionID: UUID(), generation: 1, baselineSequence: 0) } ?? fence
                        if room == rooms[0] { oldFences[index] = oldFence }
                        if retiredActivation == nil {
                            let replacement = RoomSubscriptionFence(activation: .init(roomID: room,
                                owner: oldFence.activation.owner, activationEpoch: try .init(2),
                                host: oldFence.activation.host),
                                subscriptionID: UUID(), generation: 1, baselineSequence: 0)
                            if foregroundSubscription {
                                let session = testDeliverySession(fence: replacement, gateway: gatewayIdentities[index],
                                    authority: ingress.authority)
                                try #require(await ingress.install(fence: replacement, sourceShardID: shard,
                                    serviceID: "owner", session: session))
                            } else {
                                try #require(await ingress.installTestSession(fence: replacement, sourceShardID: shard,
                                    serviceID: "owner"))
                            }
                            let baseline = RoomSubscriptionDelivery(fence: replacement, deliverySequence: 1,
                                authorizationSequence: 1, payload: .baseline(members: [member]))
                            #expect(try await remote.send(baseline, gateway: index) == .appliedThrough(1))
                            fence = replacement
                        } else {
                            #expect(oldFence.activation != fence.activation)
                            #expect(oldFence.activation.activationEpoch < fence.activation.activationEpoch)
                        }
                        let stalePayload = try TestWirePayloads.roomAcceptedData(
                            roomID: room.uuidValue ?? UUID(),
                            roomSequence: 99,
                            timelineSequence: 99,
                            senderUserID: user.uuidValue ?? UUID(),
                            text: "stale"
                        )
                        let staleEvent = RealtimeRoomEvent(roomID: room, highWatermark: 99,
                            sourceEventID: .init(uuid: UUID()), roomSequence: 99,
                            projectionKind: "message", payload: stalePayload, recipientUserIDs: [user])
                        let late = RoomSubscriptionDelivery(fence: oldFence, deliverySequence: 2,
                            authorizationSequence: 1, payload: .event(staleEvent, members: [member]))
                        #expect(try await remote.send(late, gateway: index) == .stale)
                    }
                    fences.append(fence)
                    let event = committedOnline ?? committed?.event ?? RealtimeRoomEvent(roomID: room, highWatermark: 1, sourceEventID: .init(uuid: UUID()),
                        roomSequence: 1, projectionKind: "message", payload: defaultPayload, recipientUserIDs: [user])
                    let delivery = RoomSubscriptionDelivery(fence: fence, deliverySequence: 2,
                        authorizationSequence: 1, payload: .event(event, members: [member]))
                    if automaticOwner == nil {
                    if let router { #expect(try await router.send(delivery, gateway: index) == .appliedThrough(2)) }
                    else { #expect(await ingress.applyRoomSubscription(delivery,
                        authenticatedServiceID: "owner", sourceShardID: shard) == .appliedThrough(2)) }
                    }
                }
                for index in receivers.indices {
                    var delivered: IMEnvelope?
                    while let frame = try await receivers[index].next() {
                        if case .realtimeCoverage = frame.body { continue }
                        if case .groupEventAvailable(let hint) = frame.body, !hint.hasSingleEvent && hint.liveEvents.isEmpty {
                            #expect(rooms.contains(where: { $0.wireBytes == hint.roomID }) && hint.highWatermark <= 1)
                            continue
                        }
                        delivered = frame
                        break
                    }
                    guard case .groupEventAvailable(let hint)? = delivered?.body else {
                        throw RoomRecoveryReadError.corruptPersistence
                    }
                    #expect(hint.roomID == room.wireBytes && hint.highWatermark == 1 && hint.hasSingleEvent)
                    let expectedPayload = committedOnline?.payload ?? committed?.event.payload ?? defaultPayload
                    #expect(try hint.singleEvent.payload == IMRoomEventPayload(serializedBytes: expectedPayload))
                }
            }
            for index in clients.indices {
                var request = IMEnvelope(); request.requestID = 3; request.protocolVersion = UInt32(version)
                request.deviceRoomProgressReport = .init()
                request.deviceRoomProgressReport.rooms = try rooms.map { room in
                    var cursor = IMDeviceRoomCursor(); cursor.roomID = try room.requireWireBytes()
                    cursor.appliedThrough = index == 0 ? 1 : 0; return cursor
                }
                try await send(request, version: version, limits: limits, channel: clients[index])
                guard case .deviceRoomProgressRecorded(let confirmed) = try await nextCommandResponse(
                    &receivers[index], requestID: 3, rooms: rooms).body else {
                    throw RoomRecoveryReadError.corruptPersistence
                }
                #expect(confirmed.rooms == request.deviceRoomProgressReport.rooms)
                #expect(try await store.load(userID: user, deviceID: devices[index], roomIDs: rooms) ==
                    Dictionary(uniqueKeysWithValues: rooms.map { ($0, index == 0 ? UInt64(1) : UInt64(0)) }))
            }
            if automaticOwner == nil {
            for (index, ingress) in ingresses.enumerated() {
                let revoke = RoomSubscriptionDelivery(fence: fences[index], deliverySequence: 3,
                    authorizationSequence: 2, payload: .revoke(userID: user, memberRevision: committed?.member.memberRevision ?? 1))
                if let router { #expect(try await router.send(revoke, gateway: index) == .appliedThrough(3)) }
                else { #expect(await ingress.applyRoomSubscription(revoke,
                    authenticatedServiceID: "owner", sourceShardID: fences[0].activation.owner.shardID) == .appliedThrough(3)) }
            }
            if let router {
                for (index, oldFence) in oldFences {
                    let oldMember = RoomSubscriptionMember(userID: user, memberRevision: committed?.member.memberRevision ?? 1)
                    let lateGrant = RoomSubscriptionDelivery(fence: oldFence, deliverySequence: 3,
                        authorizationSequence: 2, payload: .grant(member: oldMember, baselineSequence: 0))
                    #expect(try await router.send(lateGrant, gateway: index) == .stale)
                    let lateBaseline = RoomSubscriptionDelivery(fence: oldFence, deliverySequence: 1,
                        authorizationSequence: 1, payload: .baseline(members: [oldMember]))
                    #expect(try await router.send(lateBaseline, gateway: index) == .stale)
                    #expect(await ingresses[index].authority.captureOnlinePermits(roomID: rooms[0]).isEmpty)
                }
            }
            for index in clients.indices {
                var revoked = IMEnvelope(); revoked.requestID = 4; revoked.protocolVersion = UInt32(version)
                revoked.deviceRoomProgressReport = .init()
                var cursor = IMDeviceRoomCursor(); cursor.roomID = try rooms[0].requireWireBytes(); cursor.appliedThrough = 1
                revoked.deviceRoomProgressReport.rooms = [cursor]
                try await send(revoked, version: version, limits: limits, channel: clients[index])
                guard case .error(let denial) = try await nextCommandResponse(&receivers[index], requestID: 4, rooms: rooms).body else { throw RoomRecoveryReadError.corruptPersistence }
                #expect(denial.code == "FORBIDDEN" && !denial.retryable)
                var heartbeat = IMEnvelope(); heartbeat.requestID = 5; heartbeat.protocolVersion = UInt32(version); heartbeat.heartbeat = .init()
                try await send(heartbeat, version: version, limits: limits, channel: clients[index])
                guard case .heartbeatAck = try await nextCommandResponse(&receivers[index], requestID: 5, rooms: rooms).body else { throw RoomRecoveryReadError.corruptPersistence }
            }
            }
            for pump in ownerPumps { await pump.close() }
            for client in clients { try await client.close().get() }
            for listener in listeners { try await listener.close().get() }
            for registry in registries { await registry.shutdownRealtimeRecovery() }
            await router?.stop()
            try await group.shutdownGracefully()
        } catch {
            for pump in ownerPumps { await pump.close() }
            for client in clients { try? await client.close().get() }
            for listener in listeners { try? await listener.close().get() }
            for registry in registries { await registry.shutdownRealtimeRecovery() }
            await router?.stop()
            try? await group.shutdownGracefully()
            throw error
        }
    }
    private func nextCommandResponse(_ reader: inout AsyncThrowingStream<IMEnvelope, Error>.Iterator,
        requestID: UInt64, rooms: [RoomID]) async throws -> IMEnvelope {
        while let envelope = try await reader.next() {
            if envelope.requestID == requestID { return envelope }
            if case .realtimeCoverage = envelope.body { continue }
            guard case .groupEventAvailable(let hint) = envelope.body,
                  rooms.contains(where: { $0.wireBytes == hint.roomID }),
                  hint.highWatermark <= 1, !hint.hasSingleEvent, hint.liveEvents.isEmpty else {
                throw RoomRecoveryReadError.corruptPersistence
            }
        }
        throw RoomRecoveryReadError.corruptPersistence
    }

    private func send(_ envelope: IMEnvelope, version: UInt8, limits: FrameLimits, channel: any Channel) async throws {
        let bytes = try FrameCodec.encode(ServerProtobufFrameCodec.encode(envelope, frameVersion: version), limits: limits)
        var buffer = channel.allocator.buffer(capacity: bytes.count); buffer.writeBytes(bytes)
        try await channel.writeAndFlush(buffer).get()
    }

    func sendOperationOverTCP(port: Int, token: String, device: DeviceID,
                              command: MessageSendOperationCommand) async throws -> MessageSendOperationRecoveryResult {
        let version = UInt8(IMProtocolVersion.current)
        let limits = try FrameLimits(maximumPayloadBytes: 4096, acceptedVersions: [0, version])
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        var client: (any Channel)?
        do {
            let output = AsyncThrowingStream<IMEnvelope, Error>.makeStream()
            let channel = try await ClientBootstrap(group: group).channelInitializer { channel in
                do {
                    try channel.pipeline.syncOperations.addHandler(TCPAccountFrameReader(limits: limits, output: output.continuation))
                    return channel.eventLoop.makeSucceededFuture(())
                } catch { return channel.eventLoop.makeFailedFuture(error) }
            }.connect(host: "127.0.0.1", port: port).get()
            client = channel
            var reader = output.stream.makeAsyncIterator()
            var hello = IMEnvelope(); hello.requestID = 1
            hello.clientHello.deviceID = try device.requireWireBytes()
            hello.clientHello.supportedProtocolVersions = [UInt32(version)]
            hello.clientHello.supportedCapabilityProfiles = ["base"]
            hello.clientHello.supportsMessageSendOperations = true
            try await send(hello, version: 0, limits: limits, channel: channel)
            guard case .serverHello? = try await reader.next()?.body else { throw RoomRecoveryReadError.corruptPersistence }
            var auth = IMEnvelope(); auth.requestID = 2; auth.protocolVersion = UInt32(version)
            auth.authenticate.deviceID = try device.requireWireBytes(); auth.authenticate.accessToken = token
            try await send(auth, version: version, limits: limits, channel: channel)
            guard case .authenticated? = try await reader.next()?.body else { throw RoomRecoveryReadError.corruptPersistence }
            var request = IMEnvelope(); request.requestID = 3; request.protocolVersion = UInt32(version)
            request.messageSendOperation = try MessageSendOperationWireCodec.encode(command: command)
            try await send(request, version: version, limits: limits, channel: channel)
            guard case .messageSendOperationResult(let wire)? = try await reader.next()?.body else { throw RoomRecoveryReadError.corruptPersistence }
            let result = try MessageSendOperationWireCodec.decode(result: wire)
            try await channel.close().get()
            try await group.shutdownGracefully()
            return result
        } catch {
            try? await client?.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

private final class TCPMembershipProjectionProbe: RealtimeJournalProjectionHandler, Sendable {
    let entries = Mutex<[RealtimeJournalProjectionEntry]>([])
    func applyJournalProjection(_ batch: RealtimeJournalProjectionBatch,
                                authenticatedServiceID: String) -> RealtimeJournalProjectionResult {
        #expect(authenticatedServiceID == "owner")
        guard case .changes(_, _, let incoming) = batch.payload else { return .invalid }
        entries.withLock { $0.append(contentsOf: incoming) }
        return .snapshotRequired
    }
}
private struct TCPAccountAuthenticator: GatewayAuthenticator {
    let user: UserID
    func authenticateSession(accessToken: String, deviceID: DeviceID) async throws -> GatewayAuthentication { .init(userID: user, expiresAt: nil) }
}
private struct TCPAccountCommands: GatewayCommandHandler {
    let registry: DeviceConnectionRegistry
    let connectionID: UUID
    let messages: GatewayMessageCommands?
    func handle(envelope: IMEnvelope, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        if case .messageSendOperation(let wire) = envelope.body, let messages {
            return try await messages.send(wire, identity: identity)
        }
        guard case .accountRoomChangesStart = envelope.body else { throw RoomRecoveryReadError.invalidRequest }
        var response = IMEnvelope()
        do {
            let epoch = try await registry.startAccountRoomChanges(connectionID: connectionID, userID: identity.userID)
            response.accountRoomChangesReady.connectionEpoch = try #require(UUID(uuidString: epoch)).wireBytes
        } catch AccountRoomChangeService.Failure.closed, AccountRoomChangeService.Failure.staleConnection {
            response.error.code = "UNAVAILABLE"; response.error.retryable = true
        } catch RealtimePublicationBackpressure.receiverQueue {
            response.error.code = "UNAVAILABLE"; response.error.retryable = true
        } catch let error as GatewayRoomSubscriptionCoordinationError {
            Issue.record("account startup coordinator failed: \(error)")
            throw error
        }
        return response
    }
}
private final class TCPAccountFrameReader: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    var decoder: FrameDecoder
    let output: AsyncThrowingStream<IMEnvelope, Error>.Continuation
    init(limits: FrameLimits, output: AsyncThrowingStream<IMEnvelope, Error>.Continuation) { decoder = .init(limits: limits); self.output = output }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        do { for frame in try decoder.append(Data(buffer.readableBytesView)) { output.yield(try ServerProtobufFrameCodec.decode(frame)) } }
        catch { output.finish(throwing: error); context.close(promise: nil) }
    }
    func channelInactive(context: ChannelHandlerContext) { output.finish(); context.fireChannelInactive() }
    func errorCaught(context: ChannelHandlerContext, error: Error) { output.finish(throwing: error); context.close(promise: nil) }
}
private actor TCPDeviceProgressStore: DeviceRoomProgressStoring {
    private var devices: [DeviceID: [RoomID: UInt64]] = [:]
    func record(userID: UserID, deviceID: DeviceID, progress: [DeviceRoomProgress]) async throws {
        for item in progress { devices[deviceID, default: [:]][item.roomID] = max(devices[deviceID]?[item.roomID] ?? 0, item.appliedThrough) }
    }
    func load(userID: UserID, deviceID: DeviceID, roomIDs: [RoomID]) async throws -> [RoomID: UInt64] { devices[deviceID, default: [:]].filter { roomIDs.contains($0.key) } }
}

private struct TCPAccountUnusedStates: RoomStateReading {
    func states(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomStateReadResult] {
        throw RoomRecoveryReadError.invalidRequest
    }
}

// Transport-only fixture authority. Production uses the Room query service,
// including rooms with no live Owner subscription; separate tests cover it.
private struct TCPProgressStates: RoomStateReading {
    let authority: GatewayRoomSubscriptionAuthority
    func states(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomStateReadResult] {
        var result: [RoomID: RoomStateReadResult] = [:]
        for room in roomIDs {
            let permits = await authority.captureOnlinePermits(roomID: room)
            result[room] = permits.contains { $0.userID == actorUserID }
                ? .state(try .init(roomID: room, ownerEpoch: 1, viewerMembershipRevision: 1,
                    head: 1, trimmedThrough: 0, readThrough: 0, latestOwnMessageSequence: 0, unreadCount: 0)) : .unavailable
        }
        return result
    }
}
