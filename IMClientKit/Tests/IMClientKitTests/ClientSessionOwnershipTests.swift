import Foundation
import Testing
import IMCore
import IMClientRuntime
import IMClientKit

@Suite(.timeLimit(.minutes(1))) struct ClientSessionOwnershipTests {
    @Test func exitRetainsIntentAndCredentialsUntilStoreReallyCloses() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await f.session.openEstablishedSession()
        #expect(await f.session.ownedStoreCount() == 1)
        try await f.session.beginSignOut()
        await #expect(throws: ClientSessionError.self) { try await f.session.completeSignOut() }
        #expect(await f.marker.pending)
        #expect(await f.credentials.record != nil)
        await f.closeFailure.set(true)
        await #expect(throws: ClientSessionBootstrapError.self) { try await f.session.closeLocalStore(store) }
        #expect(await f.session.ownedStoreCount() == 1)
        #expect(await f.marker.pending)
        await f.closeFailure.set(false)
        try await f.session.closeLocalStore(store)
        try await f.session.completeSignOut()
        #expect(await f.credentials.record == nil)
        #expect(await f.credentials.deletions == 1)
        #expect(await !f.marker.pending)
        #expect(await f.session.ownedStoreCount() == 0)
        await #expect(throws: ClientSessionBootstrapError.self) { _ = try await f.session.openEstablishedSession() }
    }

    @Test func accountActivitiesDrainBeforeTheOwnedDatabaseCanClose() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = try await f.session.openEstablishedSession(), account = AccountRuntime(), barrier = Barrier()
        try await f.session.adoptAccount(account, store: store)
        await account.startActivity(id: "blocked-file-operation") { await barrier.wait(); try Task.checkCancellation() }
        await barrier.waitUntilStarted()
        await #expect(throws: ClientSessionError.self) { try await f.session.closeLocalStore(store) }
        let closing = Task { await f.session.closeAccount(account) }
        // An activity that has not physically returned still fences SQLite close.
        await #expect(throws: ClientSessionError.self) { try await f.session.closeLocalStore(store) }
        await barrier.release(); await closing.value
        try await f.session.closeLocalStore(store)
        #expect(await f.session.ownedStoreCount() == 0)
        #expect(await f.credentials.record != nil) // close preserves login
    }

    @Test func callerCancellationDoesNotTruncateCommittedExit() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // Restore identity before terminal rejection, just as a restored App would.
        _ = try await f.auth.restoreState()
        await f.credentials.blockDeletion()
        try await f.session.beginSignOut()
        let first = Task { try await f.session.completeSignOut() }
        await f.credentials.deleteBarrier.waitUntilStarted()
        first.cancel()
        #expect(await f.marker.pending)
        #expect(await f.credentials.record != nil)
        await f.credentials.deleteBarrier.release()
        try await first.value
        #expect(await !f.marker.pending)
        #expect(await f.credentials.deletions == 1)
    }

    @Test func pendingExitBlocksOpenAndMaintenanceCancellationDrainsPhysicalWork() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await f.marker.markPending()
        await #expect(throws: OfflineReadBootstrapError.self) { _ = try await f.session.openEstablishedSession() }
        #expect(await f.session.ownedStoreCount() == 0)
        let barrier = Barrier()
        let running = Task { try await f.session.runMaintenance(.deviceRevocation) { await barrier.wait(); try Task.checkCancellation() } }
        await barrier.waitUntilStarted()
        running.cancel()
        #expect(await f.session.activeTaskCount() == 1)
        await #expect(throws: ClientSessionError.self) {
            try await f.session.runMaintenance(.deviceRevocation) {}
        }
        let draining = Task { await f.session.suspendMaintenance() }
        await barrier.release()
        await draining.value
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await f.session.activeTaskCount() == 0)
    }

    @Test func exitFencesAnOpeningThatIgnoresCancellationUntilDiskReturns() async throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await f.binding.blockSave()
        let opening = Task { try await f.session.openEstablishedSession() }
        await f.binding.barrier.waitUntilStarted()
        let exit = Task { try await f.session.beginSignOut() }
        await f.marker.waitUntilMarked()
        #expect(await f.session.activeTaskCount() == 1)
        await f.binding.barrier.release()
        _ = await opening.result
        try await exit.value
        #expect(await f.session.activeTaskCount() == 0)
        #expect(await f.session.ownedStoreCount() == 0)
        try await f.session.completeSignOut()
        #expect(await f.credentials.record == nil)
    }
}

