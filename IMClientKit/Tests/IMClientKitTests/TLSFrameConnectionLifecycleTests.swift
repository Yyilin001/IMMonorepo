#if canImport(Network) && canImport(Security)
import Foundation
import Synchronization
import Network
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("TLS request and generation lifecycle", .timeLimit(.minutes(1)))
struct TLSFrameConnectionLifecycleTests {
    @Test("temporary bootstrap errors retain server classification instead of ending authentication",
        arguments: ["SERVER_BUSY", "UNAVAILABLE", "FORBIDDEN", "UNAUTHENTICATED"])
    func bootstrapErrorClassification(code: String) async throws {
        let retryable = code == "SERVER_BUSY" || code == "UNAVAILABLE"
        let peer = TLSTestPeer(bootstrapRejection: (code, retryable))
        let connection = try makeConnection([peer])
        if code == "UNAUTHENTICATED" {
            await #expect(throws: TLSFrameConnectionError.authenticationFailed) {
                _ = try await authenticate(connection)
            }
        } else {
            await #expect(throws: RealtimeTransportError.server(code: code, retryable: retryable,
                retryAfterSeconds: 1, currentRevision: nil)) {
                _ = try await authenticate(connection)
            }
        }
        #expect(await connection.authenticatedConnectionID() == nil)
        await connection.disconnect()
    }

    @Test("scoped Sync deadlines reach actual admission and response timers", arguments: [false, true])
    func syncDeadlineReachesWire(expiredBeforeDispatch: Bool) async throws {
        let peer = TLSTestPeer()
        let scheduler = AccountWorkScheduler(configuration: .init(ordinaryLimit: 1))
        let connection = try makeConnection([peer], timeout: .seconds(10), scheduler: scheduler)
        try await authenticate(connection)
        let deadline = ContinuousClock.now + (expiredBeforeDispatch ? .milliseconds(-1) : .milliseconds(80))
        var envelope = IMEnvelope(); envelope.requestID = 79
        envelope.protocolVersion = IMProtocolVersion.current; envelope.syncPull.maxRecords = 100
        let frame = try ProtobufFrameCodec.encode(envelope, frameVersion: UInt8(IMProtocolVersion.current))
        let call = Task {
            try await SyncRequestScope.$deadline.withValue(deadline) {
                try await connection.request(frame)
            }
        }
        if !expiredBeforeDispatch { await peer.waitForRequest(79) }
        await #expect(throws: TLSFrameConnectionError.requestTimedOut) { _ = try await call.value }
        await connection.disconnect()
        #expect(await scheduler.snapshot().active == 0)
        await scheduler.closeAndDrain()
    }

    @Test("coverage is scoped to a physical generation and ignores older Ready revisions")
    func coverageRevisionAndConnectionGeneration() async throws {
        let old = TLSTestPeer(), new = TLSTestPeer()
        let connection = try makeConnection([old, new])
        let first = try await authenticate(connection)
        let barrier = Task { try await connection.request(request(71)) }
        await old.waitForRequest(71)
        try await old.coverageBeforeReply(revisions: [(2, true), (3, false), (2, true)], requestID: 71)
        _ = try await barrier.value
        var updates = await connection.realtimeCoverageChanges().makeAsyncIterator()
        let recovering = try #require(await updates.next())
        #expect(recovering.revision == 3 && recovering.status == .recovering)
        #expect(recovering.connectionGeneration == first.connectionID)
        let endedBarrier = Task { try await connection.request(request(73)) }
        await old.waitForRequest(73)
        try await old.coverageTransitionsBeforeReply([
            (4, 2, .ended), (5, 1, .ready), (6, 2, .recovering), (7, 2, .ready),
            (8, 3, .recovering), (9, 3, .ready)
        ], requestID: 73)
        _ = try await endedBarrier.value
        let ended = try #require(await updates.next())
        let reinstalling = try #require(await updates.next())
        let reinstalled = try #require(await updates.next())
        #expect(ended.status == .ended && ended.scopeGeneration == 2)
        #expect(reinstalling.status == .recovering && reinstalling.scopeGeneration == 3 && reinstalling.revision == 8)
        #expect(reinstalled.status == .ready && reinstalled.revision == 9 && reinstalled.highWatermark == 7)
        #expect(reinstalled.subscriptionInstalled && reinstalled.baselineHead == 7)
        #expect(!reinstalled.isCaughtUp(appliedThrough: 6))
        #expect(reinstalled.isCaughtUp(appliedThrough: 7))
        await connection.disconnect()
        #expect(await updates.next() == nil)
        let second = try await authenticate(connection)
        let successor = Task { try await connection.request(request(72)) }
        await new.waitForRequest(72)
        try await new.coverageBeforeReply(revisions: [(1, true)], requestID: 72)
        _ = try await successor.value
        var fresh = await connection.realtimeCoverageChanges().makeAsyncIterator()
        let ready = try #require(await fresh.next())
        #expect(ready.revision == 1 && ready.status == .ready)
        #expect(ready.connectionGeneration == second.connectionID && second.connectionID != first.connectionID)
        await connection.disconnect()
    }

    @Test("late heartbeat heads cannot cross a room scope or physical connection generation")
    func roomProgressHeadsRejectReplacementScopes() async throws {
        let old = TLSTestPeer(), new = TLSTestPeer()
        let connection = try makeConnection([old, new])
        let first = try await authenticate(connection)
        let firstID = try #require(first.connectionID)
        let room = "00000000-0000-0000-0000-000000000001"
        let install = Task { try await connection.request(request(171)) }
        await old.waitForRequest(171)
        try await old.coverageTransitionsBeforeReply([(1, 1, .ready)], requestID: 171, scope: .room)
        _ = try await install.value
        #expect(await connection.roomProgressScope()?.scopeGeneration == 1)
        // The heartbeat's old room scope is replaced before its H arrives.
        let transport = ProtobufSyncTransport(wire: connection, protocolVersion: UInt8(IMProtocolVersion.current),
            durableRoomProgress: { _ in 4 })
        let heartbeat = Task { try await transport.sendHeartbeat() }
        await old.waitForRequest(1)
        try await old.roomProgressReplyAfterReplacement(requestID: 1)
        try await heartbeat.value
        try await connection.acceptRoomProgressHead(roomID: room, scopeGeneration: 2, highWatermark: 8, connectionID: firstID)
        #expect(try await connection.nextGroupEventAvailabilityHint().highWatermark == 8)
        // Matching room and scope nonce still cannot reuse the retired socket.
        await connection.disconnect()
        let second = try await authenticate(connection)
        let secondID = try #require(second.connectionID)
        let successor = Task { try await connection.request(request(173)) }
        await new.waitForRequest(173)
        try await new.coverageTransitionsBeforeReply([(1, 2, .ready)], requestID: 173, scope: .room)
        _ = try await successor.value
        try await connection.acceptRoomProgressHead(roomID: room, scopeGeneration: 2, highWatermark: 100, connectionID: firstID)
        try await connection.acceptRoomProgressHead(roomID: room, scopeGeneration: 2, highWatermark: 9, connectionID: secondID)
        #expect(try await connection.nextGroupEventAvailabilityHint().highWatermark == 9)
        await connection.disconnect()
    }

    @Test("a delayed old-generation operation cannot be registered on a new socket")
    func oldRequestScopeCannotReachNewSocket() async throws {
        let old = TLSTestPeer()
        let new = TLSTestPeer()
        let connection = try makeConnection([old, new])
        let oldSession = try await authenticate(connection)
        let oldID = try #require(oldSession.connectionID)
        await connection.disconnect()
        let newSession = try await authenticate(connection)
        #expect(newSession.connectionID != oldID)
        try await ConnectionRequestScope.$connectionID.withValue(oldID) {
            await #expect(throws: TLSFrameConnectionError.connectionClosed) {
                _ = try await connection.request(request(90))
            }
            await #expect(throws: TLSFrameConnectionError.connectionClosed) {
                _ = try await connection.nextAvailabilityHint()
            }
        }
        let valid = Task { try await connection.request(request(90)) }
        await new.waitForRequest(90)
        try await new.reply([90])
        #expect(try await valid.value.requestID == 90)
        await connection.disconnect()
    }

    @Test("real Network callbacks from a suspended old socket cannot close the new connection")
    func realNetworkOldCallbackIsFenced() async throws {
        let oldPeer = TLSTestPeer()
        let newPeer = TLSTestPeer()
        let server = try TCPCallbackTestServer(peers: [oldPeer, newPeer])
        let port = try await server.start()
        let oldQueue = DispatchQueue(label: "im-test-old-network-callbacks")
        let cancelled = TLSTestPeer()
        let oldReads = NetworkReadObservation()
        let oldBytes = NetworkTLSByteConnection(
            connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp), queue: oldQueue
        )
        let newBytes = NetworkTLSByteConnection(
            connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp), queue: .global()
        )
        let transports = Mutex<[any TLSByteConnection]>([
            ObservedNetworkBytes(bytes: oldBytes, cancellation: cancelled, reads: oldReads), newBytes
        ])
        let connection = TLSFrameConnection(
            connectionFactory: { transports.withLock { $0.removeFirst() } }, frameLimits: try limits()
        )
        var paused = false
        do {
            let oldSession = try await authenticate(connection)
            // Bootstrap has finished. Require the background reader to enter
            // receive before cancelling, so this cannot pass without a late read.
            await oldReads.waitForPendingReceive()
            oldQueue.suspend()
            paused = true
            let closing = Task { await connection.disconnect() }
            await cancelled.waitForCancellation()
            let newSession = try await authenticate(connection)
            #expect(newSession.connectionID != oldSession.connectionID)
            let b = Task { try await connection.request(request(80)) }
            await newPeer.waitForRequest(80)
            #expect(await oldReads.failures == 0)
            oldQueue.resume()
            paused = false
            await closing.value
            #expect(await oldReads.failures == 1)
            #expect(await oldReads.pending == false)
            try await newPeer.reply([80])
            #expect(try await b.value.requestID == 80)
            await connection.disconnect()
            await server.stop()
        } catch {
            if paused { oldQueue.resume() }
            await connection.disconnect()
            await server.stop()
            throw error
        }
    }

    @Test("an already cancelled consumer cannot steal a queued hint", arguments: ["sync", "group", "activity"])
    func cancelledConsumerPreservesQueuedHint(kind: String) async throws {
        let peer = TLSTestPeer()
        let connection = try makeConnection([peer])
        try await authenticate(connection)
        let barrier = Task { try await connection.request(request(70)) }
        await peer.waitForRequest(70)
        try await peer.hintBeforeReply(kind: kind, requestID: 70)
        _ = try await barrier.value
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await readHint(connection, kind: kind)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        try await readHint(connection, kind: kind)
        await connection.disconnect()
    }

    @Test("synchronization acknowledgement drains through reserved capacity while business admission is occupied")
    func syncControlUsesReservedCapacity() async throws {
        let peer = TLSTestPeer()
        let scheduler = AccountWorkScheduler(configuration: .init(ordinaryLimit: 1))
        let occupied = try await scheduler.acquire(.init(service: "business"))
        let connection = try makeConnection([peer], scheduler: scheduler)
        try await authenticate(connection)
        var envelope = IMEnvelope()
        envelope.requestID = 333
        envelope.protocolVersion = IMProtocolVersion.current
        envelope.syncAck = .init()
        let frame = try ProtobufFrameCodec.encode(envelope, frameVersion: UInt8(IMProtocolVersion.current))
        let ack = Task { try await connection.request(frame) }
        await peer.waitForRequest(333)
        #expect(await scheduler.snapshot().active == 2)
        try await peer.reply([333])
        #expect(try await ack.value.requestID == 333)
        #expect(await scheduler.snapshot().active == 1)
        _ = await scheduler.release(occupied)
        await connection.disconnect()
        await scheduler.closeAndDrain()
    }

    private func readHint(_ connection: TLSFrameConnection, kind: String) async throws {
        switch kind {
        case "sync": #expect(try await connection.nextAvailabilityHint().highWatermark == 7)
        case "group": #expect(try await connection.nextGroupEventAvailabilityHint().highWatermark == 7)
        default: _ = try await connection.nextLiveActivityEvent()
        }
    }
    @Test("cancelled A keeps correlation while late A and live B arrive together")
    func lateCancelledResponseDoesNotKillOtherRequest() async throws {
        let peer = TLSTestPeer()
        let connection = try makeConnection([peer])
        try await authenticate(connection)
        let a = Task { try await connection.request(request(10)) }
        await peer.waitForRequest(10)
        a.cancel()
        await #expect(throws: CancellationError.self) { _ = try await a.value }
        let b = Task { try await connection.request(request(11)) }
        await peer.waitForRequest(11)
        try await peer.reply([10, 11])
        #expect(try await b.value.requestID == 11)
        await connection.disconnect()
    }

    @Test("scheduled cancellation retains physical permit until the matching reply drains")
    func scheduledCancellationDoesNotReleaseAdmission() async throws {
        let peer = TLSTestPeer()
        let scheduler = AccountWorkScheduler(configuration: .init(ordinaryLimit: 1))
        let connection = try makeConnection([peer], scheduler: scheduler)
        try await authenticate(connection)
        let first = Task { try await connection.request(request(25)) }
        await peer.waitForRequest(25)
        first.cancel()
        let second = Task { try await connection.request(request(26)) }
        for _ in 0..<10000 { if await scheduler.snapshot().waiting == 1 { break }; await Task.yield() }
        #expect(await scheduler.snapshot().active == 1)
        #expect(await scheduler.snapshot().waiting == 1)
        try await peer.reply([25])
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        await peer.waitForRequest(26)
        try await peer.reply([26])
        #expect(try await second.value.requestID == 26)
        #expect(await scheduler.snapshot().active == 0)
        await connection.disconnect()
        await scheduler.closeAndDrain()
    }

    @Test("cancelled entries occupy the bounded capacity until their matching reply")
    func cancelledEntryRetainsCapacity() async throws {
        let peer = TLSTestPeer()
        let connection = try makeConnection([peer], maximumPendingRequests: 1)
        try await authenticate(connection)
        let a = Task { try await connection.request(request(20)) }
        await peer.waitForRequest(20)
        a.cancel()
        _ = await a.result
        await #expect(throws: TLSFrameConnectionError.tooManyPendingRequests) {
            _ = try await connection.request(request(21))
        }
        try await peer.reply([20], followedByHint: true)
        _ = try await connection.nextAvailabilityHint() // Reader has consumed A.
        let b = Task { try await connection.request(request(21)) }
        await peer.waitForRequest(21)
        try await peer.reply([21])
        #expect(try await b.value.requestID == 21)
        await connection.disconnect()
    }

    @Test("cancelled entries keep their original hard deadline and close that generation")
    func cancelledRequestDeadlineStillRuns() async throws {
        let peer = TLSTestPeer()
        let connection = try makeConnection([peer], timeout: .seconds(1))
        try await authenticate(connection)
        let a = Task { try await connection.request(request(30)) }
        await peer.waitForRequest(30)
        a.cancel()
        _ = await a.result
        let hint = Task { try await connection.nextAvailabilityHint() }
        await #expect(throws: TLSFrameConnectionError.requestTimedOut) { _ = try await hint.value }
        let expectedCommand = try request(30).command
        #expect(await connection.lastTimedOutCommand() == expectedCommand)
        await #expect(throws: TLSFrameConnectionError.notConnected) {
            _ = try await connection.request(request(31))
        }
        await connection.disconnect()
    }

    @Test("an unregistered response remains a protocol failure")
    func unknownResponseStillClosesConnection() async throws {
        let peer = TLSTestPeer()
        let connection = try makeConnection([peer])
        try await authenticate(connection)
        let requestTask = Task { try await connection.request(request(40)) }
        await peer.waitForRequest(40)
        try await peer.reply([999])
        await #expect(throws: TLSFrameConnectionError.connectionClosed) { _ = try await requestTask.value }
        await connection.disconnect()
    }

    @Test("old partial frame bytes and old reader failure cannot touch the replacement", arguments: [false, true])
    func oldReaderCannotCloseOrDecodeNewGeneration(returnOldBytes: Bool) async throws {
        let old = TLSTestPeer(ignoreCancellation: true)
        let new = TLSTestPeer()
        let connection = try makeConnection([old, new])
        try await authenticate(connection)
        let oldBytes = try wireResponse(50)
        await old.push(Data(oldBytes.prefix(8)))
        await old.waitForReceives(4) // Two bootstrap reads, prefix, then suffix.
        let closing = Task { await connection.disconnect() }
        await old.waitForCancellation()
        try await authenticate(connection)
        let b = Task { try await connection.request(request(50)) }
        await new.waitForRequest(50)
        if returnOldBytes { await old.push(Data(oldBytes.dropFirst(8))) }
        else { await old.failReceive() }
        await closing.value // All old callbacks have now passed their fences.
        try await new.reply([50])
        #expect(try await b.value.requestID == 50)
        await connection.disconnect()
    }

    @Test("a delayed send failure from the old socket cannot fail a reused request ID")
    func oldSendFailureCannotCloseNewGeneration() async throws {
        let old = TLSTestPeer(blockedSend: 60)
        let new = TLSTestPeer()
        let connection = try makeConnection([old, new])
        try await authenticate(connection)
        let a = Task { try await connection.request(request(60)) }
        await old.waitForRequest(60)
        let closing = Task { await connection.disconnect() }
        await old.waitForCancellation()
        _ = await a.result
        try await authenticate(connection)
        let b = Task { try await connection.request(request(60)) }
        await new.waitForRequest(60)
        await old.failSend()
        await closing.value
        try await new.reply([60])
        #expect(try await b.value.requestID == 60)
        await connection.disconnect()
    }

    @Test("Ready and recovery boundary share a read; a wrong epoch closes the generation")
    func accountReadyAndGap() async throws {
        let peer = TLSTestPeer()
        let connection = try makeConnection([peer])
        try await authenticate(connection)
        let epoch = UUID()
        var start = IMEnvelope()
        start.protocolVersion = IMProtocolVersion.current
        start.requestID = 95
        start.accountRoomChangesStart = .init()
        let startFrame = try ProtobufFrameCodec.encode(start, frameVersion: UInt8(IMProtocolVersion.current))
        let starting = Task { try await connection.request(startFrame) }
        await peer.waitForRequest(95)
        var ready = IMEnvelope()
        ready.protocolVersion = IMProtocolVersion.current
        ready.requestID = 95
        ready.accountRoomChangesReady.connectionEpoch = epoch.wireBytes
        var notification = IMEnvelope()
        notification.protocolVersion = IMProtocolVersion.current
        notification.accountRoomResyncRequired.connectionEpoch = epoch.wireBytes
        func encode(_ envelope: IMEnvelope) throws -> Data {
            try FrameCodec.encode(ProtobufFrameCodec.encode(envelope, frameVersion: UInt8(IMProtocolVersion.current)), limits: limits())
        }
        var bytes = try encode(ready)
        bytes.append(try encode(notification))
        await peer.push(bytes)
        _ = try await starting.value
        #expect(try await connection.nextAccountRoomChange() == .resyncRequired(epoch: epoch))
        notification.accountRoomResyncRequired.connectionEpoch = UUID().wireBytes
        await peer.push(try encode(notification))
        await #expect(throws: TLSFrameConnectionError.self) { try await connection.nextAccountRoomChange() }
        await connection.disconnect()
    }

    @Test("cancelled account Start cannot leave an unconsumed listener alive")
    func cancelledAccountStartCloses() async throws {
        let peer = TLSTestPeer()
        let connection = try makeConnection([peer])
        try await authenticate(connection)
        var start = IMEnvelope()
        start.protocolVersion = IMProtocolVersion.current
        start.requestID = 96
        start.accountRoomChangesStart = .init()
        let frame = try ProtobufFrameCodec.encode(start, frameVersion: UInt8(IMProtocolVersion.current))
        let starting = Task { try await connection.request(frame) }
        await peer.waitForRequest(96)
        starting.cancel()
        await #expect(throws: CancellationError.self) { try await starting.value }
        var ready = IMEnvelope()
        ready.protocolVersion = IMProtocolVersion.current
        ready.requestID = 96
        ready.accountRoomChangesReady.connectionEpoch = UUID().wireBytes
        await peer.push(try FrameCodec.encode(ProtobufFrameCodec.encode(ready, frameVersion: UInt8(IMProtocolVersion.current)), limits: limits()))
        await peer.waitForCancellation()
        await #expect(throws: TLSFrameConnectionError.notConnected) { try await connection.nextAccountRoomChange() }
        await connection.disconnect()
    }

    @Test("account coverage replaces its epoch on the same authenticated frame connection")
    func accountCoverageReplacementPreservesAuthenticatedConnection() async throws {
        let old = UUID(), next = UUID()
        let starts = Mutex(0)
        let peer = TLSTestPeer(commandResponder: { request in
            var response = IMEnvelope()
            response.requestID = request.requestID
            response.protocolVersion = IMProtocolVersion.current
            response.accountRoomChangesReady.connectionEpoch = starts.withLock { count in
                count += 1
                return (count == 1 ? old : next).wireBytes
            }
            return response
        })
        let connection = try makeConnection([peer])
        let session = try await authenticate(connection)
        let identity = try #require(session.connectionID)
        let wire: any AuthenticatedFrameTransport = connection
        #expect(await wire.authenticatedConnectionID() == identity)
        #expect(await wire.negotiatedProtocolVersion() == session.protocolVersion)
        #expect(await connection.negotiatedProtocolVersion() == session.protocolVersion)
        let transport = ProtobufSyncTransport(wire: connection, protocolVersion: UInt8(IMProtocolVersion.current))
        #expect(try await transport.startAccountRoomChanges() == old)
        var reset = IMEnvelope(); reset.protocolVersion = IMProtocolVersion.current
        reset.accountRoomResyncRequired.connectionEpoch = old.wireBytes
        try await peer.push(FrameCodec.encode(ProtobufFrameCodec.encode(reset,
            frameVersion: UInt8(IMProtocolVersion.current)), limits: limits()))
        #expect(try await connection.nextAccountRoomChange() == .resyncRequired(epoch: old))
        #expect(try await transport.startAccountRoomChanges() == next)
        var notification = IMEnvelope(); notification.protocolVersion = IMProtocolVersion.current
        notification.accountRoomResyncRequired.connectionEpoch = next.wireBytes
        try await peer.push(FrameCodec.encode(ProtobufFrameCodec.encode(notification,
            frameVersion: UInt8(IMProtocolVersion.current)), limits: limits()))
        #expect(try await connection.nextAccountRoomChange() == .resyncRequired(epoch: next))
        #expect(await connection.authenticatedConnectionID() == identity)
        #expect(await wire.authenticatedConnectionID() == identity)
        #expect(await wire.negotiatedProtocolVersion() == session.protocolVersion)
        #expect(starts.withLock { $0 } == 2)
        await connection.disconnect()
    }

    private func makeConnection(_ peers: [TLSTestPeer], timeout: Duration = .seconds(10), maximumPendingRequests: Int = 8, scheduler: AccountWorkScheduler? = nil) throws -> TLSFrameConnection {
        let factory = TLSTestFactory(peers: peers)
        return TLSFrameConnection(connectionFactory: { factory.next() }, frameLimits: try limits(), requestTimeout: timeout, maximumPendingRequests: maximumPendingRequests, workScheduler: scheduler)
    }
    @discardableResult
    private func authenticate(_ connection: TLSFrameConnection) async throws -> AuthenticatedClientSession {
        try await connection.connectAndAuthenticate(accessToken: "fixture-access", deviceID: .init("00000000-0000-4000-8000-000000000f02"), supportedCapabilityProfiles: ["base"])
    }
}

