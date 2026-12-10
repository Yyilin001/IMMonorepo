import Foundation
import IMCore
import IMRealtimeProtocol
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

@Suite("auth session")
struct AuthSessionTests {

    @Test("Refresh cannot replace or move backwards the session revocation capability", arguments: [false, true])
    func preservesRevocationCapability(regressionExpiry: Bool) async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_100)
        let old = try credentials(expiry: now.addingTimeInterval(-1), refresh: "old-refresh")
        let successor = try AuthCredentials(userID: old.userID, deviceID: old.deviceID,
            accessToken: "new-access", accessTokenExpiresAt: now.addingTimeInterval(60), refreshCredential: "new-refresh",
            revocationCredential: regressionExpiry ? old.revocationCredential : .generate(),
            revocationCredentialExpiresAt: regressionExpiry ? old.revocationCredentialExpiresAt.addingTimeInterval(-1) : old.revocationCredentialExpiresAt)
        let store = InMemoryCredentialStore(record: .init(credentials: old))
        let transport = AuthTransportStub(result: .success(successor))
        let session = AuthSession(credentialStore: store, transport: transport, now: { now })
        await #expect(throws: AuthSessionError.malformedCredentials) { try await session.accessToken() }
        let stored = try #require(await store.record())
        #expect(stored.credentials == old)
        #expect(stored.pendingRefreshOperationID != nil)
        let sent = try #require(await transport.requests().first)
        #expect(sent.revocationCredential == old.revocationCredential)
    }

    @Test("Refresh accepts monotonically extended sliding revocation capability expiry")
    func acceptsSlidingRevocationCapabilityRenewal() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_100)
        let old = try credentials(expiry: now.addingTimeInterval(-1), refresh: "sliding-old-refresh")
        let extendedExpiry = old.revocationCredentialExpiresAt.addingTimeInterval(3_600)
        let successor = try AuthCredentials(
            userID: old.userID,
            deviceID: old.deviceID,
            accessToken: "sliding-new-access",
            accessTokenExpiresAt: now.addingTimeInterval(900),
            refreshCredential: "sliding-new-refresh",
            revocationCredential: old.revocationCredential,
            revocationCredentialExpiresAt: extendedExpiry
        )
        let store = InMemoryCredentialStore(record: .init(credentials: old))
        let transport = AuthTransportStub(result: .success(successor))
        let session = AuthSession(credentialStore: store, transport: transport, now: { now })
        #expect(try await session.accessToken() == "sliding-new-access")
        #expect(await store.record()?.credentials == successor)
        #expect(try await session.ownsCredentialSession(old))
    }

    @Test("Submission window bounds and recovery wire codec round-trip firstSubmissionDeadlineMilliseconds")
    func submissionWindowAndRecoveryWireRoundTrip() throws {
        let createdMs: UInt64 = 1_750_000_000_000
        let deadlineMs = createdMs + 60_000
        #expect(MessageSendSubmissionWindow.isWithinFirstSubmissionHorizon(
            firstSubmissionDeadlineMilliseconds: deadlineMs,
            nowMilliseconds: createdMs
        ))
        #expect(!MessageSendSubmissionWindow.isWithinFirstSubmissionHorizon(
            firstSubmissionDeadlineMilliseconds: createdMs + MessageSendSubmissionWindow.maximumFirstSubmissionHorizonMilliseconds + 1,
            nowMilliseconds: createdMs
        ))
        #expect(!MessageSendSubmissionWindow.isPastRecoveryRetention(
            firstSubmissionDeadlineMilliseconds: deadlineMs,
            nowMilliseconds: deadlineMs + MessageSendSubmissionWindow.maximumRecoveryRetentionMilliseconds
        ))
        #expect(MessageSendSubmissionWindow.isPastRecoveryRetention(
            firstSubmissionDeadlineMilliseconds: deadlineMs,
            nowMilliseconds: deadlineMs + MessageSendSubmissionWindow.maximumRecoveryRetentionMilliseconds + 1
        ))

        let command = try MessageSendOperationCommand(
            command: .init(
                roomID: .init(uuid: UUID()),
                senderUserID: .init(uuid: UUID()),
                clientMessageID: .init(uuid: UUID()),
                text: "window test",
                limits: .init(maxUTF8Bytes: 64)
            ),
            firstSubmissionDeadlineMilliseconds: deadlineMs
        )
        let request = try MessageSendOperationRecoveryRequest(
            identity: command.identity,
            fingerprint: command.fingerprint,
            domainFingerprint: command.command.fingerprint,
            action: .closeIfAbsent,
            firstSubmissionDeadlineMilliseconds: command.firstSubmissionDeadlineMilliseconds
        )
        #expect(request.hasMatchingDeadlineFingerprint)
        let roundTripped = try MessageSendOperationWireCodec.decode(
            recovery: MessageSendOperationWireCodec.encode(recovery: request)
        )
        #expect(roundTripped == request)

        let tampered = try MessageSendOperationRecoveryRequest(
            identity: command.identity,
            fingerprint: command.fingerprint,
            domainFingerprint: command.command.fingerprint,
            action: .query,
            firstSubmissionDeadlineMilliseconds: deadlineMs + 1
        )
        #expect(!tampered.hasMatchingDeadlineFingerprint)
    }

    @Test("The atomic credential record requires the revocation proof and expiry")
    func credentialRecordRoundTrip() throws {
        let credentials = try credentials(expiry: .distantFuture, refresh: "record-refresh")
        let record = AuthCredentialRecord(credentials: credentials, pendingRefreshOperationID: UUID())
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(AuthCredentialRecord.self, from: data) == record)
        let original = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for field in ["revocationCredential", "revocationCredentialExpiresAt"] {
            var body = original
            var values = try #require(body["credentials"] as? [String: Any])
            values.removeValue(forKey: field)
            body["credentials"] = values
            let incomplete = try JSONSerialization.data(withJSONObject: body)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(AuthCredentialRecord.self, from: incomplete) }
        }
    }
    @Test("a cancelled refresh waiter exits while the shared rotation remains owned and completes")
    func cancelledRefreshWaitDoesNotWaitForNetwork() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_100)
        let old = try credentials(expiry: now.addingTimeInterval(-1), refresh: "cancel-predecessor")
        let successor = try credentials(expiry: now.addingTimeInterval(60), refresh: "cancel-successor")
        let store = InMemoryCredentialStore(record: .init(credentials: old))
        let transport = BlockingAuthTransport(response: successor)
        let session = AuthSession(credentialStore: store, transport: transport, now: { now })
        let cancelled = Task { try await session.accessToken() }
        await transport.waitForFirstRequest()
        cancelled.cancel()
        let exitedBeforeRelease = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                do { _ = try await cancelled.value; return false }
                catch is CancellationError { return true }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                // Release on failure as well so the fixture cannot leak a
                // suspended shared rotation while the assertion fails.
                await transport.release()
                return false
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
        #expect(exitedBeforeRelease)
        #expect(await store.record()?.pendingRefreshOperationID != nil)
        await transport.release()
        #expect(try await session.accessToken() == successor.accessToken)
        #expect(await store.record()?.credentials == successor)
        #expect(await store.record()?.pendingRefreshOperationID == nil)
        #expect(await transport.requestCount() == 1)
    }

    @Test("local logout recovery distinguishes missing, expired and locked credentials without refresh")
    func restoresLocalStateWithoutNetwork() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_200)
        let expired = try credentials(expiry: now.addingTimeInterval(-1), refresh: "local-only")
        let transport = AuthTransportStub(result: .failure(AuthTransportError.terminalRejection))
        let absent = AuthSession(credentialStore: InMemoryCredentialStore(), transport: transport, now: { now })
        #expect(try await absent.restoreState() == .unauthenticated)
        let present = AuthSession(credentialStore: InMemoryCredentialStore(record: .init(credentials: expired)), transport: transport, now: { now })
        #expect(try await present.restoreState() == .authenticated(accessTokenExpiresAt: expired.accessTokenExpiresAt))
        let lockedStore = InMemoryCredentialStore(loadFailure: .unavailable)
        let locked = AuthSession(credentialStore: lockedStore, transport: transport, now: { now })
        await #expect(throws: AuthSessionError.credentialsUnavailable) { try await locked.restoreState() }
        await lockedStore.setLoadFailure(nil)
        await locked.retryCredentialStoreAccess()
        #expect(try await locked.restoreState() == .unauthenticated)
        #expect(await transport.requests().isEmpty)
    }

    @Test("cold-start pending operation is reused and atomically cleared after success")
    func reusesPendingOperation() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let operationID = UUID(uuidString: "00000000-0000-0000-0000-000000000201")!
        let old = try credentials(expiry: now.addingTimeInterval(-1), refresh: "test-refresh-predecessor")
        let successor = try credentials(expiry: now.addingTimeInterval(60), refresh: "test-refresh-successor")
        let store = InMemoryCredentialStore(record: .init(credentials: old, pendingRefreshOperationID: operationID))
        let transport = AuthTransportStub(result: .success(successor))
        let session = AuthSession(credentialStore: store, transport: transport, now: { now })

        let token = try await session.accessToken()

        #expect(token == successor.accessToken)
        #expect(await transport.requests() == [.init(userID: old.userID, deviceID: old.deviceID, refreshCredential: old.refreshCredential, operationID: operationID)])
        let stored = try #require(await store.record())
        #expect(stored.credentials == successor)
        #expect(stored.pendingRefreshOperationID == nil)
    }

    @Test("concurrent callers share one durable refresh operation")
    func sharesOneRefresh() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_100)
        let old = try credentials(expiry: now.addingTimeInterval(-1), refresh: "test-refresh-predecessor")
        let successor = try credentials(expiry: now.addingTimeInterval(60), refresh: "test-refresh-successor")
        let store = InMemoryCredentialStore(record: .init(credentials: old))
        let transport = BlockingAuthTransport(response: successor)
        let session = AuthSession(
            credentialStore: store,
            transport: transport,
            makeUUID: { UUID(uuidString: "00000000-0000-0000-0000-000000000202")! },
            now: { now }
        )

        let first = Task { try await session.refresh() }
        await transport.waitForFirstRequest()
        let second = Task { try await session.refresh() }
        await Task.yield()
        await transport.release()
        let firstValue = try await first.value
        let secondValue = try await second.value

        #expect(firstValue == successor)
        #expect(secondValue == successor)
        #expect(await transport.requestCount() == 1)
        #expect(await store.saveCount() == 2) // pending record, then successor record
    }

    @Test("temporary Keychain unavailability pauses without sending refresh or clearing credentials")
    func temporaryCredentialStoreFailureIsNotLogout() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_200)
        let store = InMemoryCredentialStore(loadFailure: .unavailable)
        let transport = AuthTransportStub(result: .failure(AuthTransportError.terminalRejection))
        let session = AuthSession(credentialStore: store, transport: transport, now: { now })

        await #expect(throws: AuthSessionError.credentialsUnavailable) {
            _ = try await session.accessToken()
        }
        #expect(await session.currentState() == .credentialsUnavailable)
        #expect(await transport.requests().isEmpty)
    }

    @Test("temporary Keychain unavailability can recover after protected data returns")
    func retryingCredentialStoreAccessReloadsThePreservedSession() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_250)
        let preserved = try credentials(expiry: now.addingTimeInterval(60), refresh: "test-refresh-preserved")
        let store = InMemoryCredentialStore(
            record: .init(credentials: preserved),
            loadFailure: .unavailable
        )
        let transport = AuthTransportStub(result: .failure(AuthTransportError.terminalRejection))
        let session = AuthSession(credentialStore: store, transport: transport, now: { now })

        await #expect(throws: AuthSessionError.credentialsUnavailable) {
            _ = try await session.accessToken()
        }
        await store.setLoadFailure(nil)
        await session.retryCredentialStoreAccess()

        #expect(try await session.accessToken() == preserved.accessToken)
        #expect(await session.currentState() == .authenticated(accessTokenExpiresAt: preserved.accessTokenExpiresAt))
        #expect(await transport.requests().isEmpty)
    }

    @Test("terminal refresh rejection clears the device credential")
    func terminalRejectionLogsOut() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_300)
        let store = InMemoryCredentialStore(record: .init(credentials: try credentials(expiry: now.addingTimeInterval(-1), refresh: "test-refresh-predecessor")))
        let transport = AuthTransportStub(result: .failure(AuthTransportError.terminalRejection))
        let session = AuthSession(credentialStore: store, transport: transport, now: { now })

        await #expect(throws: AuthSessionError.unauthenticated) {
            _ = try await session.accessToken()
        }
        #expect(await store.record() == nil)
        #expect(await session.currentState() == .unauthenticated)
    }

    @Test("trusted initial credentials become the sole durable session record")
    func establishesCredentialsThroughTheSessionBoundary() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_400)
        let established = try credentials(expiry: now.addingTimeInterval(60), refresh: "initial-refresh")
        let store = InMemoryCredentialStore()
        let transport = AuthTransportStub(result: .failure(AuthTransportError.terminalRejection))
        let session = AuthSession(credentialStore: store, transport: transport, now: { now })

        try await session.establish(established)

        #expect(try await session.accessToken() == established.accessToken)
        #expect(await store.record() == .init(credentials: established))
        #expect(await session.currentState() == .authenticated(accessTokenExpiresAt: established.accessTokenExpiresAt))
        #expect(await transport.requests().isEmpty)
    }

    @Test("a stale refresh cannot restore credentials after a new session is established")
    func staleRefreshCannotOverwriteEstablishedCredentials() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_500)
        let expired = try credentials(expiry: now.addingTimeInterval(-1), refresh: "old-refresh")
        let successor = try credentials(expiry: now.addingTimeInterval(60), refresh: "old-successor")
        let established = try AuthCredentials(
            userID: .init("00000000-0000-0000-0000-000000000205"),
            deviceID: .init("00000000-0000-0000-0000-000000000206"),
            accessToken: "new-access-token",
            accessTokenExpiresAt: now.addingTimeInterval(120),
            refreshCredential: "new-refresh"
        )
        let store = InMemoryCredentialStore(record: .init(credentials: expired))
        let transport = BlockingAuthTransport(response: successor)
        let session = AuthSession(credentialStore: store, transport: transport, now: { now })

        let refresh = Task { try await session.refresh() }
        await transport.waitForFirstRequest()
        try await session.establish(established)
        await transport.release()

        await #expect(throws: AuthSessionError.sessionInvalidated) {
            _ = try await refresh.value
        }
        #expect(await store.record() == .init(credentials: established))
        #expect(try await session.accessToken() == established.accessToken)
    }

    private func credentials(expiry: Date, refresh: String) throws -> AuthCredentials {
        try .init(
            userID: .init("00000000-0000-0000-0000-000000000203"),
            deviceID: .init("00000000-0000-0000-0000-000000000204"),
            accessToken: "test-access-token",
            accessTokenExpiresAt: expiry,
            refreshCredential: refresh
        )
    }
}