private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("client-session-" + UUID().uuidString)
    let credentials: Credentials
    let binding = Binding()
    let marker = ExitMarker()
    let closeFailure = CloseFailure()
    let auth: AuthSession
    let session: ClientSession
    init() throws {
        credentials = Credentials(try .init(userID: .init(UUID().uuidString), deviceID: .init(UUID().uuidString),
            accessToken: "test-access", accessTokenExpiresAt: .distantFuture, refreshCredential: "test-refresh",
            revocationCredential: .generate(), revocationCredentialExpiresAt: .distantFuture))
        auth = AuthSession(credentialStore: credentials, transport: NoRefresh(), revocationScheduler: Revocations())
        let failure = closeFailure
        let bootstrap = ClientSessionBootstrapper(authSession: auth, localStoreBootstrapper: .init(bindingStore: binding),
            databaseURL: root.appendingPathComponent("unused.sqlite"),
            accountStorageRoots: .init(persistent: root.appendingPathComponent("accounts"), cache: root.appendingPathComponent("cache")),
            beforeClosingLocalStore: { _ in try await failure.check() })
        session = ClientSession(authSession: auth, bootstrapper: bootstrap, exitIntent: marker)
    }
}
private actor Barrier {
    private var started = false
    private var released = false
    private var starts: [CheckedContinuation<Void, Never>] = []
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        started = true; starts.forEach { $0.resume() }; starts.removeAll()
        if !released { await withCheckedContinuation { waiter = $0 } }
    }
    func waitUntilStarted() async { if !started { await withCheckedContinuation { starts.append($0) } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
private actor Credentials: CredentialStore {
    var record: AuthCredentialRecord?
    var deletions = 0
    let deleteBarrier = Barrier()
    private var blocks = false
    init(_ credentials: AuthCredentials) { record = .init(credentials: credentials) }
    func load() -> AuthCredentialRecord? { record }
    func save(_ value: AuthCredentialRecord) { record = value }
    func blockDeletion() { blocks = true }
    func delete() async { if blocks { await deleteBarrier.wait() }; deletions += 1; record = nil }
}
private actor Binding: InstallationBindingStore {
    private var value: LocalInstallationBinding?
    let barrier = Barrier()
    private var blocks = false
    func blockSave() { blocks = true }
    func load() -> LocalInstallationBinding? { value }
    func save(_ value: LocalInstallationBinding) async { if blocks { await barrier.wait() }; self.value = value }
    func delete() { value = nil }
}
private actor ExitMarker: ClientExitIntentStoring {
    var pending = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func isPending() -> Bool { pending }
    func markPending() { pending = true; waiters.forEach { $0.resume() }; waiters.removeAll() }
    func waitUntilMarked() async { if !pending { await withCheckedContinuation { waiters.append($0) } } }
    func clearPending() { pending = false }
}
private actor CloseFailure {
    var fails = false
    func set(_ value: Bool) { fails = value }
    func check() throws { if fails { throw ClientSessionBootstrapError.localStoreCloseFailed } }
}
private struct NoRefresh: AuthTransport {
    func refresh(_ request: RefreshRequest) async throws -> AuthCredentials { throw URLError(.notConnectedToInternet) }
}

private actor Revocations: DeviceRevocationScheduling {
    private var intents: [DeviceRevocationIntent] = []
    func enqueue(_ intent: DeviceRevocationIntent) { intents.append(intent) }
}
