@testable import IMServerContracts
import Foundation
import IMCore
import IMRealtimeProtocol
@testable import IMServerInfrastructure
import Testing
@testable import IMServerGateway

private let sessionUserA = try! UserID("00000000-0000-0000-0000-000000000a01")
private let sessionDeviceA2Bytes = UUID(uuidString: "00000000-0000-0000-0000-000000000A02")!.wireBytes
private let sessionDeviceB2Bytes = UUID(uuidString: "00000000-0000-0000-0000-000000000B02")!.wireBytes
private let sessionRoomA3Bytes = UUID(uuidString: "00000000-0000-0000-0000-000000000A03")!.wireBytes
private let sessionCompressionRoomUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000c01")!

struct GatewaySessionTests {
    private let protocolVersion = UInt8(IMProtocolVersion.current)

    enum SessionEnd: CaseIterable { case close, revoke, expire }

    @Test("queued sends and recovery recheck the session before execution",
          arguments: SessionEnd.allCases, [false, true])
    func validatedSendChecksSession(end: SessionEnd, recovery: Bool) async throws {
        let clock = SessionClock(Date(timeIntervalSince1970: 10))
        let expiry = Date(timeIntervalSince1970: 20)
        let session = GatewaySession(limits: try .init(maximumInFlightRequests: 2),
            authenticator: GatewayAuthFake(userID: sessionUserA, expiresAt: expiry),
            capabilityProfile: "base", commandAdmission: AllowingGatewayCommandAdmission(), now: { clock.now })
        let deviceID = UUID().wireBytes
        var hello = IMEnvelope()
        hello.requestID = 1
        hello.clientHello.deviceID = deviceID
        hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        hello.clientHello.supportsMessageSendOperations = true
        _ = try await session.receiveBootstrap(ServerProtobufFrameCodec.encode(hello, frameVersion: 0))
        var auth = IMEnvelope()
        auth.requestID = 2
        auth.protocolVersion = UInt32(protocolVersion)
        auth.authenticate.deviceID = deviceID
        auth.authenticate.accessToken = "opaque"
        _ = try await session.receiveBootstrap(ServerProtobufFrameCodec.encode(auth, frameVersion: protocolVersion))
        var request = IMEnvelope()
        request.requestID = 3
        request.protocolVersion = UInt32(protocolVersion)
        if recovery { request.messageSendOperationRecover = .init() } else { request.messageSendOperation = .init() }
        let frame = try ServerProtobufFrameCodec.encode(request, frameVersion: protocolVersion)
        let identity = try #require(await session.authenticatedIdentity())
        let inbound = GatewayInboundFrame(frame)
        #expect(session.allowsMessageSendDispatchHeader(inbound, negotiatedVersion: protocolVersion))
        #expect(!session.allowsMessageSendDispatchHeader(inbound, negotiatedVersion: protocolVersion &+ 1))
        let send = try await session.validateMessageSendDispatch(inbound, identity: identity)
        let expected: GatewaySessionError
        switch end {
        case .close: await session.close(); expected = .unsupportedCommand
        case .revoke: await session.revokeDevice(); expected = .unsupportedCommand
        case .expire: clock.now = expiry; expected = .sessionExpired
        }
        #expect(!session.allowsMessageSendDispatchHeader(inbound, negotiatedVersion: protocolVersion))
        await #expect(throws: expected) {
            _ = try await send.execute(handler: GatewayCommandFake(), originatingConnectionID: UUID())
        }
    }

    @Test("authenticated heartbeats and business dispatch never repeat credential authentication")
    func steadyStateDoesNotReauthenticate() async throws {
        let auth = CountingSessionAuthenticator()
        let session = GatewaySession(limits: try .init(maximumInFlightRequests: 2),
            authenticator: auth, capabilityProfile: "base", commandAdmission: AllowingGatewayCommandAdmission())
        let device = UUID().wireBytes
        var hello = IMEnvelope(); hello.requestID = 1
        hello.clientHello.deviceID = device
        hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        _ = try await session.receiveBootstrap(ServerProtobufFrameCodec.encode(hello, frameVersion: 0))
        var authenticate = IMEnvelope(); authenticate.requestID = 2
        authenticate.protocolVersion = UInt32(protocolVersion)
        authenticate.authenticate.accessToken = "fixture"; authenticate.authenticate.deviceID = device
        _ = try await session.receiveBootstrap(ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion))
        for id in 3..<103 {
            var request = IMEnvelope(); request.requestID = UInt64(id)
            request.protocolVersion = UInt32(protocolVersion)
            if id.isMultiple(of: 2) { request.heartbeat = .init() }
            else { request.groupEventPull.roomID = UUID().wireBytes }
            _ = try await session.receiveAuthenticated(ServerProtobufFrameCodec.encode(request, frameVersion: protocolVersion),
                handler: GroupPageCommandFake())
        }
        #expect(await auth.calls == 1)
        await session.revokeDevice()
        var heartbeat = IMEnvelope(); heartbeat.requestID = 103
        heartbeat.protocolVersion = UInt32(protocolVersion); heartbeat.heartbeat = .init()
        await #expect(throws: (any Error).self) {
            _ = try await session.receiveAuthenticated(ServerProtobufFrameCodec.encode(heartbeat, frameVersion: protocolVersion),
                handler: GroupPageCommandFake())
        }
        #expect(await auth.calls == 1)
    }

    @Test("zlib is negotiated explicitly for individual and batched room pages", arguments: [false, true])
    func negotiatesBoundedGroupPageCompression(batch: Bool) async throws {
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: GatewayAuthFake(userID: sessionUserA),
            capabilityProfile: "base",
            supportedFrameCompression: .zlib,
            compressionThresholdBytes: 1,
            maximumCompressionExpansionRatio: 1_024,
            commandAdmission: AllowingGatewayCommandAdmission(),
            now: { Date(timeIntervalSince1970: 0) }
        )
        var hello = IMEnvelope()
        hello.requestID = 1
        hello.clientHello = .init()
        hello.clientHello.deviceID = sessionDeviceA2Bytes; hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        hello.clientHello.supportedFrameCompressions = [.zlib]
        let helloResponse = try await session.receiveBootstrap(
            try ServerProtobufFrameCodec.encode(hello, frameVersion: 0)
        )
        #expect(helloResponse.flags.isEmpty)
        #expect(
            try ServerProtobufFrameCodec.decode(helloResponse)
                .serverHello.selectedFrameCompression == .zlib
        )

        var authenticate = IMEnvelope()
        authenticate.requestID = 2
        authenticate.protocolVersion = UInt32(protocolVersion)
        authenticate.authenticate = .init()
        authenticate.authenticate.accessToken = "opaque"
        authenticate.authenticate.deviceID = sessionDeviceA2Bytes
        let authenticated = try await session.receiveBootstrap(
            try ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion)
        )
        #expect(authenticated.flags.isEmpty)
        #expect(
            try ServerProtobufFrameCodec.decode(authenticated)
                .authenticated.selectedFrameCompression == .zlib
        )

        var request = IMEnvelope()
        request.requestID = 3
        request.protocolVersion = UInt32(protocolVersion)
        request.groupEventPull = .init()
        request.groupEventPull.roomID = sessionCompressionRoomUUID.wireBytes
        if batch { request.groupEventPullBatch.rooms = [request.groupEventPull] }
        let response = try await session.receiveAuthenticated(
            try ServerProtobufFrameCodec.encode(request, frameVersion: protocolVersion),
            handler: GroupPageCommandFake(batch: batch)
        )
        #expect(response.flags == [.compressed])
        let decoded = try ServerProtobufFrameCodec.decode(response, compression: .zlib, maximumExpansionRatio: 1_024)
        #expect((batch ? decoded.groupEventPageBatch.rooms[0].page.events.count : decoded.groupEventPage.events.count) == 1)
    }

    @Test("authenticated group-page responses reuse the prepared payload without caching authorization")
    func reusesPreparedGroupPagePayload() async throws {
        let cache = PreparedGroupEventPageCache(configuration: .init(
            maximumEntries: 8,
            maximumBytes: 1_048_576,
            shardCount: 4
        ))
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: GatewayAuthFake(userID: sessionUserA),
            capabilityProfile: "base",
            preparedGroupEventPageCache: cache,
            commandAdmission: AllowingGatewayCommandAdmission(),
            now: { Date(timeIntervalSince1970: 0) }
        )
        var hello = IMEnvelope()
        hello.requestID = 1
        hello.clientHello = .init()
        hello.clientHello.deviceID = sessionDeviceA2Bytes; hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        _ = try await session.receiveBootstrap(
            try ServerProtobufFrameCodec.encode(hello, frameVersion: 0)
        )
        var authenticate = IMEnvelope()
        authenticate.requestID = 2
        authenticate.protocolVersion = UInt32(protocolVersion)
        authenticate.authenticate = .init()
        authenticate.authenticate.accessToken = "opaque"
        authenticate.authenticate.deviceID = sessionDeviceA2Bytes
        _ = try await session.receiveBootstrap(
            try ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion)
        )

        func pull(_ requestID: UInt64) async throws -> Frame {
            var request = IMEnvelope()
            request.requestID = requestID
            request.protocolVersion = UInt32(protocolVersion)
            request.groupEventPull = .init()
            request.groupEventPull.roomID = sessionCompressionRoomUUID.wireBytes
            return try await session.receiveAuthenticated(
                try ServerProtobufFrameCodec.encode(request, frameVersion: protocolVersion),
                handler: GroupPageCommandFake()
            )
        }

        let first = try await pull(3)
        let second = try await pull(4)
        #expect(first.payload == second.payload)
        #expect(first.flags == [.headerBoundRequestID])
        #expect(second.flags == [.headerBoundRequestID])
        #expect(try ServerProtobufFrameCodec.decode(first).requestID == 3)
        #expect(try ServerProtobufFrameCodec.decode(second).requestID == 4)
        #expect(cache.snapshot().hits == 1)
        #expect(cache.snapshot().misses == 1)
    }

    @Test("hello then authenticated device identity is the only session identity")
    func bootstrapAuthentication() async throws {
        let auth = GatewayAuthFake(userID: sessionUserA)
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: auth,
            capabilityProfile: "base",
            commandAdmission: AllowingGatewayCommandAdmission(),
            now: { Date(timeIntervalSince1970: 0) }
        )
        var hello = IMEnvelope(); hello.requestID = 1; hello.clientHello = .init(); hello.clientHello.deviceID = sessionDeviceA2Bytes; hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]; hello.clientHello.supportedCapabilityProfiles = ["base"]
        let helloResponse = try await session.receiveBootstrap(try ServerProtobufFrameCodec.encode(hello, frameVersion: 0))
        #expect(try ServerProtobufFrameCodec.decode(helloResponse).serverHello.selectedProtocolVersion == UInt32(protocolVersion))
        var authenticate = IMEnvelope(); authenticate.requestID = 2; authenticate.protocolVersion = UInt32(protocolVersion); authenticate.authenticate = .init(); authenticate.authenticate.accessToken = "opaque"; authenticate.authenticate.deviceID = sessionDeviceA2Bytes
        _ = try await session.receiveBootstrap(try ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion))
        #expect(await session.authenticatedIdentity() == .init(userID: sessionUserA, deviceID: try .init("00000000-0000-0000-0000-000000000A02"), capabilityProfile: "base"))

        var request = IMEnvelope(); request.requestID = 3; request.protocolVersion = UInt32(protocolVersion); request.syncPull = .init()
        let response = try await session.receiveAuthenticated(try ServerProtobufFrameCodec.encode(request, frameVersion: protocolVersion), handler: GatewayCommandFake())
        #expect(try ServerProtobufFrameCodec.decode(response).error.code == "UNAVAILABLE")
    }

    @Test("hello rejects missing or non-UUID device identity", arguments: [Data(), Data("device-a".utf8)])
    func rejectsInvalidHelloDeviceIdentity(raw: Data) async throws {
        let session = GatewaySession(limits: try .init(maximumInFlightRequests: 2),
            authenticator: GatewayAuthFake(userID: sessionUserA), capabilityProfile: "base",
            commandAdmission: AllowingGatewayCommandAdmission())
        var hello = IMEnvelope(); hello.requestID = 1
        hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        hello.clientHello.deviceID = raw
        await #expect(throws: GatewaySessionError.invalidClientHello) {
            _ = try await session.receiveBootstrap(ServerProtobufFrameCodec.encode(hello, frameVersion: 0))
        }
        #expect(await session.authenticatedIdentity() == nil)
    }

    @Test("hello device identity must match authentication")
    func rejectsHelloAuthenticationDeviceMismatch() async throws {
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: GatewayAuthFake(userID: sessionUserA),
            capabilityProfile: "base",
            commandAdmission: AllowingGatewayCommandAdmission()
        )
        var hello = IMEnvelope()
        hello.requestID = 1
        hello.clientHello = .init()
        hello.clientHello.deviceID = sessionDeviceA2Bytes; hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        _ = try await session.receiveBootstrap(
            try ServerProtobufFrameCodec.encode(hello, frameVersion: 0)
        )

        var authenticate = IMEnvelope()
        authenticate.requestID = 2
        authenticate.protocolVersion = UInt32(protocolVersion)
        authenticate.authenticate = .init()
        authenticate.authenticate.accessToken = "opaque"
        authenticate.authenticate.deviceID = sessionDeviceB2Bytes
        await #expect(throws: GatewaySessionError.invalidAuthenticatePayload) {
            _ = try await session.receiveBootstrap(
                try ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion)
            )
        }
    }

    @Test("gateway admission charges commands by bounded work amplification")
    func chargesAuthenticatedCommandsByWorkAmplification() async throws {
        let admission = RecordingGatewayCommandAdmission()
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: GatewayAuthFake(userID: sessionUserA),
            capabilityProfile: "base",
            commandAdmission: admission,
            now: { Date(timeIntervalSince1970: 0) }
        )

        var hello = IMEnvelope()
        hello.requestID = 1
        hello.clientHello = .init()
        hello.clientHello.deviceID = sessionDeviceA2Bytes; hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        _ = try await session.receiveBootstrap(
            try ServerProtobufFrameCodec.encode(hello, frameVersion: 0)
        )

        var authenticate = IMEnvelope()
        authenticate.requestID = 2
        authenticate.protocolVersion = UInt32(protocolVersion)
        authenticate.authenticate = .init()
        authenticate.authenticate.accessToken = "opaque"
        authenticate.authenticate.deviceID = sessionDeviceA2Bytes
        _ = try await session.receiveBootstrap(
            try ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion)
        )

        func send(_ request: IMEnvelope) async throws {
            _ = try await session.receiveAuthenticated(
                try ServerProtobufFrameCodec.encode(request, frameVersion: protocolVersion),
                handler: GatewayCommandFake()
            )
        }

        var heartbeat = IMEnvelope()
        heartbeat.requestID = 3
        heartbeat.protocolVersion = UInt32(protocolVersion)
        heartbeat.heartbeat = .init()
        try await send(heartbeat)

        var syncPull = IMEnvelope()
        syncPull.requestID = 4
        syncPull.protocolVersion = UInt32(protocolVersion)
        syncPull.syncPull = .init()
        syncPull.syncPull.maxRecords = 500
        try await send(syncPull)

        var groupPull = IMEnvelope()
        groupPull.requestID = 5
        groupPull.protocolVersion = UInt32(protocolVersion)
        groupPull.groupEventPull = .init()
        groupPull.groupEventPull.pageSize = 500
        try await send(groupPull)

        var members = IMEnvelope()
        members.requestID = 6
        members.protocolVersion = UInt32(protocolVersion)
        members.listRoomMembers = .init()
        members.listRoomMembers.roomID = sessionRoomA3Bytes
        members.listRoomMembers.pageSize = 400
        try await send(members)

        var baseline = IMEnvelope(); baseline.requestID = 8; baseline.protocolVersion = UInt32(protocolVersion)
        baseline.getGroupRolePolicyBaseline.roomID = sessionRoomA3Bytes
        try await send(baseline)
        #expect(await admission.recordedCosts() == [0, 6, 6, 5, 2])
    }

    @Test("production receive returns the same validated request used for dispatch")
    func productionReceiveReturnsValidatedRequest() async throws {
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: GatewayAuthFake(userID: sessionUserA),
            capabilityProfile: "base",
            commandAdmission: AllowingGatewayCommandAdmission(),
            now: { Date(timeIntervalSince1970: 0) }
        )
        var hello = IMEnvelope()
        hello.requestID = 1
        hello.clientHello = .init()
        hello.clientHello.deviceID = sessionDeviceA2Bytes; hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        let helloExchange = try await session.receive(
            try ServerProtobufFrameCodec.encode(hello, frameVersion: 0),
            handler: GatewayCommandFake()
        )
        #expect(helloExchange.request == hello)
        #expect(
            try ServerProtobufFrameCodec.decode(helloExchange.response)
                .serverHello.selectedCapabilityProfile == "base"
        )

        var authenticate = IMEnvelope()
        authenticate.requestID = 2
        authenticate.protocolVersion = UInt32(protocolVersion)
        authenticate.authenticate = .init()
        authenticate.authenticate.accessToken = "opaque"
        authenticate.authenticate.deviceID = sessionDeviceA2Bytes
        let authenticationExchange = try await session.receive(
            try ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion),
            handler: GatewayCommandFake()
        )
        #expect(authenticationExchange.request == authenticate)

        var request = IMEnvelope()
        request.requestID = 3
        request.protocolVersion = UInt32(protocolVersion)
        request.syncPull = .init()
        let exchange = try await session.receive(
            try ServerProtobufFrameCodec.encode(request, frameVersion: protocolVersion),
            handler: GatewayCommandFake()
        )
        #expect(exchange.request == request)
        #expect(exchange.responseEnvelope.requestID == request.requestID)
        #expect(try ServerProtobufFrameCodec.decode(exchange.response) == exchange.responseEnvelope)
    }

    @Test("bootstrap uses the authenticator's one combined identity and expiry read")
    func usesCombinedAuthenticationRead() async throws {
        let auth = CombinedGatewayAuthFake()
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 1),
            authenticator: auth,
            capabilityProfile: "base",
            commandAdmission: AllowingGatewayCommandAdmission(),
            now: { Date(timeIntervalSince1970: 10) }
        )
        var hello = IMEnvelope(); hello.requestID = 1; hello.clientHello = .init(); hello.clientHello.deviceID = sessionDeviceA2Bytes; hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]; hello.clientHello.supportedCapabilityProfiles = ["base"]
        _ = try await session.receiveBootstrap(try ServerProtobufFrameCodec.encode(hello, frameVersion: 0))
        var authenticate = IMEnvelope(); authenticate.requestID = 2; authenticate.protocolVersion = UInt32(protocolVersion); authenticate.authenticate = .init(); authenticate.authenticate.accessToken = "opaque"; authenticate.authenticate.deviceID = sessionDeviceA2Bytes
        _ = try await session.receiveBootstrap(try ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion))

        #expect(await auth.readCount == 1)
    }

    @Test("gateway session enforces its configured protobuf nesting limit")
    func enforcesConfiguredProtobufNestingLimit() async throws {
        let auth = GatewayAuthFake(userID: sessionUserA)
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: auth,
            capabilityProfile: "base",
            maximumProtobufMessageDepth: 2,
            commandAdmission: AllowingGatewayCommandAdmission(),
            now: { Date(timeIntervalSince1970: 0) }
        )
        var hello = IMEnvelope(); hello.requestID = 1; hello.clientHello = .init(); hello.clientHello.deviceID = sessionDeviceA2Bytes; hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]; hello.clientHello.supportedCapabilityProfiles = ["base"]
        _ = try await session.receiveBootstrap(try ServerProtobufFrameCodec.encode(hello, frameVersion: 0))
        var authenticate = IMEnvelope(); authenticate.requestID = 2; authenticate.protocolVersion = UInt32(protocolVersion); authenticate.authenticate = .init(); authenticate.authenticate.accessToken = "opaque"; authenticate.authenticate.deviceID = sessionDeviceA2Bytes
        _ = try await session.receiveBootstrap(try ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion))

        var nested = IMEnvelope(); nested.requestID = 3; nested.protocolVersion = UInt32(protocolVersion); nested.syncBatch = .init(); nested.syncBatch.records = [.init()]
        let frame = try ServerProtobufFrameCodec.encode(nested, frameVersion: protocolVersion)
        await #expect(throws: ServerProtobufFrameCodecError.payloadDecodeFailed) {
            _ = try await session.receiveAuthenticated(frame, handler: GatewayCommandFake())
        }
    }

    @Test("an access-token lease expires an otherwise active session")
    func expiresAuthenticatedSessionLease() async throws {
        let clock = SessionClock(Date(timeIntervalSince1970: 10))
        let auth = GatewayAuthFake(userID: sessionUserA, expiresAt: Date(timeIntervalSince1970: 11))
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: auth,
            capabilityProfile: "base",
            commandAdmission: AllowingGatewayCommandAdmission(),
            now: { clock.now }
        )
        var hello = IMEnvelope(); hello.requestID = 1; hello.clientHello = .init(); hello.clientHello.deviceID = sessionDeviceA2Bytes; hello.clientHello.supportedProtocolVersions = [UInt32(protocolVersion)]; hello.clientHello.supportedCapabilityProfiles = ["base"]
        _ = try await session.receiveBootstrap(try ServerProtobufFrameCodec.encode(hello, frameVersion: 0))
        var authenticate = IMEnvelope(); authenticate.requestID = 2; authenticate.protocolVersion = UInt32(protocolVersion); authenticate.authenticate = .init(); authenticate.authenticate.accessToken = "opaque"; authenticate.authenticate.deviceID = sessionDeviceA2Bytes
        _ = try await session.receiveBootstrap(try ServerProtobufFrameCodec.encode(authenticate, frameVersion: protocolVersion))
        #expect(session.connectionIsActive)
        let actualWriteCheck = try #require(await session.authenticatedForegroundSessionCheck())
        #expect(actualWriteCheck())
        clock.now = Date(timeIntervalSince1970: 11)
        #expect(!session.connectionIsActive)
        #expect(!actualWriteCheck())
        #expect(await session.authenticatedIdentity() == nil)
        #expect(await session.authenticatedProtocolVersion() == nil)
        #expect(await session.authenticatedFrameContract() == nil)
        var request = IMEnvelope(); request.requestID = 3; request.protocolVersion = UInt32(protocolVersion); request.heartbeat = .init()
        await #expect(throws: GatewaySessionError.sessionExpired) {
            _ = try await session.receiveAuthenticated(try ServerProtobufFrameCodec.encode(request, frameVersion: protocolVersion), handler: GatewayCommandFake())
        }
    }
}

