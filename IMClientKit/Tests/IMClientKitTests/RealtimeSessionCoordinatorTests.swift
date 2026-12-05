import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("realtime session coordinator")
struct RealtimeSessionCoordinatorTests {
    @Test("an expired access credential is refreshed before one coherent TLS handshake")
    func refreshesBeforeConnecting() async throws {
        let now = Date(timeIntervalSince1970: 1_750_001_000)
        let predecessor = try credentials(access: "old-access", refresh: "old-refresh", expiry: now.addingTimeInterval(-1))
        let successor = try credentials(access: "new-access", refresh: "new-refresh", expiry: now.addingTimeInterval(60))
        let auth = AuthSession(
            credentialStore: RealtimeCredentialStore(record: .init(credentials: predecessor)),
            transport: RealtimeRefreshTransport(result: .success(successor)),
            makeUUID: { UUID(uuidString: "00000000-0000-0000-0000-000000000702")! },
            now: { now }
        )
        let connection = RecordingRealtimeConnection(result: .success(session(for: successor)))
        let coordinator = RealtimeSessionCoordinator(
            authSession: auth,
            connection: connection,
            supportedCapabilityProfiles: ["standard"]
        )

        let established = try await coordinator.connect()

        #expect(established == session(for: successor))
        #expect(await connection.attempts() == [.init(accessToken: successor.accessToken, deviceID: successor.deviceID, profiles: ["standard"])])
    }

    @Test(arguments: [false, true])
    func gatewayExpiryRefreshesOnceOrPreservesOfflineSession(refreshUnavailable: Bool) async throws {
        let now = Date()
        let old = try credentials(access: "old", refresh: "valid", expiry: now.addingTimeInterval(1))
        let fresh = try credentials(access: "fresh", refresh: "rotated", expiry: now.addingTimeInterval(600))
        let store = RealtimeCredentialStore(record: .init(credentials: old))
        let auth = AuthSession(credentialStore: store, transport: RealtimeRefreshTransport(result:
            refreshUnavailable ? .failure(URLError(.notConnectedToInternet)) : .success(fresh)), now: { now })
        let wire = RecordingRealtimeConnection(result: .success(session(for: fresh)), rejectedToken: "old")
        let coordinator = RealtimeSessionCoordinator(authSession: auth, connection: wire, supportedCapabilityProfiles: ["standard"])
        if refreshUnavailable {
            await #expect(throws: URLError.self) { try await coordinator.connect() }
            #expect(await store.record()?.credentials == old)
            #expect(await wire.attempts().map(\.accessToken) == ["old"])
        } else {
            #expect(try await coordinator.connect() == session(for: fresh))
            #expect(await wire.attempts().map(\.accessToken) == ["old", "fresh"])
        }
    }

