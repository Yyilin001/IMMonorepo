import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import IMCore
import Testing

@Suite("client session bootstrap")
struct ClientSessionBootstrapperTests {
    @Test func accountAndBackgroundStorageUseTheSameNewGeneration() throws {
        let database = URL(fileURLWithPath: "/support/sync.sqlite")
        let roots = AccountStorageRoots(databaseURL: database, cachesDirectory: URL(fileURLWithPath: "/cache"))
        #expect(roots.persistent.path == "/support/sync.sqlite.accounts-v59")
        #expect(roots.cache.path == "/cache/sync.sqlite.accounts-v59")
        #expect(roots.persistent == AccountStorageRoots.persistentDirectory(for: database))
        #expect(try BackgroundTransferCoordinator.defaultRoot().lastPathComponent == "IMBackgroundTransfers-v59")
    }

    @Test("late issued authority is durably relinquished after cancellation, logout or replacement", arguments: ["cancel", "logout", "replacement", "adopted"])
    func relinquishesLateIssuedResult(ending: String) async throws {
        let url = temporarySessionBootstrapDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = try AuthCredentials(userID: .init("old-account"), deviceID: .init("old-device"),
            accessToken: "old-access", accessTokenExpiresAt: .distantFuture, refreshCredential: "old-refresh")
        let replacement = try AuthCredentials(userID: .init("new-account"), deviceID: .init("new-device"),
            accessToken: "new-access", accessTokenExpiresAt: .distantFuture, refreshCredential: "new-refresh")
        let credentialStore = SessionBootstrapCredentialStore()
        let queue = DeviceRevocationStore(persistence: RevocationTestPersistence())
        let persistence = IssuedRecoveryTestPersistence()
        let recovery = IssuedCredentialRecoveryStore(persistence: persistence, revocations: queue)
        let auth = AuthSession(credentialStore: credentialStore, transport: SessionBootstrapRefreshTransport(), revocationScheduler: queue)
        let bootstrapper = ClientSessionBootstrapper(authSession: auth,
            localStoreBootstrapper: .init(bindingStore: SessionBootstrapBindingStore()), databaseURL: url)
        let provider = DeferredRecoveringBootstrapProvider(credentials: credentials, recovery: recovery)
        let task = Task { try await bootstrapper.establishSession(using: provider) }
        await provider.waitUntilStarted()
        if ending == "cancel" { task.cancel() }
        else if ending == "logout" { try await auth.handleTerminalRejection() }
        else { try await auth.establish(ending == "adopted" ? credentials : replacement) }
        await provider.release()
        if ending == "cancel" {
            await #expect(throws: CancellationError.self) { try await task.value }
        } else {
            await #expect(throws: AuthSessionError.sessionInvalidated) { try await task.value }
        }
        #expect(await credentialStore.load()?.credentials == (ending == "replacement" ? replacement : ending == "adopted" ? credentials : nil))
        #expect(try await queue.jobs().map(\.intent.deviceID) == (ending == "adopted" ? [] : [credentials.deviceID]))
        #expect(try persistence.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("logout fences a login that has not yet begun credential issuance")
    func logoutPreventsLateEstablishmentStart() async throws {
        let url = temporarySessionBootstrapDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentialStore = SessionBootstrapCredentialStore()
        let auth = AuthSession(credentialStore: credentialStore, transport: SessionBootstrapRefreshTransport())
        let bootstrapper = ClientSessionBootstrapper(authSession: auth,
            localStoreBootstrapper: .init(bindingStore: SessionBootstrapBindingStore()), databaseURL: url)
        let expected = await auth.currentEpoch()
        let credentials = try AuthCredentials(userID: .init("old-account"), deviceID: .init("old-device"),
            accessToken: "test-access", accessTokenExpiresAt: .distantFuture, refreshCredential: "test-refresh")
        let provider = SessionBootstrapProvider(credentials: credentials)
        await auth.invalidateOutstandingWork()
        try await auth.handleTerminalRejection()
        await #expect(throws: AuthSessionError.sessionInvalidated) {
            try await bootstrapper.establishSession(using: provider, ifCurrent: expected)
        }
        #expect(await provider.issuedCount() == 0)
        #expect(await credentialStore.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("an unauthenticated installation never opens the local store")
    func unauthenticatedInstallationRequiresTrustedCredentials() async throws {
        let databaseURL = temporarySessionBootstrapDatabaseURL()
        let credentialStore = SessionBootstrapCredentialStore()
        let authSession = AuthSession(credentialStore: credentialStore, transport: SessionBootstrapRefreshTransport())
        let bootstrapper = ClientSessionBootstrapper(
            authSession: authSession,
            localStoreBootstrapper: LocalStoreBootstrapper(bindingStore: SessionBootstrapBindingStore()),
            databaseURL: databaseURL
        )

        await #expect(throws: ClientSessionBootstrapError.authenticationRequired) {
            try await bootstrapper.openEstablishedSession()
        }
        #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
    }