private func limits() throws -> FrameLimits {
    try .init(maximumPayloadBytes: 65_536, acceptedVersions: [0, UInt8(IMProtocolVersion.current)])
}
private func request(_ id: UInt64) throws -> Frame {
    var envelope = IMEnvelope()
    envelope.requestID = id
    envelope.protocolVersion = IMProtocolVersion.current
    envelope.heartbeat = .init()
    return try ProtobufFrameCodec.encode(envelope, frameVersion: UInt8(IMProtocolVersion.current))
}
private func wireResponse(_ id: UInt64) throws -> Data {
    try FrameCodec.encode(request(id), limits: limits())
}
private final class TLSTestFactory: Sendable {
    let peers: Mutex<[TLSTestPeer]>
    init(peers: [TLSTestPeer]) { self.peers = Mutex(peers) }
    func next() -> any TLSByteConnection {
        peers.withLock { TLSTestBytes(peer: $0.removeFirst()) }
    }
}
private struct TLSTestBytes: TLSByteConnection {
    let peer: TLSTestPeer
    func start() async throws {}
    func send(_ data: Data) async throws { try await peer.send(data) }
    func receive(maximumLength: Int) async throws -> Data { try await peer.receive() }
    func cancel() { Task { await peer.cancel() } }
}
actor TLSTestPeer {
    private let ignoreCancellation: Bool
    private let blockedSend: UInt64?
    private var data: [Data] = []
    private var receiveWaiter: CheckedContinuation<Data, Error>?
    private var sendWaiter: CheckedContinuation<Void, Error>?
    private var requests = Set<UInt64>()
    private var requestObservers: [(UInt64, CheckedContinuation<Void, Never>)] = []
    private var receives = 0
    private var receiveObservers: [(Int, CheckedContinuation<Void, Never>)] = []
    private var cancelled = false
    private var cancellationObservers: [CheckedContinuation<Void, Never>] = []
    private let commandResponder: (@Sendable (IMEnvelope) async throws -> IMEnvelope)?
    private let bootstrapRejection: (code: String, retryable: Bool)?
    init(ignoreCancellation: Bool = false, blockedSend: UInt64? = nil,
         commandResponder: (@Sendable (IMEnvelope) async throws -> IMEnvelope)? = nil,
         bootstrapRejection: (code: String, retryable: Bool)? = nil) {
        self.bootstrapRejection = bootstrapRejection
        self.ignoreCancellation = ignoreCancellation
        self.blockedSend = blockedSend
        self.commandResponder = commandResponder
    }
    func send(_ bytes: Data) async throws {
        var decoder = FrameDecoder(limits: try limits())
        let frame = try #require(decoder.append(bytes).first)
        let envelope = try ProtobufFrameCodec.decode(frame)
        var response = IMEnvelope()
        response.requestID = envelope.requestID
        response.protocolVersion = IMProtocolVersion.current
        switch envelope.body {
        case .clientHello:
            response.serverHello = .init()
            response.serverHello.serverTimeMs = Int64(Date().timeIntervalSince1970 * 1000)
            response.serverHello.selectedProtocolVersion = IMProtocolVersion.current
            response.serverHello.selectedCapabilityProfile = "base"
        case .authenticate(let auth):
            if let rejection = bootstrapRejection {
                response.error.code = rejection.code
                response.error.retryable = rejection.retryable
                response.error.retryAfterSeconds = 1
                break
            }
            response.protocolVersion = IMProtocolVersion.current
            response.authenticated = .init()
            response.authenticated.userID = testUUIDWireBytes("00000000-0000-4000-8000-000000000f01")
            response.authenticated.deviceID = auth.deviceID
            response.authenticated.selectedCapabilityProfile = "base"
        case .presencePublicationControl(let control):
            response.presencePublicationControlled.mode = control.mode
        default:
            if let commandResponder {
                response = try await commandResponder(envelope)
                break
            }
            requests.insert(envelope.requestID)
            let observers = requestObservers.filter { $0.0 == envelope.requestID }
            requestObservers.removeAll { $0.0 == envelope.requestID }
            // Install the failing send continuation before observers resume.
            if envelope.requestID == blockedSend {
                try await withCheckedThrowingContinuation { continuation in
                    sendWaiter = continuation
                    for observer in observers { observer.1.resume() }
                }
            } else { for observer in observers { observer.1.resume() } }
            return
        }
        push(try FrameCodec.encode(ProtobufFrameCodec.encode(response, frameVersion: UInt8(IMProtocolVersion.current)), limits: limits()))
    }
    func receive() async throws -> Data {
        receives += 1
        let observers = receiveObservers.filter { receives >= $0.0 }
        receiveObservers.removeAll { receives >= $0.0 }
        for observer in observers { observer.1.resume() }
        if !data.isEmpty { return data.removeFirst() }
        if cancelled && !ignoreCancellation { throw TLSFrameConnectionError.connectionClosed }
        return try await withCheckedThrowingContinuation { receiveWaiter = $0 }
    }
    func push(_ bytes: Data) {
        if let waiter = receiveWaiter { receiveWaiter = nil; waiter.resume(returning: bytes) }
        else { data.append(bytes) }
    }
    func reply(_ ids: [UInt64], followedByHint: Bool = false) throws {
        var bytes = Data()
        for id in ids { bytes.append(try wireResponse(id)) }
        if followedByHint {
            var hint = IMEnvelope()
            hint.protocolVersion = IMProtocolVersion.current
            hint.syncAvailable = .init()
            hint.syncAvailable.highWatermark = 1
            bytes.append(try FrameCodec.encode(ProtobufFrameCodec.encode(hint, frameVersion: UInt8(IMProtocolVersion.current)), limits: limits()))
        }
        push(bytes)
    }
    func coverageBeforeReply(revisions: [(UInt64, Bool)], requestID: UInt64) throws {
        try coverageTransitionsBeforeReply(revisions.map { ($0.0, 1, $0.1 ? .ready : .recovering) }, requestID: requestID)
    }
    func coverageTransitionsBeforeReply(_ transitions: [(UInt64, UInt64, IMRealtimeCoverage.State)], requestID: UInt64, scope: IMRealtimeCoverage.Scope = .account) throws {
        var bytes = Data()
        for (revision, generation, state) in transitions {
            var envelope = IMEnvelope(); envelope.protocolVersion = IMProtocolVersion.current
            envelope.realtimeCoverage.scope = scope
            envelope.realtimeCoverage.scopeID = testUUIDWireBytes("00000000-0000-0000-0000-000000000001")
            envelope.realtimeCoverage.revision = revision
            envelope.realtimeCoverage.scopeGeneration = generation
            envelope.realtimeCoverage.highWatermark = 7
            envelope.realtimeCoverage.state = state
            envelope.realtimeCoverage.reason = state == .ready ? .unspecified : state == .ended ? .cancelled : .coverageLost
            bytes.append(try FrameCodec.encode(ProtobufFrameCodec.encode(envelope,
                frameVersion: UInt8(IMProtocolVersion.current)), limits: limits()))
        }
        bytes.append(try wireResponse(requestID)); push(bytes)
    }

    func roomProgressReplyAfterReplacement(requestID: UInt64) throws {
        var bytes = Data()
        let room = testUUIDWireBytes("00000000-0000-0000-0000-000000000001")
        for (revision, generation, state) in [(UInt64(2), UInt64(1), IMRealtimeCoverage.State.ended), (3, 2, .ready)] {
            var envelope = IMEnvelope(); envelope.protocolVersion = IMProtocolVersion.current
            envelope.realtimeCoverage.scope = .room
            envelope.realtimeCoverage.scopeID = room
            envelope.realtimeCoverage.revision = revision
            envelope.realtimeCoverage.scopeGeneration = generation
            envelope.realtimeCoverage.highWatermark = 7
            envelope.realtimeCoverage.state = state
            envelope.realtimeCoverage.reason = state == .ended ? .cancelled : .unspecified
            bytes.append(try FrameCodec.encode(ProtobufFrameCodec.encode(envelope,
                frameVersion: UInt8(IMProtocolVersion.current)), limits: limits()))
        }
        var stale = IMGroupEventProgressState()
        stale.roomID = room; stale.scopeGeneration = 1; stale.highWatermark = 99; stale.ready = true
        var reply = IMEnvelope(); reply.protocolVersion = IMProtocolVersion.current; reply.requestID = requestID
        reply.heartbeatAck.serverTimeMs = Int64(Date().timeIntervalSince1970 * 1000)
        reply.heartbeatAck.roomSubscriptionStates = [stale]
        bytes.append(try FrameCodec.encode(ProtobufFrameCodec.encode(reply,
            frameVersion: UInt8(IMProtocolVersion.current)), limits: limits()))
        push(bytes)
    }

    func hintBeforeReply(kind: String, requestID: UInt64) throws {
        var hint = IMEnvelope()
        hint.protocolVersion = IMProtocolVersion.current
        switch kind {
        case "sync":
            hint.syncAvailable = .init()
            hint.syncAvailable.highWatermark = 7
        case "group":
            hint.groupEventAvailable = .init()
            hint.groupEventAvailable.roomID = testUUIDWireBytes("00000000-0000-4000-8000-000000000f03")
            hint.groupEventAvailable.highWatermark = 7
        default:
            hint.presenceChanged = .init()
            hint.presenceChanged.roomID = testUUIDWireBytes("00000000-0000-4000-8000-000000000f03")
            hint.presenceChanged.targetUserID = testUUIDWireBytes("00000000-0000-4000-8000-000000000f01")
        }
        var bytes = try FrameCodec.encode(ProtobufFrameCodec.encode(hint, frameVersion: UInt8(IMProtocolVersion.current)), limits: limits())
        bytes.append(try wireResponse(requestID))
        push(bytes)
    }
    func cancel() {
        cancelled = true
        for observer in cancellationObservers { observer.resume() }
        cancellationObservers.removeAll()
        if !ignoreCancellation { failReceive() }
    }
    func failReceive() {
        receiveWaiter?.resume(throwing: TLSFrameConnectionError.connectionClosed)
        receiveWaiter = nil
    }
    func failSend() {
        sendWaiter?.resume(throwing: TLSFrameConnectionError.connectionFailed)
        sendWaiter = nil
    }
    func waitForRequest(_ id: UInt64) async {
        if requests.contains(id) { return }
        await withCheckedContinuation { requestObservers.append((id, $0)) }
    }
    func waitForReceives(_ count: Int) async {
        if receives >= count { return }
        await withCheckedContinuation { receiveObservers.append((count, $0)) }
    }
    func waitForCancellation() async {
        if cancelled { return }
        await withCheckedContinuation { cancellationObservers.append($0) }
    }
}
// A loopback TCP fixture exercises Network.framework's real callbacks and
// cancellation queue ordering. TLS certificate validation remains an external
// deployment check; production callers cannot select this test-only transport.
private struct ObservedNetworkBytes: TLSByteConnection {
    let bytes: NetworkTLSByteConnection
    let cancellation: TLSTestPeer
    let reads: NetworkReadObservation
    func start() async throws { try await bytes.start() }
    func send(_ data: Data) async throws { try await bytes.send(data) }
    func receive(maximumLength: Int) async throws -> Data {
        await reads.started()
        do {
            let data = try await bytes.receive(maximumLength: maximumLength)
            await reads.finished(failed: false)
            return data
        } catch {
            await reads.finished(failed: true)
            throw error
        }
    }
    func cancel() {
        bytes.cancel()
        Task { await cancellation.cancel() }
    }
}

