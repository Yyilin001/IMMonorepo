@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
import Synchronization
@testable import IMServerInfrastructure
import Testing
@testable import IMServerGateway

@Suite("Gateway foreground authorization")
struct GatewayForegroundAuthorizationTests {
    private let version = UInt8(IMProtocolVersion.current)

    @Test("foreground fast path stops at the exact authenticated lease expiry")
    func fastPathExpiresWithoutAnotherInboundCommand() async throws {
        let clock = AuthorizationTestClock(Date(timeIntervalSince1970: 10))
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: ExpiringAuthorizationAuthenticator(),
            capabilityProfile: "base",
            commandAdmission: AllowingGatewayCommandAdmission(),
            now: { clock.read() }
        )
        let limits = try FrameLimits(maximumPayloadBytes: 4_096, acceptedVersions: [0, version])
        let stream = GatewayByteStream(
            frameLimits: limits, session: session,
            handler: AuthorizationCommandHandler(), registry: DeviceConnectionRegistry(foregroundFrameLimits: fixtureForegroundFrameLimits)
        )
        let writes = AuthorizationWriteCount()
        let transport = try await GatewayForegroundChannelFixture(record: { _ in writes.increment() })
        defer { transport.finish() }
        #expect(await stream.attachFixtureTransport(
            deviceRevocationHandler: {}, outboundWriter: { _ in }, foregroundWriter: transport.writer
        ))
        try await authenticate(stream, limits: limits)
        let prepared = try #require(PreparedGatewayGroupEventAvailable(
            roomID: try RoomID("00000000-0000-0000-0000-000000000e01"),
            highWatermark: 1, directEvent: nil, frameLimits: limits,
            protocolVersion: version
        ))
        #expect(stream.submitGroupEventAvailable(prepared))
        transport.drain()
        #expect(writes.read() == 1)
        clock.set(Date(timeIntervalSince1970: 11))
        #expect(!stream.submitGroupEventAvailable(prepared))
        #expect(writes.read() == 1)
        try await stream.finish()
    }

    @Test("synchronous invalidation rejects foreground and session work before actor cleanup")
    func immediateInvalidationStopsNewWork() async throws {
        let clock = AuthorizationTestClock(Date(timeIntervalSince1970: 10))
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: ExpiringAuthorizationAuthenticator(),
            capabilityProfile: "base",
            commandAdmission: AllowingGatewayCommandAdmission(),
            now: { clock.read() }
        )
        let limits = try FrameLimits(maximumPayloadBytes: 4_096, acceptedVersions: [0, version])
        let stream = GatewayByteStream(
            frameLimits: limits, session: session,
            handler: AuthorizationCommandHandler(), registry: DeviceConnectionRegistry(foregroundFrameLimits: fixtureForegroundFrameLimits)
        )
        let transport = try await GatewayForegroundChannelFixture(record: { _ in })
        defer { transport.finish() }
        #expect(await stream.attachFixtureTransport(
            deviceRevocationHandler: {}, outboundWriter: { _ in }, foregroundWriter: transport.writer
        ))
        try await authenticate(stream, limits: limits)
        let prepared = try #require(PreparedGatewayGroupEventAvailable(
            roomID: try RoomID("00000000-0000-0000-0000-000000000e02"),
            highWatermark: 1, directEvent: nil, frameLimits: limits,
            protocolVersion: version
        ))
        #expect(stream.submitGroupEventAvailable(prepared))
        transport.drain()
        stream.invalidateForegroundAuthorization()
        #expect(!stream.submitGroupEventAvailable(prepared))

        var heartbeat = IMEnvelope()
        heartbeat.requestID = 3
        heartbeat.protocolVersion = UInt32(version)
        heartbeat.heartbeat = .init()
        let frame = try ServerProtobufFrameCodec.encode(heartbeat, frameVersion: version)
        await #expect(throws: GatewaySessionError.unsupportedCommand) {
            _ = try await session.receiveAuthenticated(frame, handler: AuthorizationCommandHandler())
        }
        try await stream.finish()
    }

    @Test("invalidation during asynchronous admission stops command dispatch")
    func invalidationDuringAdmission() async throws {
        let admission = SuspendedAuthorizationAdmission()
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: ExpiringAuthorizationAuthenticator(),
            capabilityProfile: "base", commandAdmission: admission,
            now: { Date(timeIntervalSince1970: 10) }
        )
        let limits = try FrameLimits(maximumPayloadBytes: 4_096, acceptedVersions: [0, version])
        let handler = CountingAuthorizationHandler()
        let stream = GatewayByteStream(
            frameLimits: limits, session: session, handler: handler,
            registry: DeviceConnectionRegistry(foregroundFrameLimits: fixtureForegroundFrameLimits)
        )
        try await authenticate(stream, limits: limits)

        var request = IMEnvelope()
        request.requestID = 3
        request.protocolVersion = UInt32(version)
        request.syncPull = .init()
        let frame = try ServerProtobufFrameCodec.encode(request, frameVersion: version)
        let pending = Task {
            try await session.receiveAuthenticated(frame, handler: handler)
        }
        await admission.waitUntilEntered()
        stream.invalidateForegroundAuthorization()
        await admission.release()
        await #expect(throws: GatewaySessionError.unsupportedCommand) {
            _ = try await pending.value
        }
        #expect(await handler.callCount() == 0)
        try await stream.finish()
    }

    @Test("unregister revokes the foreground fast path before suspended interest cleanup")
    func unregisterRevokesBeforeInterestCleanup() async throws {
        let registry = DeviceConnectionRegistry(foregroundFrameLimits: fixtureForegroundFrameLimits)
        let interests = SuspendedAuthorizationInterestCleanup()
        await registry.configureUserSyncInterests(SharedGroupEventWakeInterests(underlying: interests))
        let session = GatewaySession(
            limits: try .init(maximumInFlightRequests: 2),
            authenticator: ExpiringAuthorizationAuthenticator(userID: "00000000-0000-0000-0000-000000000e03"),
            capabilityProfile: "base", commandAdmission: AllowingGatewayCommandAdmission(),
            now: { Date(timeIntervalSince1970: 10) }
        )
        let limits = try FrameLimits(maximumPayloadBytes: 4_096, acceptedVersions: [0, version])
        let connectionID = UUID()
        let stream = GatewayByteStream(frameLimits: limits, session: session,
            handler: AuthorizationCommandHandler(), connectionID: connectionID, registry: registry)
        let writes = AuthorizationWriteCount()
        let transport = try await GatewayForegroundChannelFixture(record: { _ in writes.increment() })
        defer { transport.finish() }
        #expect(await stream.attachFixtureTransport(deviceRevocationHandler: {}, outboundWriter: { _ in },
            foregroundWriter: transport.writer))
        try await authenticate(stream, limits: limits)
        await interests.waitForActivation()
        let prepared = try #require(PreparedGatewayGroupEventAvailable(
            roomID: try RoomID("00000000-0000-0000-0000-000000000e04"),
            highWatermark: 1, directEvent: nil, frameLimits: limits, protocolVersion: version))
        #expect(stream.submitGroupEventAvailable(prepared))
        transport.drain()
        let close = Task { await registry.unregister(connectionID: connectionID) }
        await interests.waitForRemoval()
        #expect(!stream.submitGroupEventAvailable(prepared))
        #expect(writes.read() == 1)
        await interests.releaseRemoval()
        await close.value
        try await stream.finish()
        await registry.shutdownRealtimeRecovery()
    }

    private func authenticate(_ stream: GatewayByteStream, limits: FrameLimits) async throws {
        let device = UUID(uuidString: "00000000-0000-0000-0000-000000000A02")!.wireBytes
        var hello = IMEnvelope()
        hello.requestID = 1
        hello.clientHello.deviceID = device
        hello.clientHello.supportedProtocolVersions = [UInt32(version)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        let helloFrame = try ServerProtobufFrameCodec.encode(hello, frameVersion: 0)
        _ = try await stream.receive(try FrameCodec.encode(helloFrame, limits: limits))

        var authentication = IMEnvelope()
        authentication.requestID = 2
        authentication.protocolVersion = UInt32(version)
        authentication.authenticate.accessToken = "opaque"
        authentication.authenticate.deviceID = device
        let authFrame = try ServerProtobufFrameCodec.encode(authentication, frameVersion: version)
        _ = try await stream.receive(try FrameCodec.encode(authFrame, limits: limits))
    }
}

