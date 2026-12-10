@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
import NIOCore
import NIOEmbedded
@testable import IMServerInfrastructure
import Testing
@testable import IMServerGateway

@Suite("gateway connection drain", .timeLimit(.minutes(1)))
struct GatewayConnectionDrainTests {
    @Test("socket closure waits for a cancelled request and stream cleanup")
    func closeWaitsForProcessing() async throws {
        let version = UInt8(IMProtocolVersion.current)
        let limits = try FrameLimits(maximumPayloadBytes: 4_096, acceptedVersions: [0, version])
        let command = DrainSuspendedCommand()
        let stream = GatewayByteStream(
            frameLimits: limits,
            session: .init(limits: try .init(maximumInFlightRequests: 1),
                           authenticator: DrainAuthenticator(), capabilityProfile: "base",
                           commandAdmission: AllowingGatewayCommandAdmission()),
            handler: command, registry: DeviceConnectionRegistry(foregroundFrameLimits: fixtureForegroundFrameLimits)
        )
        let channel = NIOAsyncTestingChannel()
        let completion = GatewayConnectionDrainCompletion(eventLoop: channel.eventLoop)
        try await channel.testingEventLoop.executeInContext {
            try channel.pipeline.syncOperations.addHandler(NIOGatewayChannelHandler(
                stream: stream, maximumQueuedInboundBytes: 16_384, maximumQueuedInboundChunks: 4,
                authenticationTimeoutMilliseconds: 60_000, idleTimeoutMilliseconds: 60_000,
                transportMetrics: GatewayTransportMetrics(), foregroundWriteScheduler: .init(),
                drained: completion
            ))
        }
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).get()

        let deviceID = UUID(uuidString: "00000000-0000-0000-0000-000000000e01")!.wireBytes
        var hello = IMEnvelope()
        hello.requestID = 1
        hello.clientHello.deviceID = deviceID
        hello.clientHello.supportedProtocolVersions = [UInt32(version)]
        hello.clientHello.supportedCapabilityProfiles = ["base"]
        var auth = IMEnvelope()
        auth.requestID = 2
        auth.protocolVersion = UInt32(version)
        auth.authenticate.accessToken = "opaque"
        auth.authenticate.deviceID = deviceID
        var slow = IMEnvelope()
        slow.requestID = 3
        slow.protocolVersion = UInt32(version)
        slow.syncPull = .init()
        let frames = try [
            (hello, UInt8(0)), (auth, version), (slow, version)
        ].map { envelope, frameVersion in
            try FrameCodec.encode(ServerProtobufFrameCodec.encode(envelope, frameVersion: frameVersion),
                                    limits: limits)
        }
        var inbound = channel.allocator.buffer(capacity: frames.reduce(0) { $0 + $1.count })
        for frame in frames { inbound.writeBytes(frame) }
        _ = try await channel.writeInbound(inbound)
        await command.waitUntilStarted()

        try await channel.close().get()
        let drain = Task<Void, Never> { _ = try? await completion.promise.futureResult.get() }
        #expect(await waitForTaskDrain([drain], timeout: .milliseconds(10)) == false)

        await command.release()
        #expect(await waitForTaskDrain([drain], timeout: .seconds(1)))
        _ = try await channel.finish(acceptAlreadyClosed: true)
    }
}

private struct DrainAuthenticator: GatewayAuthenticator {
    func authenticateSession(accessToken _: String, deviceID _: DeviceID) async throws -> GatewayAuthentication {
        try .init(userID: .init("00000000-0000-0000-0000-000000000e02"), expiresAt: nil)
    }
}

private actor DrainSuspendedCommand: GatewayCommandHandler {
    private var started = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var resume: CheckedContinuation<Void, Never>?

    func handle(envelope _: IMEnvelope, identity _: AuthenticatedConnection) async throws -> IMEnvelope {
        started = true
        startedWaiter?.resume()
        startedWaiter = nil
        await withCheckedContinuation { resume = $0 }
        var response = IMEnvelope()
        response.error.code = "UNAVAILABLE"
        return response
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }

    func release() { resume?.resume(); resume = nil }
}
