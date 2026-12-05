import Foundation
import IMClientKit
import IMCore
import Testing
@testable import IMApp

@MainActor
@Suite("Account scoped authentication presentation", .timeLimit(.minutes(1)))
struct AuthenticationStateObserverTests {
    @Test("business HTTP rejection and real refresh decoding drive authentication presentation", arguments: [401, 403, 503])
    func httpRefreshDrivesPresentation(refreshStatus: Int) async throws {
        let credentials = try makeCredentials("http")
        let store = PresentationCredentialStore(credentials)
        let refresh = try HTTPDeviceCredentialAuthTransport(
            refreshEndpoint: URL(string: "https://account.example.test/api/device-credentials/refresh")!,
            transport: PresentationHTTPTransport(status: refreshStatus)
        )
        let session = AuthSession(credentialStore: store, transport: refresh)
        _ = try await session.restoreState()
        let epoch = await session.currentEpoch()
        let observer = AuthenticationStateObserver()
        defer { observer.stop() }
        var changes: [AuthenticationStateObserver.Change] = []
        observer.start(session: session, epoch: epoch) { changes.append($0) }
        let authorization = SessionHTTPAuthorization(session: session, epoch: epoch, transport: PresentationHTTPTransport(status: 401))
        let client = try HTTPDeviceSessionClient(endpoint: URL(string: "https://account.example.test/api/devices")!, credentials: authorization, transport: authorization)
        _ = try? await client.list(cursor: nil, pageSize: 10)
        if refreshStatus == 503 {
            #expect(await store.exists())
            #expect(await session.currentState() == .authenticated(accessTokenExpiresAt: credentials.accessTokenExpiresAt))
            #expect(changes.isEmpty)
        } else {
            try await wait { changes == [.authenticationRequired] }
            #expect(await session.currentState() == .unauthenticated)
            #expect(!(await store.exists()))
        }
    }

    @Test("a refresh outside the realtime runtime still reports reauthentication")
    func independentRefreshEndsPresentation() async throws {
        let credentials = try makeCredentials("a")
        let auth = AuthSession(credentialStore: PresentationCredentialStore(credentials), transport: PresentationRefresh(rejected: true, credentials: credentials))
        _ = try await auth.restoreState()
        let observer = AuthenticationStateObserver()
        defer { observer.stop() }
        var changes: [AuthenticationStateObserver.Change] = []
        observer.start(session: auth, epoch: await auth.currentEpoch()) { changes.append($0) }
        await #expect(throws: AuthSessionError.unauthenticated) { _ = try await auth.refresh() }
        try await wait { changes == [.authenticationRequired] }
    }

    @Test("protected-data failure pauses presentation and recovery can be observed again")
    func protectedDataDoesNotBecomeLogout() async throws {
        let credentials = try makeCredentials("a")
        let store = PresentationCredentialStore(credentials)
        let auth = AuthSession(credentialStore: store, transport: PresentationRefresh(credentials: credentials))
        _ = try await auth.restoreState()
        let observer = AuthenticationStateObserver()
        defer { observer.stop() }
        var changes: [AuthenticationStateObserver.Change] = []
        observer.start(session: auth, epoch: await auth.currentEpoch()) { changes.append($0) }
        await store.setSaveUnavailable(true)
        await #expect(throws: AuthSessionError.credentialsUnavailable) { _ = try await auth.refresh() }
        try await wait { changes == [.protectedDataUnavailable] }
        observer.stop()
        await store.setSaveUnavailable(false)
        await auth.retryCredentialStoreAccess()
        _ = try await auth.restoreState()
        observer.start(session: auth, epoch: await auth.currentEpoch()) { changes.append($0) }
        _ = try await auth.refresh()
        #expect(changes == [.protectedDataUnavailable])
        #expect(await store.exists())
    }

    @Test("a replacement observer never receives a queued terminal result for the old epoch")
    func observerReplacementRejectsOldQueuedResult() async throws {
        let a = try makeCredentials("a")
        let b = try makeCredentials("b")
        let auth = AuthSession(credentialStore: PresentationCredentialStore(a), transport: PresentationRefresh(credentials: a))
        _ = try await auth.restoreState()
        let oldEpoch = await auth.currentEpoch()
        try await auth.handleTerminalRejection()
        try await auth.establish(b)
        let newEpoch = await auth.currentEpoch()
        let observer = AuthenticationStateObserver()
        defer { observer.stop() }
        var oldChanges: [AuthenticationStateObserver.Change] = []
        var currentChanges: [AuthenticationStateObserver.Change] = []
        // Both starts run synchronously on MainActor, before either task can
        // resume. The cancelled old stream must not call the new handler.
        observer.start(session: auth, epoch: oldEpoch) { oldChanges.append($0) }
        observer.start(session: auth, epoch: newEpoch) { currentChanges.append($0) }
        try await auth.handleTerminalRejection()
        try await wait { currentChanges == [.authenticationRequired] }
        #expect(oldChanges.isEmpty)
    }

    @Test("terminal deletion failure has a distinct pending-cleanup destination")
    func terminalDeletionFailureIsNotOrdinaryProtectedData() async throws {
        let credentials = try makeCredentials("a")
        let store = PresentationCredentialStore(credentials, deleteUnavailable: true)
        let auth = AuthSession(credentialStore: store, transport: PresentationRefresh(credentials: credentials))
        _ = try await auth.restoreState()
        let epoch = await auth.currentEpoch()
        await #expect(throws: AuthSessionError.credentialsUnavailable) { try await auth.handleTerminalRejection() }
        let observer = AuthenticationStateObserver()
        defer { observer.stop() }
        var changes: [AuthenticationStateObserver.Change] = []
        observer.start(session: auth, epoch: epoch) { changes.append($0) }
        try await wait { changes == [.credentialDeletionPending] }
    }

    private func makeCredentials(_ account: String) throws -> AuthCredentials {
        try .init(userID: .init(account), deviceID: .init(account + "-device"), accessToken: "test-access",
                  accessTokenExpiresAt: .distantFuture, refreshCredential: "test-refresh")
    }
    private func wait(_ predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !predicate(), clock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        #expect(predicate())
    }
}
private actor PresentationCredentialStore: CredentialStore {
    private var record: AuthCredentialRecord?
    private var saveUnavailable = false
    private let deleteUnavailable: Bool
    init(_ credentials: AuthCredentials, deleteUnavailable: Bool = false) {
        record = .init(credentials: credentials); self.deleteUnavailable = deleteUnavailable
    }
    func load() -> AuthCredentialRecord? { record }
    func save(_ value: AuthCredentialRecord) throws {
        if saveUnavailable { throw CredentialStoreError.unavailable }
        record = value
    }
    func delete() throws {
        if deleteUnavailable { throw CredentialStoreError.unavailable }
        record = nil
    }
    func setSaveUnavailable(_ value: Bool) { saveUnavailable = value }
    func exists() -> Bool { record != nil }
}
private actor PresentationRefresh: AuthTransport {
    let rejected: Bool
    let credentials: AuthCredentials
    init(rejected: Bool = false, credentials: AuthCredentials) { self.rejected = rejected; self.credentials = credentials }
    func refresh(_ request: RefreshRequest) throws -> AuthCredentials {
        if rejected { throw AuthTransportError.terminalRejection }
        return credentials
    }
}

private struct PresentationHTTPTransport: AuthHTTPTransport {
    let status: Int
    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        return (Data(), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])))
    }
}