private actor NetworkReadObservation {
    private(set) var pending = false
    private(set) var failures = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func started() {
        pending = true
        waiter?.resume()
        waiter = nil
    }
    func finished(failed: Bool) {
        pending = false
        if failed { failures += 1 }
    }
    func waitForPendingReceive() async {
        if pending { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

actor TCPCallbackTestServer {
    private let listener: NWListener
    private let peers: [TLSTestPeer]
    private var nextPeer = 0
    private var tasks: [Task<Void, Never>] = []
    private var connections: [NetworkTLSByteConnection] = []
    init(peers: [TLSTestPeer]) throws {
        self.peers = peers
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() async throws -> NWEndpoint.Port {
        listener.newConnectionHandler = { connection in Task { await self.accept(connection) } }
        return try await withCheckedThrowingContinuation { continuation in
            let pending = Mutex<CheckedContinuation<NWEndpoint.Port, Error>?>(continuation)
            listener.stateUpdateHandler = { [listener] state in
                let result: Result<NWEndpoint.Port, Error>
                switch state {
                case .ready:
                    guard let port = listener.port else { return }
                    result = .success(port)
                case .failed, .cancelled: result = .failure(TLSFrameConnectionError.connectionFailed)
                default: return
                }
                let waiter = pending.withLock { value in
                    let waiter = value
                    value = nil
                    return waiter
                }
                listener.stateUpdateHandler = nil
                waiter?.resume(with: result)
            }
            listener.start(queue: .global())
        }
    }
    private func accept(_ connection: NWConnection) {
        guard nextPeer < peers.count else { connection.cancel(); return }
        let peer = peers[nextPeer]
        nextPeer += 1
        let bytes = NetworkTLSByteConnection(connection: connection, queue: .global())
        connections.append(bytes)
        tasks.append(Task {
            do {
                try await bytes.start()
                var decoder = FrameDecoder(limits: try limits())
                while !Task.isCancelled {
                    let chunk = try await bytes.receive(maximumLength: 65_536)
                    for frame in try decoder.append(chunk) {
                        try await peer.send(FrameCodec.encode(frame, limits: limits()))
                        let response = try await peer.receive()
                        try await bytes.send(response)
                    }
                }
            } catch {
                // The fixture expects the old and final sockets to close.
            }
        })
    }
    func stop() async {
        listener.cancel()
        for connection in connections { connection.cancel() }
        for task in tasks { task.cancel() }
        for peer in peers { await peer.cancel() }
        for task in tasks { await task.value }
    }
}
#endif