private final class AuthorizationTestClock: Sendable {
    private let value: Mutex<Date>
    init(_ initial: Date) { value = Mutex(initial) }
    func read() -> Date { value.withLock { $0 } }
    func set(_ date: Date) { value.withLock { $0 = date } }
}

private final class AuthorizationWriteCount: Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    func read() -> Int { value.withLock { $0 } }
}

private struct ExpiringAuthorizationAuthenticator: GatewayAuthenticator {
    var userID = "00000000-0000-0000-0000-000000000a01"
    func authenticateSession(accessToken _: String, deviceID _: DeviceID) async throws -> GatewayAuthentication {
        try .init(userID: .init(userID), expiresAt: Date(timeIntervalSince1970: 11))
    }
}

private actor SuspendedAuthorizationInterestCleanup: GroupEventWakeInterestManaging {
    private var activated = false
    private var activationWaiters: [CheckedContinuation<Void, Never>] = []
    private var removal: CheckedContinuation<Void, Never>?
    private var removalWaiters: [CheckedContinuation<Void, Never>] = []
    func activate(roomID _: RoomID) {
        activated = true
        for waiter in activationWaiters { waiter.resume() }
        activationWaiters.removeAll()
    }
    func deactivate(roomID _: RoomID) async {
        await withCheckedContinuation { continuation in
            removal = continuation
            for waiter in removalWaiters { waiter.resume() }
            removalWaiters.removeAll()
        }
    }
    func waitForActivation() async {
        if activated { return }
        await withCheckedContinuation { activationWaiters.append($0) }
    }
    func waitForRemoval() async {
        if removal != nil { return }
        await withCheckedContinuation { removalWaiters.append($0) }
    }
    func releaseRemoval() { removal?.resume(); removal = nil }
}

private struct AuthorizationCommandHandler: GatewayCommandHandler {
    func handle(envelope _: IMEnvelope, identity _: AuthenticatedConnection) async throws -> IMEnvelope {
        var response = IMEnvelope()
        response.error.code = "UNAVAILABLE"
        return response
    }
}

private actor SuspendedAuthorizationAdmission: AuthenticatedGatewayCommandAdmitting {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []

    func admit(identity _: AuthenticatedConnection, cost _: Int, now _: Date) async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            for waiter in enteredWaiters { waiter.resume() }
            enteredWaiters.removeAll()
        }
    }

    func waitUntilEntered() async {
        if continuation != nil { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func release() {
        continuation?.resume(returning: true)
        continuation = nil
    }
}

private actor CountingAuthorizationHandler: GatewayCommandHandler {
    private var calls = 0
    func callCount() -> Int { calls }
    func handle(envelope _: IMEnvelope, identity _: AuthenticatedConnection) -> IMEnvelope {
        calls += 1
        var response = IMEnvelope()
        response.error.code = "UNAVAILABLE"
        return response
    }
}
