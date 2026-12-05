import Foundation
import IMCore
import IMClientRuntime

/// Durable local exit intent. Implementations preserve the host's existing storage namespace.
public protocol ClientExitIntentStoring: Sendable {
    func isPending() async throws -> Bool
    func markPending() async throws
    func clearPending() async throws
}

public enum ClientSessionError: Error, Sendable { case busy, accountResourcesStillOpen }

/// Account session and resource ownership for the native iOS client.
/// UI routes and platform lifecycle notifications stay with the host. This owner retains
/// opening and realtime tasks until they drain, and never deletes credentials before stores close.
public actor ClientSession {
    private let auth: AuthSession
    private let bootstrap: ClientSessionBootstrapper
    private let exit: any ClientExitIntentStoring
    private let registrations: DeviceRegistrationStore?
    private var accounts: [ObjectIdentifier: (store: ObjectIdentifier, runtime: AccountRuntime)] = [:]
    private var searchServices: [ObjectIdentifier: SearchService] = [:]
    private var profileServices: [ObjectIdentifier: ProfileService] = [:]
    private var resourceServices: [ObjectIdentifier: ResourceService] = [:]
    private var contactServices: [ObjectIdentifier: ContactService] = [:]
    private var groupServices: [ObjectIdentifier: GroupService] = [:]
    private var receiptServices: [ObjectIdentifier: ReadReceiptService] = [:]
    private var messageServices: [ObjectIdentifier: MessageService] = [:]
    private var conversationServices: [ObjectIdentifier: ConversationService] = [:]
    private var stores: [ObjectIdentifier: GRDBLocalSyncStore] = [:]
    private struct Opened: Sendable { let store: GRDBLocalSyncStore; let identity: LocalAccountIdentity? }
    private var opening: (id: UUID, task: Task<Opened, Error>)?
    private var openDrainers: [CheckedContinuation<Void, Never>] = []
    private var exitRequested = false
    public enum Maintenance: Sendable, Hashable { case deviceRevocation, registrationCancellation }
    private var maintenance: [Maintenance: (id: UUID, task: Task<Void, Error>)] = [:]
    private var beginningExit: Task<Void, Error>?
    private var finishingExit: Task<Void, Error>?
    private struct Foreground {
        let id: UUID
        let account: AccountRuntime
        let runtime: ClientRuntime
        let task: Task<Void, Error>
    }
    private var foreground: Foreground?
    private var stoppingForeground: Task<Void, Never>?

    public init(authSession: AuthSession, bootstrapper: ClientSessionBootstrapper,
                exitIntent: any ClientExitIntentStoring, registrations: DeviceRegistrationStore? = nil) {
        auth = authSession; bootstrap = bootstrapper; exit = exitIntent; self.registrations = registrations
    }

    public func authenticatePassword(accountHandle: String, password: String,
        mode: OneTimePasswordAccountAssertionProvider.Mode = .authenticate,
        publicHandle: String? = nil, displayName: String? = nil, baseURL: URL,
        metadata: ClientDeviceRegistrationMetadata, recovery: IssuedCredentialRecoveryStore,
        transport: any AuthHTTPTransport = URLSessionAuthHTTPTransport(),
        ifCurrent epoch: AuthSessionEpoch? = nil) async throws -> GRDBLocalSyncStore {
        guard let registrations else { throw AccountAssertionCredentialProviderError.registrationOperationUnavailable }
        return try await open { [bootstrap] in
            let prepared = try await registrations.prepare(accountHandle: accountHandle)
            try Task.checkCancellation()
            let authenticator = try HTTPPasswordAccountAuthenticator(
                registrationEndpoint: baseURL.appendingPathComponent("api/account-auth/password/register"),
                assertionEndpoint: baseURL.appendingPathComponent("api/account-auth/password/assertion"), transport: transport)
            let assertion = OneTimePasswordAccountAssertionProvider(accountHandle: accountHandle, password: password,
                mode: mode, publicHandle: publicHandle, displayName: displayName, authenticator: authenticator)
            let provider = try HTTPAccountAssertionDeviceCredentialProvider(
                issueEndpoint: baseURL.appendingPathComponent("api/device-credentials"), assertionProvider: assertion,
                deviceIdentityProvider: prepared, operationStore: prepared, recovery: recovery,
                registrationMetadata: metadata, transport: transport)
            return Opened(store: try await bootstrap.establishSession(using: provider, ifCurrent: epoch), identity: nil)
        }.store
    }

    public func openEstablishedSession() async throws -> GRDBLocalSyncStore {
        try await open { [bootstrap] in .init(store: try await bootstrap.openEstablishedSession(), identity: nil) }.store
    }

    public func openLocallyEstablishedSession() async throws -> (store: GRDBLocalSyncStore, identity: LocalAccountIdentity) {
        let result = try await open { [bootstrap, exit] in
            let local = try await bootstrap.openLocallyEstablishedSession(isLocalExitPending: { try await exit.isPending() })
            return .init(store: local.store, identity: local.identity)
        }
        // Only the locally-established operation constructs this result.
        guard let identity = result.identity else { throw AuthSessionError.sessionInvalidated }
        return (result.store, identity)
    }

    private func open(_ operation: @escaping @Sendable () async throws -> Opened) async throws -> Opened {
        guard opening == nil, finishingExit == nil else { throw ClientSessionError.busy }
        guard !exitRequested else { throw OfflineReadBootstrapError.localExitPending }
        // Reserve before checking persistence: another actor call may enter during that read.
        let id = UUID()
        let task = Task { [exit] in
            guard try await !exit.isPending() else { throw OfflineReadBootstrapError.localExitPending }
            try Task.checkCancellation()
            return try await operation()
        }
        opening = (id, task)
        defer {
            if opening?.id == id {
                opening = nil
                let waiting = openDrainers; openDrainers.removeAll()
                for waiter in waiting { waiter.resume() }
            }
        }
        let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        do {
            try Task.checkCancellation()
            guard !exitRequested else { throw OfflineReadBootstrapError.localExitPending }
            stores[ObjectIdentifier(result.store)] = result.store
            return result
        } catch {
            // Cancellation may arrive after a successful open; ownership is not handed to the caller.
            stores[ObjectIdentifier(result.store)] = result.store
            try await closeLocalStore(result.store)
            throw error
        }
    }

    /// Retain the native account's scheduler and business activities before the UI adopts its handles.
    public func adoptAccount(_ account: AccountRuntime, store: GRDBLocalSyncStore) throws {
        let key = ObjectIdentifier(store)
        guard !exitRequested, stores[key] != nil, !accounts.values.contains(where: { $0.store == key }) else {
            throw ClientSessionError.busy
        }
        accounts[ObjectIdentifier(account)] = (key, account)
    }

    public func closeAccount(_ account: AccountRuntime) async {
        if foreground?.account === account { await suspendRealtime() }
        if let key = accounts[ObjectIdentifier(account)]?.store {
            await profileServices[key]?.close()
            profileServices.removeValue(forKey: key)
            await resourceServices[key]?.close()
            resourceServices.removeValue(forKey: key)
            await contactServices[key]?.close()
            contactServices.removeValue(forKey: key)
            await groupServices[key]?.close()
            groupServices.removeValue(forKey: key)
            await receiptServices[key]?.close()
            receiptServices.removeValue(forKey: key)
            await messageServices[key]?.close()
            messageServices.removeValue(forKey: key)
        }
        await account.close()
        accounts.removeValue(forKey: ObjectIdentifier(account))
    }

    /// One business facade per opened account store; all iOS pages for the account use it.
    public func conversations(for store: GRDBLocalSyncStore, accountID: UserID,
        requiresAuthorization: Bool = true,
        requestLatestVisible: @escaping @Sendable ([RoomID]) async throws -> Void = { _ in }) throws -> ConversationService {
        let key = ObjectIdentifier(store)
        guard !exitRequested, stores[key] != nil else { throw ClientSessionError.busy }
        if let existing = conversationServices[key] {
            guard existing.accountID == accountID else { throw ClientSessionError.busy }
            return existing
        }
        let service = ConversationService(accountID: accountID, store: store,
            requiresAuthorization: requiresAuthorization, requestLatestVisible: requestLatestVisible)
        conversationServices[key] = service
        return service
    }

    public func messages(for store: GRDBLocalSyncStore, accountID: UserID,
        sends: MessageSendOperationService, mutations: MessageMutationOperationService,
        forwards: ForwardPlanOperationService) throws -> MessageService {
        let key = ObjectIdentifier(store)
        guard !exitRequested, stores[key] != nil else { throw ClientSessionError.busy }
        if let existing = messageServices[key] {
            guard existing.accountID == accountID else { throw ClientSessionError.busy }
            return existing
        }
        let service = MessageService(accountID: accountID, store: store, sends: sends,
            mutations: mutations, forwards: forwards)
        messageServices[key] = service
        return service
    }

    public func search(for store: GRDBLocalSyncStore) throws -> SearchService {
        let key = ObjectIdentifier(store)
        guard !exitRequested, stores[key] != nil else { throw ClientSessionError.busy }
        if let existing = searchServices[key] { return existing }
        let service = SearchService(store: store)
        searchServices[key] = service
        return service
    }

    public func readReceipts(for store: GRDBLocalSyncStore, accountID: UserID,
        receipts: ReadReceiptOperationService, transport: any ClientReadReceiptTransport) throws -> ReadReceiptService {
        let key = ObjectIdentifier(store)
        guard !exitRequested, stores[key] != nil else { throw ClientSessionError.busy }
        if let existing = receiptServices[key] {
            guard existing.accountID == accountID else { throw ClientSessionError.busy }
            return existing
        }
        let service = ReadReceiptService(accountID: accountID, store: store, receipts: receipts, transport: transport)
        receiptServices[key] = service
        return service
    }

    public func profiles(for store: GRDBLocalSyncStore, accountID: UserID,
        presentations: ProfilePresentationRepository, names: NameOperationService) throws -> ProfileService {
        let key = ObjectIdentifier(store)
        guard !exitRequested, stores[key] != nil else { throw ClientSessionError.busy }
        if let existing = profileServices[key] {
            guard existing.accountID == accountID else { throw ClientSessionError.busy }
            return existing
        }
        let service = ProfileService(accountID: accountID, store: store, presentations: presentations, names: names)
        profileServices[key] = service; return service
    }

    public func resources(for store: GRDBLocalSyncStore, accountID: UserID, library: ResourceCenter,
        uploads: ResourceTransferEngine, downloads: ResourceDownloadCache, groupAvatars: GroupAvatarService) throws -> ResourceService {
        let key = ObjectIdentifier(store)
        guard !exitRequested, stores[key] != nil else { throw ClientSessionError.busy }
        if let existing = resourceServices[key] {
            guard existing.accountID == accountID else { throw ClientSessionError.busy }
            return existing
        }
        let service = ResourceService(accountID: accountID, store: store, library: library,
            uploads: uploads, downloads: downloads, groupAvatars: groupAvatars)
        resourceServices[key] = service; return service
    }

    public func contacts(for store: GRDBLocalSyncStore, accountID: UserID,
        social: SocialOperationService, direct: DirectRoomOperationService,
        directory: any PublicIdentityResolving & PublicIdentityPresentationResolving) throws -> ContactService {
        let key = ObjectIdentifier(store)
        guard !exitRequested, stores[key] != nil else { throw ClientSessionError.busy }
        if let existing = contactServices[key] {
            guard existing.accountID == accountID else { throw ClientSessionError.busy }
            return existing
        }
        let service = ContactService(accountID: accountID, store: store, social: social, direct: direct, directory: directory)
        contactServices[key] = service
        return service
    }

    public func groups(for store: GRDBLocalSyncStore, accountID: UserID,
        transport: any ClientMembershipDirectoryTransport, invitationReader: any ClientGroupInvitationManaging,
        creation: GroupCreationOperationService, membership: MembershipOperationService,
        capabilities: GroupCapabilityOperationService, invitations: InvitationOperationService,
        administration: MemberAdministrationOperationService,
        closeQueries: @escaping @Sendable () async -> Void = {}) throws -> GroupService {
        let key = ObjectIdentifier(store)
        guard !exitRequested, stores[key] != nil else { throw ClientSessionError.busy }
        if let existing = groupServices[key] {
            guard existing.accountID == accountID else { throw ClientSessionError.busy }
            return existing
        }
        let service = GroupService(accountID: accountID, store: store, transport: transport,
            invitationReader: invitationReader, creation: creation, membership: membership,
            capabilities: capabilities, invitations: invitations, administration: administration, closeQueries: closeQueries)
        groupServices[key] = service
        return service
    }

    public func closeLocalStore(_ store: GRDBLocalSyncStore) async throws {
        guard !accounts.values.contains(where: { $0.store == ObjectIdentifier(store) }) else {
            throw ClientSessionError.accountResourcesStillOpen
        }
        await profileServices[ObjectIdentifier(store)]?.close()
        await resourceServices[ObjectIdentifier(store)]?.close()
        await contactServices[ObjectIdentifier(store)]?.close()
        await groupServices[ObjectIdentifier(store)]?.close()
        await receiptServices[ObjectIdentifier(store)]?.close()
        await searchServices[ObjectIdentifier(store)]?.close()
        await messageServices[ObjectIdentifier(store)]?.close()
        await conversationServices[ObjectIdentifier(store)]?.close()
        try await bootstrap.closeLocalStore(store)
        profileServices.removeValue(forKey: ObjectIdentifier(store))
        resourceServices.removeValue(forKey: ObjectIdentifier(store))
        contactServices.removeValue(forKey: ObjectIdentifier(store))
        groupServices.removeValue(forKey: ObjectIdentifier(store))
        receiptServices.removeValue(forKey: ObjectIdentifier(store))
        searchServices.removeValue(forKey: ObjectIdentifier(store))
        messageServices.removeValue(forKey: ObjectIdentifier(store))
        conversationServices.removeValue(forKey: ObjectIdentifier(store))
        stores.removeValue(forKey: ObjectIdentifier(store))
    }

    /// Commit intent first; a failed write still blocks this owner's next login until retry.
    public func beginSignOut() async throws {
        if let finishingExit { return try await finishingExit.value }
        if let beginningExit { return try await beginningExit.value }
        exitRequested = true
        let task = Task { try await self.commitExitAndDrainOpening() }
        beginningExit = task
        defer { beginningExit = nil }
        try await task.value
    }

    private func commitExitAndDrainOpening() async throws {
        try await exit.markPending()
        opening?.task.cancel()
        await auth.invalidateOutstandingWork()
        if let task = opening?.task {
            _ = await task.result
            if opening != nil { await withCheckedContinuation { openDrainers.append($0) } }
        }
        await suspendRealtime()
    }

    /// The host first drains its page/media resources and closes captured stores through this owner.
    /// This durable tail belongs to the session, so cancellation of a disappearing view cannot truncate it.
    public func completeSignOut() async throws {
        if let beginningExit { try await beginningExit.value }
        if let finishingExit { return try await finishingExit.value }
        guard opening == nil, stores.isEmpty, accounts.isEmpty, foreground == nil, stoppingForeground == nil else {
            throw ClientSessionError.accountResourcesStillOpen
        }
        guard exitRequested else { throw OfflineReadBootstrapError.localExitPending }
        let task = Task { [auth, registrations, exit] in
            guard try await exit.isPending() else { throw OfflineReadBootstrapError.localExitPending }
            try await auth.handleTerminalRejection()
            try await registrations?.discardPendingRegistrations()
            try await exit.clearPending()
        }
        finishingExit = task
        defer { finishingExit = nil }
        try await task.value
        exitRequested = false
    }

    /// The host awaits this native operation; the session retains the physical task until drained.
    public func runRealtime(_ runtime: ClientRuntime, account: AccountRuntime,
                            onConnected: @escaping @Sendable () async -> Void = {}) async throws {
        guard !exitRequested, foreground == nil, stoppingForeground == nil else { throw ClientSessionError.busy }
        let id = UUID()
        let task = Task {
            do { try await account.runRealtime(runtime, onConnected: onConnected) }
            catch {
                await account.suspendRealtime()
                await runtime.stop()
                throw error
            }
            await account.suspendRealtime()
            await runtime.stop()
        }
        foreground = .init(id: id, account: account, runtime: runtime, task: task)
        defer { if foreground?.id == id { foreground = nil } }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    public func suspendRealtime() async {
        if let stoppingForeground { await stoppingForeground.value; return }
        guard let previous = foreground else { return }
        previous.task.cancel()
        let drain = Task {
            await previous.account.suspendRealtime()
            await previous.runtime.stop()
            _ = await previous.task.result
        }
        stoppingForeground = drain
        await drain.value
        if foreground?.id == previous.id { foreground = nil }
        stoppingForeground = nil
    }

    /// Maintenance belongs to the client, including while signed out. Platform observers only render results.
    public func runMaintenance(_ kind: Maintenance, operation: @escaping @Sendable () async throws -> Void) async throws {
        guard maintenance[kind] == nil else { throw ClientSessionError.busy }
        let id = UUID(), task = Task { try await operation() }
        maintenance[kind] = (id, task)
        defer { if maintenance[kind]?.id == id { maintenance.removeValue(forKey: kind) } }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    public func suspendMaintenance() async {
        let captured = maintenance
        for item in captured.values { item.task.cancel() }
        for (kind, item) in captured {
            _ = await item.task.result
            if maintenance[kind]?.id == item.id { maintenance.removeValue(forKey: kind) }
        }
    }

    public func ownedStoreCount() -> Int { stores.count }
    public func activeTaskCount() -> Int { (opening == nil ? 0 : 1) + (foreground == nil ? 0 : 1) + maintenance.count }

}