private actor GatewayAuthFake: GatewayAuthenticator {
    let userID: UserID
    let expiresAt: Date?
    init(userID: UserID, expiresAt: Date? = nil) { self.userID = userID; self.expiresAt = expiresAt }
    func authenticateSession(accessToken _: String, deviceID _: DeviceID) -> GatewayAuthentication {
        .init(userID: userID, expiresAt: expiresAt)
    }
}

private actor CombinedGatewayAuthFake: GatewayAuthenticator {
    private(set) var readCount = 0

    func authenticateSession(accessToken _: String, deviceID _: DeviceID) throws -> GatewayAuthentication {
        readCount += 1
        return .init(
            userID: .init(uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000c05")!),
            expiresAt: Date(timeIntervalSince1970: 20)
        )
    }
}

private actor RecordingGatewayCommandAdmission: AuthenticatedGatewayCommandAdmitting {
    private var costs: [Int] = []

    func admit(identity _: AuthenticatedConnection, cost: Int, now _: Date) -> Bool {
        costs.append(cost)
        return true
    }

    func recordedCosts() -> [Int] { costs }
}

private final class SessionClock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private struct GatewayCommandFake: GatewayCommandHandler {
    func handle(envelope _: IMEnvelope, identity _: AuthenticatedConnection) async throws -> IMEnvelope {
        var response = IMEnvelope(); response.error = .init(); response.error.code = "UNAVAILABLE"; response.error.retryable = true
        return response
    }
}

private struct GroupPageCommandFake: GatewayCommandHandler {
    var batch = false
    func handle(envelope _: IMEnvelope, identity _: AuthenticatedConnection) async throws -> IMEnvelope {
        var response = IMEnvelope()
        response.groupEventPage = .init()
        response.groupEventPage.roomID = sessionCompressionRoomUUID.wireBytes
        var event = IMGroupEvent()
        event.sourceEventID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!.wireBytes
        event.roomSequence = 1
        event.payload = TestWirePayloads.roomAccepted(
            roomID: sessionCompressionRoomUUID,
            messageID: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!,
            senderUserID: UUID(uuidString: "00000000-0000-0000-0000-000000000005")!,
            text: String(repeating: "c", count: 8_192)
        )
        response.groupEventPage.events = [event]
        if batch {
            var item = IMGroupEventPageResult(); item.roomID = response.groupEventPage.roomID; item.page = response.groupEventPage
            response.groupEventPageBatch.rooms = [item]
        }
        return response
    }
}

extension GatewaySessionTests {
    @Test("policy baseline is dispatched only within an authenticated live session")
    func policyBaselineAuthenticationFence() async throws {
        let version = UInt8(IMProtocolVersion.current)
        let user = try UserID("00000000-0000-0000-0000-000000000A01")
        let device = try DeviceID("00000000-0000-0000-0000-000000000A02")
        let session = GatewaySession(limits: try .init(maximumInFlightRequests: 2), authenticator: GatewayAuthFake(userID: user), capabilityProfile: "base", commandAdmission: AllowingGatewayCommandAdmission(), now: { .init(timeIntervalSince1970: 0) })
        let handler = PolicyBaselineSessionHandler()
        var request = IMEnvelope(); request.requestID = 3; request.protocolVersion = IMProtocolVersion.current
        request.getGroupRolePolicyBaseline.roomID = sessionRoomA3Bytes
        let frame = try ServerProtobufFrameCodec.encode(request, frameVersion: version)
        await #expect(throws: GatewaySessionError.unsupportedCommand) { try await session.receiveAuthenticated(frame, handler: handler) }
        #expect(await handler.identities().isEmpty)
        var hello = IMEnvelope(); hello.requestID = 1
        hello.clientHello.supportedProtocolVersions = [UInt32(version)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        hello.clientHello.deviceID = try device.requireWireBytes()
        _ = try await session.receiveBootstrap(ServerProtobufFrameCodec.encode(hello, frameVersion: 0))
        var auth = IMEnvelope(); auth.requestID = 2; auth.protocolVersion = UInt32(version)
        auth.authenticate.accessToken = "test-token"; auth.authenticate.deviceID = try device.requireWireBytes()
        _ = try await session.receiveBootstrap(ServerProtobufFrameCodec.encode(auth, frameVersion: version))
        let responseFrame = try await session.receiveAuthenticated(frame, handler: handler)
        #expect(responseFrame.command == .groupRolePolicyBaseline)
        let response = try ServerProtobufFrameCodec.decode(responseFrame)
        #expect(response.requestID == request.requestID && response.protocolVersion == request.protocolVersion)
        #expect(await handler.identities() == [.init(userID: user, deviceID: device, capabilityProfile: "base")])
        await session.revokeDevice()
        await #expect(throws: GatewaySessionError.unsupportedCommand) { try await session.receiveAuthenticated(frame, handler: handler) }
        #expect(await handler.identities().count == 1)
    }
}

private actor PolicyBaselineSessionHandler: GatewayCommandHandler {
    private var received: [AuthenticatedConnection] = []
    func identities() -> [AuthenticatedConnection] { received }
    func handle(envelope: IMEnvelope, identity: AuthenticatedConnection) throws -> IMEnvelope {
        guard case .getGroupRolePolicyBaseline(let request)? = envelope.body else { throw GatewaySessionError.unsupportedCommand }
        received.append(identity)
        var response = IMEnvelope()
        response.groupRolePolicyBaseline.roomID = request.roomID
        response.groupRolePolicyBaseline.permissionRevision = 1
        var admin = IMGroupRolePolicy(); admin.role = .admin
        var member = IMGroupRolePolicy(); member.role = .member
        response.groupRolePolicyBaseline.policies = [admin, member]
        return response
    }
}

private actor CountingSessionAuthenticator: GatewayAuthenticator {
    private(set) var calls = 0
    func authenticateSession(accessToken: String, deviceID: DeviceID) async throws -> GatewayAuthentication {
        calls += 1
        return .init(userID: .init(uuid: UUID()), expiresAt: Date().addingTimeInterval(60))
    }
}