    @Test("trusted credentials establish the session before the bound local store opens")
    func trustedCredentialsEstablishBeforeStoreOpen() async throws {
        let databaseURL = temporarySessionBootstrapDatabaseURL()
        let credentialStore = SessionBootstrapCredentialStore()
        let bindingStore = SessionBootstrapBindingStore()
        let issued = try AuthCredentials(
            userID: .init("00000000-0000-0000-0000-000000000601"),
            deviceID: .init("00000000-0000-0000-0000-000000000602"),
            accessToken: "access",
            accessTokenExpiresAt: .distantFuture,
            refreshCredential: "refresh"
        )
        let provider = SessionBootstrapProvider(credentials: issued)
        let first = ClientSessionBootstrapper(
            authSession: AuthSession(credentialStore: credentialStore, transport: SessionBootstrapRefreshTransport()),
            localStoreBootstrapper: LocalStoreBootstrapper(bindingStore: bindingStore),
            databaseURL: databaseURL
        )

        _ = try await first.establishSession(using: provider)
        #expect(await provider.issuedCount() == 1)
        #expect((await credentialStore.load())?.credentials == issued)
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))

        let restored = ClientSessionBootstrapper(
            authSession: AuthSession(credentialStore: credentialStore, transport: SessionBootstrapRefreshTransport()),
            localStoreBootstrapper: LocalStoreBootstrapper(bindingStore: bindingStore),
            databaseURL: databaseURL
        )
        _ = try await restored.openEstablishedSession()
        #expect(await provider.issuedCount() == 1)
    }

    @Test("production scoped bootstrap reopens retained commands through a fresh store object")
    func scopedBootstrapOwnsStoreCloseAndReopen() async throws {
        let url = temporarySessionBootstrapDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = try AuthCredentials(userID: .init("account-a"), deviceID: .init("device-a"),
                                                accessToken: "access", accessTokenExpiresAt: .distantFuture, refreshCredential: "refresh")
        let bootstrapper = ClientSessionBootstrapper(
            authSession: AuthSession(credentialStore: SessionBootstrapCredentialStore(), transport: SessionBootstrapRefreshTransport()),
            localStoreBootstrapper: .init(bindingStore: SessionBootstrapBindingStore()),
            databaseURL: url, accountStorageRoots: .init(persistent: url.appendingPathExtension("accounts"), cache: url.appendingPathExtension("caches"))
        )
        let first = try await bootstrapper.establishSession(using: SessionBootstrapProvider(credentials: credentials))
        let scope = try #require(await bootstrapper.storageScope(for: first))
        #expect(scope.accountID == credentials.userID)
        #expect(scope.database.primary != url)
        let command = try await persistDurableMessage(in: first, roomID: .init("room-a"),
            clientMessageID: .init("pending-a"), text: "preserve")
        try await bootstrapper.closeLocalStore(first)
        let reopened = try await bootstrapper.openEstablishedSession()
        #expect(reopened !== first)
        #expect(try await bootstrapper.storageScope(for: reopened) == scope)
        try await bootstrapper.closeLocalStore(first)
        #expect(try await savedDurableMessages(in: reopened) == [command])
        try await bootstrapper.closeLocalStore(reopened)
    }

    @Test("a late old account provider cannot overwrite a newer bootstrap")
    func lateAccountProviderCannotReplaceNewSession() async throws {
        let url = temporarySessionBootstrapDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentialStore = SessionBootstrapCredentialStore()
        let auth = AuthSession(credentialStore: credentialStore, transport: SessionBootstrapRefreshTransport())
        let bootstrapper = ClientSessionBootstrapper(authSession: auth, localStoreBootstrapper: .init(bindingStore: SessionBootstrapBindingStore()),
                                                      databaseURL: url, accountStorageRoots: .init(persistent: url.appendingPathExtension("accounts"), cache: url.appendingPathExtension("caches")))
        let a = try AuthCredentials(userID: .init("account-a"), deviceID: .init("device-a"), accessToken: "a", accessTokenExpiresAt: .distantFuture, refreshCredential: "a-refresh")
        let b = try AuthCredentials(userID: .init("account-b"), deviceID: .init("device-b"), accessToken: "b", accessTokenExpiresAt: .distantFuture, refreshCredential: "b-refresh")
        let provider = DelayedSessionBootstrapProvider(credentials: a)
        let old = Task { try await bootstrapper.establishSession(using: provider) }
        await provider.waitUntilIssued()
        let newStore = try await bootstrapper.establishSession(using: SessionBootstrapProvider(credentials: b))
        await provider.release()
        await #expect(throws: AuthSessionError.sessionInvalidated) { try await old.value }
        #expect(await credentialStore.load()?.credentials == b)
        #expect(try await bootstrapper.storageScope(for: newStore)?.accountID == b.userID)
        try await bootstrapper.closeLocalStore(newStore)
    }

    @Test("revocation while opening the database still requests authentication, not a storage error")
    func revocationDuringLocalStoreOpen() async throws {
        let url = temporarySessionBootstrapDatabaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentials = try AuthCredentials(userID: .init("account-a"), deviceID: .init("device-a"), accessToken: "a", accessTokenExpiresAt: .distantFuture, refreshCredential: "a-refresh")
        let auth = AuthSession(credentialStore: SessionBootstrapCredentialStore(), transport: SessionBootstrapRefreshTransport())
        try await auth.establish(credentials)
        let binding = DelayedSessionBindingStore()
        let bootstrapper = ClientSessionBootstrapper(authSession: auth, localStoreBootstrapper: .init(bindingStore: binding), databaseURL: url)
        let opening = Task { try await bootstrapper.openEstablishedSession() }
        await binding.waitUntilRead()
        try await auth.handleTerminalRejection()
        await binding.release()
        await #expect(throws: ClientSessionBootstrapError.authenticationRequired) { try await opening.value }
    }

    @Test("a replay-operation provider is finalized only after credentials are established")
    func finalizesIssuedCredentialsAfterSessionPersistence() async throws {
        let databaseURL = temporarySessionBootstrapDatabaseURL()
        let credentialStore = SessionBootstrapCredentialStore()
        let issued = try AuthCredentials(
            userID: .init("00000000-0000-0000-0000-000000000611"),
            deviceID: .init("00000000-0000-0000-0000-000000000612"),
            accessToken: "access",
            accessTokenExpiresAt: .distantFuture,
            refreshCredential: "refresh"
        )
        let provider = FinalizingSessionBootstrapProvider(credentials: issued, credentialStore: credentialStore)
        let bootstrapper = ClientSessionBootstrapper(
            authSession: AuthSession(credentialStore: credentialStore, transport: SessionBootstrapRefreshTransport()),
            localStoreBootstrapper: LocalStoreBootstrapper(bindingStore: SessionBootstrapBindingStore()),
            databaseURL: databaseURL
        )

        _ = try await bootstrapper.establishSession(using: provider)

        #expect(await provider.finalizedCredentials() == [issued])
        #expect(await provider.sawPersistedCredentialsBeforeFinalization())
    }
}