    @Test("terminal gateway rejection clears credentials and requires re-authentication")
    func terminalGatewayRejectionClearsSession() async throws {
        let now = Date(timeIntervalSince1970: 1_750_001_100)
        let current = try credentials(access: "current-access", refresh: "current-refresh", expiry: now.addingTimeInterval(60))
        let store = RealtimeCredentialStore(record: .init(credentials: current))
        let auth = AuthSession(credentialStore: store, transport: RealtimeRefreshTransport(result: .failure(AuthTransportError.terminalRejection)), now: { now })
        let coordinator = RealtimeSessionCoordinator(
            authSession: auth,
            connection: RecordingRealtimeConnection(result: .failure(TLSFrameConnectionError.authenticationFailed)),
            supportedCapabilityProfiles: ["standard"]
        )

        await #expect(throws: RealtimeSessionCoordinatorError.authenticationRequired) {
            _ = try await coordinator.connect()
        }
        #expect(await store.record() == nil)
        #expect(await auth.currentState() == .unauthenticated)
    }

    @Test("temporary gateway refusal preserves credentials and authenticated session epoch",
        arguments: ["SERVER_BUSY", "UNAVAILABLE"])
    func temporaryGatewayRefusalPreservesSession(code: String) async throws {
        let now = Date(timeIntervalSince1970: 1_750_001_100)
        let current = try credentials(access: "current-access", refresh: "current-refresh", expiry: now.addingTimeInterval(60))
        let store = RealtimeCredentialStore(record: .init(credentials: current))
        let auth = AuthSession(credentialStore: store,
            transport: RealtimeRefreshTransport(result: .failure(AuthTransportError.terminalRejection)), now: { now })
        let before = try await auth.realtimeCredentials()
        let error = RealtimeTransportError.server(code: code, retryable: true, retryAfterSeconds: 1, currentRevision: nil)
        let coordinator = RealtimeSessionCoordinator(authSession: auth,
            connection: RecordingRealtimeConnection(result: .failure(error)), supportedCapabilityProfiles: ["standard"])
        await #expect(throws: error) { _ = try await coordinator.connect() }
        #expect(await store.record() != nil)
        let after = try await auth.realtimeCredentials()
        #expect(after.sessionEpoch == before.sessionEpoch)
        #expect(after.accessToken == before.accessToken)
    }

    @Test("mismatched handshake identity is disconnected and never accepted")
    func rejectsIdentityMismatch() async throws {
        let now = Date(timeIntervalSince1970: 1_750_001_200)
        let current = try credentials(access: "current-access", refresh: "current-refresh", expiry: now.addingTimeInterval(60))
        let mismatch = AuthenticatedClientSession(
            userID: try .init("00000000-0000-0000-0000-000000000799"),
            deviceID: current.deviceID,
            protocolVersion: 1,
            capabilityProfile: "standard"
        )
        let connection = RecordingRealtimeConnection(result: .success(mismatch))
        let coordinator = RealtimeSessionCoordinator(
            authSession: AuthSession(credentialStore: RealtimeCredentialStore(record: .init(credentials: current)), transport: RealtimeRefreshTransport(result: .success(current)), now: { now }),
            connection: connection,
            supportedCapabilityProfiles: ["standard"]
        )

        await #expect(throws: RealtimeSessionCoordinatorError.identityMismatch) {
            _ = try await coordinator.connect()
        }
        #expect(await connection.disconnectCount() == 1)
    }

    @Test("terminal refresh rejection and missing restored credentials require authentication", arguments: [false, true])
    func terminalCredentialAcquisitionRequiresAuthentication(missingRecord: Bool) async throws {
        let now = Date(timeIntervalSince1970: 1_750_001_300)
        let expired = try credentials(access: "expired", refresh: "revoked", expiry: now.addingTimeInterval(-1))
        let store = RealtimeCredentialStore(record: missingRecord ? nil : .init(credentials: expired))
        let auth = AuthSession(credentialStore: store, transport: RealtimeRefreshTransport(result: .failure(AuthTransportError.terminalRejection)), now: { now })
        let connection = RecordingRealtimeConnection(result: .success(session(for: expired)))
        let coordinator = RealtimeSessionCoordinator(authSession: auth, connection: connection, supportedCapabilityProfiles: ["standard"])
        for _ in 0..<2 {
            await #expect(throws: RealtimeSessionCoordinatorError.authenticationRequired) {
                try await coordinator.connect()
            }
        }
        #expect(await store.record() == nil)
        #expect(await auth.currentState() == .unauthenticated)
        #expect(await connection.attempts().isEmpty)
    }

    @Test("a failed refresh network request preserves credentials and remains retryable")
    func transientCredentialFailureDoesNotBecomeLogout() async throws {
        let now = Date(timeIntervalSince1970: 1_750_001_300)
        let expired = try credentials(access: "expired", refresh: "valid", expiry: now.addingTimeInterval(-1))
        let store = RealtimeCredentialStore(record: .init(credentials: expired))
        let auth = AuthSession(credentialStore: store, transport: RealtimeRefreshTransport(result: .failure(URLError(.notConnectedToInternet))), now: { now })
        let connection = RecordingRealtimeConnection(result: .success(session(for: expired)))
        let coordinator = RealtimeSessionCoordinator(authSession: auth, connection: connection, supportedCapabilityProfiles: ["standard"])
        await #expect(throws: URLError.self) { try await coordinator.connect() }
        #expect(await store.record() != nil)
        #expect(await auth.currentState() != .unauthenticated)
        #expect(await connection.attempts().isEmpty)
    }

    private func credentials(access: String, refresh: String, expiry: Date) throws -> AuthCredentials {
        try .init(
            userID: .init("00000000-0000-0000-0000-000000000700"),
            deviceID: .init("00000000-0000-0000-0000-000000000701"),
            accessToken: access,
            accessTokenExpiresAt: expiry,
            refreshCredential: refresh
        )
    }

    private func session(for credentials: AuthCredentials) -> AuthenticatedClientSession {
        .init(userID: credentials.userID, deviceID: credentials.deviceID, protocolVersion: 1, capabilityProfile: "standard")
    }
}

private actor RealtimeCredentialStore: CredentialStore {
    private var value: AuthCredentialRecord?
    init(record: AuthCredentialRecord?) { value = record }
    func load() -> AuthCredentialRecord? { value }
    func save(_ record: AuthCredentialRecord) { value = record }
    func delete() { value = nil }
    func record() -> AuthCredentialRecord? { value }
}

private actor RealtimeRefreshTransport: AuthTransport {
    private let result: Result<AuthCredentials, Error>
    init(result: Result<AuthCredentials, Error>) { self.result = result }
    func refresh(_: RefreshRequest) throws -> AuthCredentials { try result.get() }
}

private actor RecordingRealtimeConnection: RealtimeConnection {
    struct Attempt: Equatable, Sendable {
        let accessToken: String
        let deviceID: DeviceID
        let profiles: Set<String>
    }

    private let result: Result<AuthenticatedClientSession, Error>
    private var recordedAttempts: [Attempt] = []
    private var disconnections = 0

    private let rejectedToken: String?
    init(result: Result<AuthenticatedClientSession, Error>, rejectedToken: String? = nil) {
        self.result = result; self.rejectedToken = rejectedToken
    }

    func connectAndAuthenticate(accessToken: String, deviceID: DeviceID, supportedCapabilityProfiles: Set<String>) throws -> AuthenticatedClientSession {
        recordedAttempts.append(.init(accessToken: accessToken, deviceID: deviceID, profiles: supportedCapabilityProfiles))
        if accessToken == rejectedToken { throw TLSFrameConnectionError.authenticationFailed }
        return try result.get()
    }

    func disconnect() { disconnections += 1 }
    func attempts() -> [Attempt] { recordedAttempts }
    func disconnectCount() -> Int { disconnections }
}
