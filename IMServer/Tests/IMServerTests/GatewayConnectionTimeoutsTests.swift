@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
import IMCore
import Testing
@testable import IMServerInfrastructure
@testable import IMServerGateway

struct GatewayConnectionTimeoutsTests {
    @Test("Public transport constructors reject unrepresentable timeouts before allocating TLS resources",
          arguments: [false, true], [0, -1, Int(Int64.max / 1_000_000) + 1, Int.max])
    func rejectsInvalidTimeout(authentication: Bool, value: Int) throws {
        let auth = authentication ? value : 10_000
        let idle = authentication ? 60_000 : value
        let stream = try makeStream()
        #expect(throws: TLSGatewayServerError.invalidConfiguration) {
            _ = try NIOGatewayChannelHandler(stream: stream, maximumQueuedInboundBytes: 4_096,
                maximumQueuedInboundChunks: 4, authenticationTimeoutMilliseconds: auth,
                idleTimeoutMilliseconds: idle, transportMetrics: GatewayTransportMetrics())
        }
        let listener = try TLSListenerConfiguration(host: "127.0.0.1", port: 12345,
            certificateChainPath: "unused-certificate.pem", privateKeyPath: "unused-private-key.pem")
        #expect(throws: TLSGatewayServerError.invalidConfiguration) {
            _ = try TLSGatewayServer(configuration: listener, connectionFactory: .init { stream },
                maximumConnections: 1, listenBacklog: 1, acceptBatchSize: 1, maximumQueuedInboundBytes: 4_096,
                maximumQueuedInboundChunks: 4, authenticationTimeoutMilliseconds: auth,
                idleTimeoutMilliseconds: idle, transportMetrics: GatewayTransportMetrics(), eventLoopThreads: 1)
        }
    }

    @Test("Valid timeout milliseconds are preserved exactly in both scheduled timers",
          arguments: [1, 60_000, Int(Int64.max / 1_000_000)])
    func preservesExactNanoseconds(milliseconds: Int) throws {
        let timeouts = try GatewayConnectionTimeouts(authenticationMilliseconds: milliseconds,
                                                     idleMilliseconds: milliseconds)
        let expected = Int64(milliseconds) * 1_000_000
        #expect(timeouts.authentication.nanoseconds == expected)
        #expect(timeouts.idle.nanoseconds == expected)
        _ = try NIOGatewayChannelHandler(stream: makeStream(), maximumQueuedInboundBytes: 4_096,
            maximumQueuedInboundChunks: 4, authenticationTimeoutMilliseconds: milliseconds,
            idleTimeoutMilliseconds: milliseconds, transportMetrics: GatewayTransportMetrics())
    }

    private func makeStream() throws -> GatewayByteStream {
        .init(frameLimits: try .init(maximumPayloadBytes: 4_096, acceptedVersions: [0, UInt8(IMProtocolVersion.current)]),
              session: .init(limits: try .init(maximumInFlightRequests: 1), authenticator: TimeoutTestAuthenticator(),
                             capabilityProfile: "base", commandAdmission: AllowingGatewayCommandAdmission()),
              handler: TimeoutTestCommandHandler(), registry: DeviceConnectionRegistry(foregroundFrameLimits: fixtureForegroundFrameLimits))
    }
}

private struct TimeoutTestAuthenticator: GatewayAuthenticator {
    func authenticateSession(accessToken: String, deviceID: DeviceID) async throws -> GatewayAuthentication {
        Issue.record("Constructor boundary tests must not authenticate a connection")
        throw GatewayAuthenticationError.unauthenticated
    }
}

private struct TimeoutTestCommandHandler: GatewayCommandHandler {
    func handle(envelope: IMEnvelope, identity: AuthenticatedConnection) async throws -> IMEnvelope {
        Issue.record("Constructor boundary tests must not execute domain commands")
        return .init()
    }
}