private actor SessionBootstrapCredentialStore: CredentialStore {
    private var record: AuthCredentialRecord?
    func load() -> AuthCredentialRecord? { record }
    func save(_ record: AuthCredentialRecord) { self.record = record }
    func delete() { record = nil }
}

private actor SessionBootstrapBindingStore: InstallationBindingStore {
    private var binding: LocalInstallationBinding?
    func load() -> LocalInstallationBinding? { binding }
    func save(_ binding: LocalInstallationBinding) { self.binding = binding }
    func delete() { binding = nil }
}

private actor SessionBootstrapProvider: AccountDeviceCredentialProvider {
    private let credentials: AuthCredentials
    private var count = 0
    init(credentials: AuthCredentials) { self.credentials = credentials }
    func issueDeviceCredentials() -> AuthCredentials { count += 1; return credentials }
    func issuedCount() -> Int { count }
}

private actor FinalizingSessionBootstrapProvider: AccountDeviceCredentialProvider, AccountDeviceCredentialIssueFinalizer {
    private let credentials: AuthCredentials
    private let credentialStore: SessionBootstrapCredentialStore
    private var finalized: [AuthCredentials] = []
    private var observedPersistence = false

    init(credentials: AuthCredentials, credentialStore: SessionBootstrapCredentialStore) {
        self.credentials = credentials
        self.credentialStore = credentialStore
    }

    func issueDeviceCredentials() -> AuthCredentials { credentials }

    func finalizeIssuedDeviceCredentials(_ credentials: AuthCredentials) async throws {
        observedPersistence = (await credentialStore.load())?.credentials == credentials
        finalized.append(credentials)
    }

    func discardIssuedDeviceCredentials(_ credentials: AuthCredentials) {}
    func finalizedCredentials() -> [AuthCredentials] { finalized }
    func sawPersistedCredentialsBeforeFinalization() -> Bool { observedPersistence }
}

