import Foundation
import IMClientKit
import IMCore
import IMRealtimeProtocol
import XCTest

/// The disposable harness seeds committed nonempty rooms before registration
/// returns. Every recovery request uses the production TLS connection.
final class IMAppRoomRecoveryScaleTests: XCTestCase {
    func testNonemptyRoomsRecoverAcrossReconnect() async throws {
        guard let count = ProcessInfo.processInfo.environment["IM_ROOM_RECOVERY_SCALE"].flatMap(Int.init) else {
            throw XCTSkip("Requires the disposable room recovery scale harness")
        }
        XCTAssertTrue([0, 50, 129, 1000, 10000].contains(count))
        let account = try await registerLocalAccount(displayName: "Room recovery scale")
        let connection = TLSFrameConnection(endpoint: try .init(host: "localhost", port: 7443),
            frameLimits: try .init(maximumPayloadBytes: 65536, acceptedVersions: [0, UInt8(IMProtocolVersion.current)]))
        let directory = FileManager.default.temporaryDirectory.appending(path: "tls-room-scale-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await LocalStoreBootstrapper(bindingStore: LocalE2EInstallationBindingStore())
            .open(databaseURL: directory.appending(path: "client.sqlite"), userID: account.userID)
        let credentialStore = RecoveryScaleCredentialStore()
        let authMeter = RecoveryScaleAuthMeter(transport: try HTTPDeviceCredentialAuthTransport(
            refreshEndpoint: XCTUnwrap(URL(string: "https://localhost:8443/api/device-credentials/refresh"))))
        let auth = AuthSession(credentialStore: credentialStore,
            transport: authMeter,
            revocationScheduler: DeviceRevocationStore(service: "tls-room-scale-revocations-\(UUID())"))
        let coordinator = RealtimeSessionCoordinator(authSession: auth, connection: connection,
            supportedCapabilityProfiles: ["base"])
        var onlineRoom: RoomID?
        var stage = "authentication"
        do {
            try await auth.establish(account.credentials)
            for cycle in 0..<2 {
                if count == 50 && cycle == 1 {
                    // Exercise a real rotation cheaply before the large-account
                    // run reaches natural expiry. This is not an expiry simulation.
                    _ = try await auth.refresh()
                    print("IM_TLS_ROOM_FORCED_REFRESH_PASSED rooms=50")
                }
                stage = "authentication"
                let start = ContinuousClock.now
                let recoveryDeadline = start.advanced(by: .seconds(max(600, count / 5)))
                var reconnections = 0
                // Keep one meter across connection replacements in this cycle.
                // Otherwise a successful retry hides the traffic before expiry.
                let measured = RecoveryScaleFrameMeter(wire: connection)
                while true {
                    do {
                        let session = try await coordinator.connect()
                        let transport = ProtobufSyncTransport(wire: measured, protocolVersion: session.protocolVersion)
                        let personal = SyncEngine(transport: transport, store: store, capabilityProfile: session.capabilityProfile)
                        stage = "personal-sync"
                        try await synchronizeInitialState(personal)
                        stage = "room-recovery"
                        let engine = RoomRecoveryEngine(transport: transport, latestVisible: transport, store: store,
                            groupEvents: GroupEventSyncEngine(transport: transport, store: store))
                        let runner = RoomRecoveryRunner(engine: engine, source: connection, personalSync: personal)
                        try await withThrowingTaskGroup(of: Void.self) { group in
                            group.addTask { try await runner.run(userID: account.userID) }
                            group.addTask {
                                let deadline = recoveryDeadline
                                var reportedList = false
                                while await engine.phase != .live {
                                    if !reportedList {
                                        let page = try await store.conversationListPage(isArchived: false, limit: 20)
                                        if page.entries.count == min(20, count) {
                                            print("IM_TLS_ROOM_LIST_READY rooms=\(count) cycle=\(cycle) elapsed=\(start.duration(to: .now))")
                                            reportedList = true
                                        }
                                    }
                                    guard ContinuousClock.now < deadline else { throw RealtimeTransportError.unexpectedResponse }
                                    try await Task.sleep(for: .milliseconds(20))
                                }
                                let progress = try await engine.progress()
                                guard progress.directoryComplete, progress.pendingRoomCount == 0 else {
                                    throw RealtimeTransportError.unexpectedResponse
                                }
                            }
                            defer { group.cancelAll() }
                            _ = try await group.next()
                        }
                        let elapsed = start.duration(to: .now)
                        print("IM_TLS_ROOM_RECOVERY_REQUESTS rooms=\(count) cycle=\(cycle) \(await measured.report())")
                        stage = "verification"
                        var cursor: String?, rooms: Set<RoomID> = []
                        repeat {
                            let page = try await readVerificationDirectory(transport: transport, cursor: cursor,
                                deadline: recoveryDeadline)
                            for entry in page.rooms {
                                XCTAssertTrue(rooms.insert(entry.roomID).inserted)
                                let messages = try await store.messages(in: entry.roomID)
                                XCTAssertEqual(messages.count, 1)
                                XCTAssertEqual(messages.first?.text, "tls-scale-message")
                                let applied = try await store.groupEventCursor(roomID: entry.roomID)
                                XCTAssertEqual(applied, 1)
                            }
                            cursor = page.nextCursor
                        } while cursor != nil
                        XCTAssertEqual(rooms.count, count)
                        let ordered = rooms.sorted { $0.rawValue < $1.rawValue }
                        if !ordered.isEmpty { onlineRoom = ordered[min(128, ordered.count - 1)] }
                        await connection.disconnect()
                        print("IM_TLS_ROOM_RECOVERY_SCALE rooms=\(count) cycle=\(cycle) catchup=\(elapsed)")
                        break
                    } catch TLSFrameConnectionError.connectionClosed {
                        // Preserve the SQLite checkpoint and use the production
                        // credential owner to refresh an expired token on reconnect.
                        await coordinator.disconnect()
                        guard ContinuousClock.now < recoveryDeadline, reconnections < 4 else {
                            throw TLSFrameConnectionError.connectionClosed
                        }
                        reconnections += 1
                        print("IM_TLS_ROOM_RECOVERY_RECONNECT rooms=\(count) cycle=\(cycle) attempt=\(reconnections)")
                    }
                }
            }
            if let onlineRoom {
                stage = "online-change"
                try await verifyOnlineChange(connection: connection, coordinator: coordinator, auth: auth, account: account, store: store,
                    roomID: onlineRoom, count: count)
                await connection.disconnect()
                if ProcessInfo.processInfo.environment["IM_ROOM_RECOVERY_MEMBERSHIP_RACE"] == "1" {
                    stage = "membership-race"
                    try await verifyMembershipRace(connection: connection, coordinator: coordinator,
                        account: account, store: store)
                    await coordinator.disconnect()
                }
                if ProcessInfo.processInfo.environment["IM_ROOM_RECOVERY_APP_RECONNECT"] == "1" {
                    stage = "app-automatic-reconnect"
                    try await Self.verifyAppAutomaticReconnect(auth: auth, account: account, roomID: onlineRoom)
                }
                if ProcessInfo.processInfo.environment["IM_ROOM_RECOVERY_SLOW_TLS"] == "1" {
                    stage = "slow-tls"
                    try await verifySlowTLS(connection: connection, coordinator: coordinator, auth: auth,
                        account: account, store: store, roomID: onlineRoom)
                    await coordinator.disconnect()
                }
                if let boundary = ProcessInfo.processInfo.environment["IM_ROOM_RECOVERY_SCAN_RACE"] {
                    stage = "scan-race-\(boundary)"
                    try await verifyScanRace(connection: connection, coordinator: coordinator, auth: auth,
                        account: account, store: store, roomID: onlineRoom, boundary: boundary)
                    await coordinator.disconnect()
                }
                if ProcessInfo.processInfo.environment["IM_ROOM_RECOVERY_DROP_TAIL"] == "1" {
                    stage = "silent-tail"
                    try await verifyOnlineChange(connection: connection, coordinator: coordinator, auth: auth,
                        account: account, store: store, roomID: onlineRoom, count: count,
                        expectedMessageCount: 3, dropTail: true)
                    await coordinator.disconnect()
                    print("IM_TLS_ROOM_SILENT_TAIL_RECOVERY_PASSED")
                }
                if ProcessInfo.processInfo.environment["IM_ROOM_RECOVERY_BROKER_OUTAGE"] == "1" {
                    stage = "broker-outage"
                    try await verifyBrokerOutage(connection: connection, coordinator: coordinator,
                        account: account, store: store)
                    try await verifyOnlineChange(connection: connection, coordinator: coordinator, auth: auth,
                        account: account, store: store, roomID: onlineRoom, count: count, expectedMessageCount: 3)
                    await coordinator.disconnect()
                    print("IM_TLS_ROOM_BROKER_RECOVERY_PASSED")
                }
            }
            print("IM_TLS_ROOM_RECOVERY_SCALE_PASSED rooms=\(count)")
            print("IM_TLS_ROOM_AUTH_REFRESHES count=\(await authMeter.successfulRefreshes)")
            try await credentialStore.delete()
        } catch {
            print("IM_TLS_ROOM_RECOVERY_SCALE_FAILED stage=\(stage)")
            await connection.disconnect()
            try await credentialStore.delete()
            throw error
        }
    }

    private func readVerificationDirectory(transport: ProtobufSyncTransport, cursor: String?,
                                          deadline: ContinuousClock.Instant) async throws -> ClientUserRoomPage {
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw RealtimeTransportError.unexpectedResponse }
            do { return try await transport.userRoomDirectory(cursor: cursor, pageSize: 100) }
            catch RealtimeTransportError.server(code: "RATE_LIMITED", retryable: true,
                                                 retryAfterSeconds: let seconds, currentRevision: _) {
                print("IM_TLS_ROOM_VERIFICATION_RATE_LIMIT retryAfter=\(seconds)")
                try await Task.sleep(for: .seconds(max(1, seconds)))
            }
        }
    }

    private func verifyOnlineChange(connection: TLSFrameConnection, coordinator: RealtimeSessionCoordinator, auth: AuthSession, account: LocalE2EAccountCredentials,
                                    store: GRDBLocalSyncStore, roomID: RoomID, count: Int, expectedMessageCount: Int = 2, dropTail: Bool = false) async throws {
        let session = try await coordinator.connect()
        let transport = ProtobufSyncTransport(wire: connection, protocolVersion: session.protocolVersion)
        let personal = SyncEngine(transport: transport, store: store, capabilityProfile: session.capabilityProfile)
        try await synchronizeInitialState(personal)
        let engine = RoomRecoveryEngine(transport: transport, latestVisible: transport, store: store,
            groupEvents: GroupEventSyncEngine(transport: transport, store: store))
        let loss = RecoveryTailLossSource(connection: connection, roomID: roomID,
            targetHead: UInt64(expectedMessageCount))
        let source: any AccountRoomChangeSource = dropTail ? loss : connection
        let runner = RoomRecoveryRunner(engine: engine, source: source, personalSync: personal,
            integrityInterval: { dropTail ? 5 : 3600 })
        let subscription = try await transport.subscribeToGroupEvents(roomID: roomID,
            afterRoomSequence: try await store.groupEventCursor(roomID: roomID))
        print("IM_TLS_ROOM_ONLINE_SUBSCRIBED head=\(subscription.highWatermark)")
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await runner.run(userID: account.userID) }
            group.addTask {
                while true {
                    let hint = try await loss.nextGroupEventAvailabilityHint()
                    if hint.roomID == roomID {
                        print("IM_TLS_ROOM_ONLINE_HINT head=\(hint.highWatermark) dropTail=\(dropTail)")
                        try await runner.retainOnlineRoomHead(roomID: hint.roomID,
                            highWatermark: hint.highWatermark, userID: account.userID)
                    } else {
                        print("IM_TLS_ROOM_ONLINE_OTHER_ROOM_HINT head=\(hint.highWatermark)")
                    }
                }
            }
            group.addTask {
                let readyDeadline = ContinuousClock.now.advanced(by: .seconds(max(600, count / 5)))
                while await engine.phase != .live {
                    guard ContinuousClock.now < readyDeadline else { throw RealtimeTransportError.unexpectedResponse }
                    try await Task.sleep(for: .milliseconds(20))
                }
                // Establish the selected foreground room at the measured live
                // boundary after account recovery, before arming fault injection.
                let active = try await transport.subscribeToGroupEvents(roomID: roomID,
                    afterRoomSequence: try await store.groupEventCursor(roomID: roomID))
                print("IM_TLS_ROOM_ONLINE_ACTIVE head=\(active.highWatermark)")
                let deadline = ContinuousClock.now.advanced(by: .seconds(30))
                if dropTail { await loss.arm() }
                print("IM_TLS_ROOM_ONLINE_SEND_BEGIN expectedMessages=\(expectedMessageCount) dropTail=\(dropTail)")
                try await sendRecoveryOnlineMessage(transport: transport, connection: connection, auth: auth, account: account, roomID: roomID, deadline: deadline)
                print("IM_TLS_ROOM_ONLINE_SEND_CONFIRMED")
                // The current Owner room hint wakes recovery. Dropped hints
                // never reach requestCatchUp; only the runner's integrity scan
                // can repair the intentionally missing tail.
                while true {
                    let messages = try await store.messages(in: roomID)
                    if messages.count == expectedMessageCount, messages.contains(where: { $0.text == "tls-scale-online" }),
                       try await store.groupEventCursor(roomID: roomID) == UInt64(expectedMessageCount) { break }
                    guard ContinuousClock.now < deadline else {
                        let cursor = try await store.groupEventCursor(roomID: roomID)
                        print("IM_TLS_ROOM_ONLINE_TIMEOUT expectedMessages=\(expectedMessageCount) actualMessages=\(messages.count) cursor=\(cursor) dropTail=\(dropTail)")
                        // Read diagnostics without applying them: manual catch-up must
                        // never turn a missing live notification into a passing test.
                        let page = try await transport.pullGroupEvents(roomID: roomID,
                            afterRoomSequence: cursor, pageSize: 100)
                        print("IM_TLS_ROOM_ONLINE_SERVER_TAIL next=\(page.nextRoomSequence) hasMore=\(page.hasMore)")
                        throw RealtimeTransportError.unexpectedResponse
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                if dropTail {
                    let dropped = await loss.droppedCount
                    let forwarded = await loss.forwardedCount
                    guard dropped > 0, forwarded == 0 else {
                        print("IM_TLS_ROOM_TAIL_INJECTION_FAILED dropped=\(dropped) forwardedTarget=\(forwarded)")
                        throw RealtimeTransportError.unexpectedResponse
                    }
                    print("IM_TLS_ROOM_TAIL_DROPPED count=\(dropped)")
                }
                print("IM_TLS_ROOM_ONLINE_PASSED rooms=\(count) selectedRoomIDRank=\(min(129, count))")
                if ProcessInfo.processInfo.environment["IM_ROOM_RECOVERY_SECONDARY_PORT"] != nil {
                    print("IM_TLS_ROOM_CROSS_GATEWAY_PASSED rooms=\(count)")
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func verifyBrokerOutage(connection: TLSFrameConnection, coordinator: RealtimeSessionCoordinator,
                                    account: LocalE2EAccountCredentials, store: GRDBLocalSyncStore) async throws {
        let session = try await coordinator.connect()
        let transport = ProtobufSyncTransport(wire: connection, protocolVersion: session.protocolVersion)
        let personal = SyncEngine(transport: transport, store: store, capabilityProfile: session.capabilityProfile)
        try await synchronizeInitialState(personal)
        let engine = RoomRecoveryEngine(transport: transport, latestVisible: transport, store: store,
            groupEvents: GroupEventSyncEngine(transport: transport, store: store))
        let runner = RoomRecoveryRunner(engine: engine, source: connection, personalSync: personal,
            integrityInterval: { 3600 })
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await runner.run(userID: account.userID) }
                group.addTask {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(60))
                    while await engine.phase != .live {
                        guard ContinuousClock.now < deadline else { throw RealtimeTransportError.unexpectedResponse }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try await controlRecoveryBroker(action: "stop")
                    // An actual coverageLost error must beat this timeout.
                    try await Task.sleep(for: .seconds(30))
                    throw RealtimeTransportError.unexpectedResponse
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
            throw RealtimeTransportError.unexpectedResponse
        } catch RoomRecoveryEngineError.coverageLost {
            print("IM_TLS_ROOM_BROKER_COVERAGE_LOST")
            try await controlRecoveryBroker(action: "start")
            await coordinator.disconnect()
        } catch {
            await coordinator.disconnect()
            throw error
        }
    }
}

/// Fault injection only after the real TLS inbox has decoded/validated a frame.
/// Drops all copies of one target wake; never changes a pull response or requests
/// catch-up. This tests periodic source reconciliation, not transport gap detection.
private actor RecoveryTailLossSource: AccountRoomChangeSource, GroupEventAvailabilityHintSource {
    let connection: TLSFrameConnection
    let roomID: RoomID
    let targetHead: UInt64
    private(set) var droppedCount = 0
    private(set) var forwardedCount = 0
    private var armed = false
    init(connection: TLSFrameConnection, roomID: RoomID, targetHead: UInt64) {
        self.connection = connection; self.roomID = roomID; self.targetHead = targetHead
    }
    func arm() { armed = true; droppedCount = 0; forwardedCount = 0 }
    func nextAccountRoomChange() async throws -> AccountRoomChange {
        try await connection.nextAccountRoomChange()
    }
    func nextGroupEventAvailabilityHint() async throws -> GroupEventAvailabilityHint {
        while true {
            try Task.checkCancellation()
            let change = try await connection.nextGroupEventAvailabilityHint()
            if armed, change.roomID == roomID, change.highWatermark == targetHead {
                droppedCount += 1
                continue
            }
            // Unrelated rooms and the initial subscription baseline cannot
            // reveal this room's new tail. Count only relevant replacement wakes.
            if armed, change.roomID == roomID, change.highWatermark >= targetHead { forwardedCount += 1 }
            return change
        }
    }
}

private func controlRecoveryBroker(action: String) async throws {
    guard ["stop", "start"].contains(action),
          let url = URL(string: "https://localhost:8443/__fixture__/broker-\(action)") else {
        throw RealtimeTransportError.unexpectedResponse
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 15
    let (_, response) = try await URLSessionAuthHTTPTransport().data(for: request)
    guard response.statusCode == 204 else { throw RealtimeTransportError.unexpectedResponse }
}

func sendRecoveryOnlineMessage(transport: ProtobufSyncTransport, connection: TLSFrameConnection, auth: AuthSession,
                               account: LocalE2EAccountCredentials,
                               roomID: RoomID, deadline: ContinuousClock.Instant) async throws {
    // Use an actual second Gateway when requested, preserving the original
    // receiver connection and its notification consumer.
    let clientID = try ClientMessageID(UUID().uuidString.lowercased())
    guard ContinuousClock.now < deadline else { throw RealtimeTransportError.unexpectedResponse }
    _ = try await HTTPRequestDeadline.run(until: deadline, service: "accountAPI") {
        if let port = ProcessInfo.processInfo.environment["IM_ROOM_RECOVERY_SECONDARY_PORT"].flatMap(UInt16.init) {
            let sender = TLSFrameConnection(endpoint: try .init(host: "localhost", port: port),
                frameLimits: try .init(maximumPayloadBytes: 65536, acceptedVersions: [0, UInt8(IMProtocolVersion.current)]))
            do {
                let credentials = try await auth.realtimeCredentials()
                let session = try await sender.connectAndAuthenticate(accessToken: credentials.accessToken,
                    deviceID: credentials.deviceID, supportedCapabilityProfiles: ["base"])
                try await auth.requireAuthenticatedEpoch(XCTUnwrap(credentials.sessionEpoch))
                let accepted = try await account.sendMessage(roomID: roomID, clientMessageID: clientID,
                    text: "tls-scale-online", auth: auth, connection: sender,
                    transport: ProtobufSyncTransport(wire: sender, protocolVersion: session.protocolVersion))
                await sender.disconnect()
                return accepted
            } catch { await sender.disconnect(); throw error }
        }
        return try await account.sendMessage(roomID: roomID, clientMessageID: clientID,
            text: "tls-scale-online", auth: auth, connection: connection, transport: transport)
    }
}

/// Counts successful real refresh responses without retaining or logging credentials.
private actor RecoveryScaleAuthMeter: AuthTransport {
    let transport: HTTPDeviceCredentialAuthTransport
    private(set) var successfulRefreshes = 0
    init(transport: HTTPDeviceCredentialAuthTransport) { self.transport = transport }
    func refresh(_ request: RefreshRequest) async throws -> AuthCredentials {
        let credentials = try await transport.refresh(request)
        successfulRefreshes += 1
        return credentials
    }
}

/// The XCTest runner has no application Keychain access group. This same-process
/// fixture supplies the atomic credential boundary; App Keychain persistence is
/// exercised by the separate application lifecycle acceptance tests.
private actor RecoveryScaleCredentialStore: CredentialStore {
    private var record: AuthCredentialRecord?
    func load() -> AuthCredentialRecord? { record }
    func save(_ record: AuthCredentialRecord) { self.record = record }
    func delete() { record = nil }
}

/// Counts logical request/response frames at the protobuf boundary. These byte
/// totals exclude handshake, unsolicited notifications, compression and TLS overhead.
private actor RecoveryScaleFrameMeter: AuthenticatedFrameTransport {
    let wire: any AuthenticatedFrameTransport
    private var requests: [UInt16: Int] = [:]
    private var sentBytes = 0
    private var receivedBytes = 0
    init(wire: any AuthenticatedFrameTransport) { self.wire = wire }
    func request(_ frame: Frame) async throws -> Frame {
        requests[frame.command.rawValue, default: 0] += 1
        sentBytes += Frame.headerLength + frame.payload.count
        let response = try await wire.request(frame)
        receivedBytes += Frame.headerLength + response.payload.count
        return response
    }
    func report() -> String {
        let counts = requests.keys.sorted().map { "\($0):\(requests[$0]!)" }.joined(separator: ",")
        return "commands=[\(counts)] logicalSentBytes=\(sentBytes) logicalReceivedBytes=\(receivedBytes)"
    }
}