private actor InMemoryCredentialStore: CredentialStore {
    private var value: AuthCredentialRecord?
    private var loadFailure: CredentialStoreError?
    private var writes = 0

    init(record: AuthCredentialRecord? = nil, loadFailure: CredentialStoreError? = nil) {
        value = record
        self.loadFailure = loadFailure
    }

    func load() throws -> AuthCredentialRecord? {
        if let loadFailure { throw loadFailure }
        return value
    }
    func save(_ record: AuthCredentialRecord) { value = record; writes += 1 }
    func delete() { value = nil }
    func record() -> AuthCredentialRecord? { value }
    func saveCount() -> Int { writes }
    func setLoadFailure(_ failure: CredentialStoreError?) { loadFailure = failure }
}

private actor AuthTransportStub: AuthTransport {
    private let result: Result<AuthCredentials, Error>
    private var sent: [RefreshRequest] = []

    init(result: Result<AuthCredentials, Error>) { self.result = result }
    func refresh(_ request: RefreshRequest) throws -> AuthCredentials {
        sent.append(request)
        return try result.get()
    }
    func requests() -> [RefreshRequest] { sent }
}

private actor BlockingAuthTransport: AuthTransport {
    private let response: AuthCredentials
    private var sent: [RefreshRequest] = []
    private var firstRequestWaiter: CheckedContinuation<Void, Never>?
    private var responseWaiter: CheckedContinuation<Void, Never>?

    init(response: AuthCredentials) { self.response = response }

    func refresh(_ request: RefreshRequest) async throws -> AuthCredentials {
        sent.append(request)
        firstRequestWaiter?.resume()
        firstRequestWaiter = nil
        await withCheckedContinuation { responseWaiter = $0 }
        return response
    }

    func waitForFirstRequest() async {
        guard sent.isEmpty else { return }
        await withCheckedContinuation { firstRequestWaiter = $0 }
    }
    func release() { responseWaiter?.resume(); responseWaiter = nil }
    func requestCount() -> Int { sent.count }
}