private actor SessionBootstrapRefreshTransport: AuthTransport {
    func refresh(_: RefreshRequest) throws -> AuthCredentials {
        throw AuthTransportError.terminalRejection
    }
}

private func temporarySessionBootstrapDatabaseURL() -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "im-session-bootstrap-\(UUID().uuidString)", directoryHint: .isDirectory)
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appending(path: "state.sqlite")
}

private actor DelayedSessionBootstrapProvider: AccountDeviceCredentialProvider {
    let credentials: AuthCredentials
    private var issued = false
    private var observer: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?
    init(credentials: AuthCredentials) { self.credentials = credentials }
    func issueDeviceCredentials() async -> AuthCredentials {
        issued = true
        observer?.resume(); observer = nil
        await withCheckedContinuation { continuation = $0 }
        return credentials
    }
    func waitUntilIssued() async { if !issued { await withCheckedContinuation { observer = $0 } } }
    func release() { continuation?.resume(); continuation = nil }
}

private actor DelayedSessionBindingStore: InstallationBindingStore {
    private let binding = LocalInstallationBinding(value: UUID())
    private var entered = false
    private var observer: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?
    func load() async -> LocalInstallationBinding? {
        entered = true
        observer?.resume(); observer = nil
        await withCheckedContinuation { continuation = $0 }
        return binding
    }
    func save(_ value: LocalInstallationBinding) {}
    func delete() {}
    func waitUntilRead() async { if !entered { await withCheckedContinuation { observer = $0 } } }
    func release() { continuation?.resume(); continuation = nil }
}

private actor DeferredRecoveringBootstrapProvider: AccountDeviceCredentialProvider, AccountDeviceCredentialIssueFinalizer {
    let credentials: AuthCredentials
    let recovery: IssuedCredentialRecoveryStore
    private var receipt: DeviceRevocationIntent?
    private var started = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    init(credentials: AuthCredentials, recovery: IssuedCredentialRecoveryStore) {
        self.credentials = credentials; self.recovery = recovery
    }
    func issueDeviceCredentials() async throws -> AuthCredentials {
        started = true; observer?.resume(); observer = nil
        await withCheckedContinuation { waiter = $0 }
        receipt = try await recovery.receive(credentials, operationID: UUID())
        return credentials
    }
    func finalizeIssuedDeviceCredentials(_ credentials: AuthCredentials) async throws {
        try await recovery.adopt(receipt!)
    }
    func discardIssuedDeviceCredentials(_ credentials: AuthCredentials) async throws {
        try await recovery.abandon(receipt!)
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { observer = $0 }
    }
    func release() { waiter?.resume(); waiter = nil }
}
