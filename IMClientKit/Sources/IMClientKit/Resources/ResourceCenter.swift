import Foundation
import IMCore

public struct ResourceDirectoryQuery: Equatable, Sendable {
    public let roomID: RoomID?
    public let kind: MediaPresentation.Kind?
    public let category: ResourceCategory
    public let search: String
    public let retainedOnly: Bool
    public let before: ResourceDirectoryCursor?
    public let limit: Int

    public init(roomID: RoomID? = nil, kind: MediaPresentation.Kind? = nil, category: ResourceCategory = .all, search: String = "",
                retainedOnly: Bool = false, before: ResourceDirectoryCursor? = nil, limit: Int = 50) throws {
        guard (1...100).contains(limit), search.utf8.count <= 255 else { throw ResourceStorageError.invalidRecord }
        self.roomID = roomID; self.kind = kind; self.category = category; self.search = search; self.before = before; self.limit = limit
        self.retainedOnly = retainedOnly
    }
}

public enum ResourceDirectorySnapshot: Equatable, Sendable {
    case available(ResourceDirectoryPage)
    case unavailable(previous: ResourceDirectoryPage?)
}

/// One coordinator per account incarnation. Streams carry only immutable
/// directory values; transfer executors remain the owners of job transitions.
public actor ResourceCenter {
    private struct OwnerSubscription {
        let query: ResourceBusinessOwnerQuery
        let continuation: AsyncStream<ResourceBusinessOwnerSnapshot>.Continuation
        var previous: ResourceBusinessOwnerSnapshot?
        var readGeneration: UInt64 = 0
    }
    private struct TransferSubscription {
        let query: ResourceTransferQuery
        let continuation: AsyncStream<ResourceTransferSnapshot>.Continuation
        var base: ResourceTransferSnapshot?
        var previous: ResourceTransferSnapshot?
        var readGeneration: UInt64 = 0
    }
    private struct Subscription {
        let query: ResourceDirectoryQuery
        let continuation: AsyncStream<ResourceDirectorySnapshot>.Continuation
        var previous: ResourceDirectorySnapshot?
        var readGeneration: UInt64 = 0
    }
    public let scope: AccountStorageScope
    let files: ResourceFileStore
    private let store: GRDBLocalSyncStore
    private let indexMeter: ResourceIndexStorageMeter
    private var subscriptions: [UUID: Subscription] = [:]
    private var transferSubscriptions: [UUID: TransferSubscription] = [:]
    private var uploadObservers: [UUID: AsyncStream<[UUID: ResourceTransferAttemptProgress]>.Continuation] = [:]
    private var observesProgress: Bool { !transferSubscriptions.isEmpty || !uploadObservers.isEmpty }
    private var ownerSubscriptions: [UUID: OwnerSubscription] = [:]
    private var observation: Task<Void, Never>?
    private let progress = ResourceTransferProgressHub()
    private var progressObservation: Task<Void, Never>?
    private var nativeProgressPolling: Task<Void, Never>?
    private var nativeSamples: [ManagedResourceTransferID: ResourceTransferAttemptProgress] = [:]
    private var nativeSampleGeneration: UInt64 = 0
    private var closed = false
    private let operations = ResourceOperationScope(limit: 4)
    private var downloads: ResourceDownloadCache?
    private var backgroundDownloads: BackgroundDownloadCoordinator?
    private var uploads: ResourceTransferEngine?
    private var preparationCancellations: [UUID: SharedOperation<Void>] = [:]
    private var uploadPauses: [UUID: SharedOperation<Void>] = [:]
    private var closing: Task<Void, Never>?
    private let commandOwner = UUID()

    private init(scope: AccountStorageScope, store: GRDBLocalSyncStore, files: ResourceFileStore, journal: ResourceFileJournal) {
        self.scope = scope; self.store = store; self.files = files
        indexMeter = ResourceIndexStorageMeter(journal: journal)
    }

    public static func make(scope: AccountStorageScope, store: GRDBLocalSyncStore,
                            policy: ResourceStoragePolicy = .standard,
                            protection: any ResourceFileProtectionWriting = SystemResourceFileProtectionWriter()) async throws -> ResourceCenter {
        let journal = await store.resourceFileJournal()
        let files = try ResourceFileStore(scope: scope, journal: journal, policy: policy, protection: protection)
        // The previous account process cannot still own foreground I/O. Show
        // interrupted intent immediately, even before any new download starts.
        try journal.recoverForegroundDownloads(owner: UUID())
        try journal.recoverBackgroundResumeOwners(owner: UUID())
        try await files.reconcileFiles()
        try await store.pruneResourceTransferHistory()
        let center = ResourceCenter(scope: scope, store: store, files: files, journal: journal)
        await center.start()
        return center
    }

    public func snapshots(for query: ResourceDirectoryQuery) async throws -> AsyncStream<ResourceDirectorySnapshot> {
        guard !closed else { throw ResourceStorageError.closed }
        guard subscriptions.count + transferSubscriptions.count + ownerSubscriptions.count + uploadObservers.count < 16 else { throw ResourceStorageError.capacityExceeded }
        let id = UUID()
        let (stream, continuation) = AsyncStream<ResourceDirectorySnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
        subscriptions[id] = .init(query: query, continuation: continuation)
        await refresh(id)
        return stream
    }

    public func close() async {
        if let closing { await closing.value; return }
        let work = Task { await self.performClose() }
        closing = work
        await work.value
    }

    private func performClose() async {
        if !closed {
            closed = true
            for subscription in subscriptions.values { subscription.continuation.finish() }
            subscriptions.removeAll()
            for subscription in transferSubscriptions.values { subscription.continuation.finish() }
            transferSubscriptions.removeAll()
            for observer in uploadObservers.values { observer.finish() }
            uploadObservers.removeAll()
            for subscription in ownerSubscriptions.values { subscription.continuation.finish() }
            ownerSubscriptions.removeAll()
            observation?.cancel()
            progress.close()
            progressObservation?.cancel()
            nativeProgressPolling?.cancel()
        }
        let cancellations = Array(preparationCancellations.values) + Array(uploadPauses.values)
        for work in cancellations { work.cancel() }
        let engine = uploads; uploads = nil
        await engine?.close()
        await operations.close()
        for work in cancellations { _ = await work.result }
        let task = observation
        await task?.value
        observation = nil
        await progressObservation?.value
        progressObservation = nil
        await nativeProgressPolling?.value
        nativeProgressPolling = nil
        await downloads?.close()
        await backgroundDownloads?.close()
        await files.close()
    }

    public func transferSnapshots(for query: ResourceTransferQuery) async throws -> AsyncStream<ResourceTransferSnapshot> {
        guard !closed else { throw ResourceStorageError.closed }
        try await operations.run { try await self.store.pruneResourceTransferHistory() }
        guard !closed else { throw ResourceStorageError.closed }
        guard subscriptions.count + transferSubscriptions.count + ownerSubscriptions.count + uploadObservers.count < 16 else { throw ResourceStorageError.capacityExceeded }
        let id = UUID()
        let (stream, continuation) = AsyncStream<ResourceTransferSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.removeTransferSubscription(id) } }
        transferSubscriptions[id] = .init(query: query, continuation: continuation)
        startNativeProgressPolling()
        await refreshTransfer(id)
        return stream
    }

    /// Live attempts only. The chat timeline already owns a consistent journal
    /// snapshot, so no transfer history query or pagination is needed here.
    public func uploadProgressUpdates() throws -> AsyncStream<[UUID: ResourceTransferAttemptProgress]> {
        guard !closed else { throw ResourceStorageError.closed }
        guard subscriptions.count + transferSubscriptions.count + ownerSubscriptions.count + uploadObservers.count < 16 else {
            throw ResourceStorageError.capacityExceeded
        }
        let id = UUID()
        let pair = AsyncStream<[UUID: ResourceTransferAttemptProgress]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeUploadObserver(id) } }
        uploadObservers[id] = pair.continuation
        pair.continuation.yield(Self.uploadAttempts(in: transferProgressValues()))
        startNativeProgressPolling()
        return pair.stream
    }

    private static func uploadAttempts(in values: [ManagedResourceTransferID: ResourceTransferAttemptProgress]) -> [UUID: ResourceTransferAttemptProgress] {
        var uploads: [UUID: ResourceTransferAttemptProgress] = [:]
        for (id, attempt) in values {
            if case .upload(let job) = id { uploads[job] = attempt }
        }
        return uploads
    }

    func beginUploadProgress(job: UUID, expectedBytes: Int64, partNumber: Int? = nil) throws -> ResourceTransferProgressReporter {
        guard !closed else { throw ResourceStorageError.closed }
        return try progress.begin(transfer: .upload(job), expectedBytes: expectedBytes, partNumber: partNumber)
    }
    /// Installs read-only scheduling observations, never another task owner.
    public func observingTransfer<T: Sendable>(_ transfer: ManagedResourceTransferID,
        operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard !closed else { throw ResourceStorageError.closed }
        return try await ResourceTransferWaitScope.$context.withValue(.init(transfer: transfer, hub: progress), operation: operation)
    }

    public func retryTransfer(_ id: ManagedResourceTransferID) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        try await operations.run { try await self.store.retryManagedResourceTransfer(id) }
    }
    public func enqueueDownload(_ key: ResourceKey, source: ResourceMessageSource) async throws -> ManagedResourceTransferID {
        try Task.checkCancellation()
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            let id = try await self.store.resourceFileJournal().enqueueManualDownload(key, source: source)
            return .download(id)
        }
    }
    public func prepareMessageDownload(mediaID: MediaID, message: MediaMessageLocation) async throws -> ResourceReadPreparation {
        try Task.checkCancellation()
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            let journal = await self.store.resourceFileJournal()
            try journal.requireMessageAccess(message, mediaID: mediaID)
            let key = ResourceKey(home: .room(message.roomID), mediaID: mediaID)
            let source = try await self.store.resourceMessageSource(key, location: message)
            let original = try await self.files.variantSnapshots(for: key).first(where: { $0.descriptor.key.rendition == .original })
            if let original {
                if try await self.files.hasPublishedBytes(checksum: original.descriptor.checksum, bytes: original.descriptor.byteCount) { return .local }
                if let source { return .queued(.download(try journal.enqueueManualDownload(key, source: source))) }
            }
            return try await self.files.prepareUnresolvedMessageDownload(mediaID: mediaID, message: message, allowCached: original == nil)
        }
    }
    public func businessOwnerSnapshots(for query: ResourceBusinessOwnerQuery) async throws -> AsyncStream<ResourceBusinessOwnerSnapshot> {
        guard !closed else { throw ResourceStorageError.closed }
        guard subscriptions.count + transferSubscriptions.count + ownerSubscriptions.count + uploadObservers.count < 16 else { throw ResourceStorageError.capacityExceeded }
        let id = UUID(), pair = AsyncStream<ResourceBusinessOwnerSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeOwnerSubscription(id) } }
        ownerSubscriptions[id] = .init(query: query, continuation: pair.continuation)
        await refreshOwner(id)
        return pair.stream
    }
    public func containsBusinessOwner(_ owner: ResourceBusinessOwner, transfer: ManagedResourceTransferID) async throws -> Bool {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run { try await self.store.resourceHasBusinessOwner(owner, transfer: transfer) }
    }
    public func planProfileDisposition(transfer: ManagedResourceTransferID, intentID: UUID) async throws -> ResourceProfileDispositionPlan {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            let intent = try await self.store.profileResourceDisposition(transfer: transfer, intentID: intentID)
            return .init(id: UUID(), transfer: transfer, incarnation: self.scope.incarnation, owner: self.commandOwner, intent: intent)
        }
    }
    public func commitProfileDisposition(_ plan: ResourceProfileDispositionPlan) async throws {
        try Task.checkCancellation()
        guard !closed else { throw ResourceStorageError.closed }
        guard plan.incarnation == scope.incarnation, plan.owner == commandOwner else { throw AccountStorageError.scopeMismatch }
        let work: SharedOperation<Void>
        if let existing = preparationCancellations[plan.id] { work = existing }
        else {
            guard preparationCancellations.count < 4 else { throw ResourceOperationScopeError.busy }
            work = SharedOperation { try await self.performProfileDisposition(plan) }
            preparationCancellations[plan.id] = work
        }
        try await work.value
    }
    private func performProfileDisposition(_ plan: ResourceProfileDispositionPlan) async throws {
        defer { preparationCancellations[plan.id] = nil }
        try await operations.run {
            if let id = try await self.store.commitResourceProfileDisposition(plan), let engine = await self.uploads {
                try await engine.drainRequestedCancellation(id: id)
            }
        }
    }
    public func retryCancellation(_ id: ManagedResourceTransferID) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        try await operations.run { try await self.store.retryManagedResourceCancellation(id) }
    }
    public func downloadNetworkPreferences() async throws -> ResourceDownloadNetworkPreferences {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            try await self.store.resourceFileJournal().downloadNetworkPreferences()
        }
    }
    public func setDownloadNetworkPreferences(_ value: ResourceDownloadNetworkPreferences) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        try await operations.run {
            try await self.store.resourceFileJournal().setDownloadNetworkPreferences(value)
        }
    }
    public func cancelTransfer(_ id: ManagedResourceTransferID) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        guard case .download(let job) = id else { throw ResourceTransferManagementError.actionUnavailable }
        try await operations.run { try await self.performDownloadCancellation(job) }
    }

    public func attachUploads(_ engine: ResourceTransferEngine) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        try await engine.requireAttachment(resources: self, store: store)
        guard !closed else { throw ResourceStorageError.closed }
        guard uploads == nil || uploads === engine else { throw ResourceStorageError.conflict }
        uploads = engine
    }

    public func planPreparationCancellation(_ transfer: ManagedResourceTransferID) async throws -> ResourcePreparationCancellationPlan {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            guard let intents = try await self.store.preparationCancellationParents(transfer) else { throw ResourceTransferManagementError.actionUnavailable }
            return .init(id: UUID(), transfer: transfer, incarnation: self.scope.incarnation, owner: self.commandOwner, intents: intents)
        }
    }
    public func planUnboundCancellation(_ transfer: ManagedResourceTransferID) async throws -> ResourceUnboundCancellationPlan {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            guard let identity = try await self.store.unboundResourceIdentity(transfer) else { throw ResourceTransferManagementError.actionUnavailable }
            return .init(id: UUID(), transfer: transfer, incarnation: self.scope.incarnation, owner: self.commandOwner, identity: identity)
        }
    }
    public func cancelUnbound(_ plan: ResourceUnboundCancellationPlan) async throws {
        try Task.checkCancellation()
        guard !closed else { throw ResourceStorageError.closed }
        guard plan.incarnation == scope.incarnation, plan.owner == commandOwner else { throw AccountStorageError.scopeMismatch }
        let work: SharedOperation<Void>
        if let existing = preparationCancellations[plan.id] { work = existing }
        else {
            guard preparationCancellations.count < 4 else { throw ResourceOperationScopeError.busy }
            work = SharedOperation { try await self.performUnboundCancellation(plan) }
            preparationCancellations[plan.id] = work
        }
        try await work.value
    }
    private func performUnboundCancellation(_ plan: ResourceUnboundCancellationPlan) async throws {
        defer { preparationCancellations[plan.id] = nil }
        try await operations.run {
            if let id = try await self.store.cancelUnboundResource(plan), let engine = await self.uploads {
                try await engine.drainRequestedCancellation(id: id)
            }
        }
    }

    /// The account owns this command after confirmation. A disappearing page
    /// detaches its waiter, while the committed withdrawal and I/O drain finish.
    public func cancelPreparation(_ plan: ResourcePreparationCancellationPlan) async throws {
        try Task.checkCancellation()
        guard !closed else { throw ResourceStorageError.closed }
        guard plan.incarnation == scope.incarnation, plan.owner == commandOwner else { throw AccountStorageError.scopeMismatch }
        let work: SharedOperation<Void>
        if let existing = preparationCancellations[plan.id] { work = existing }
        else {
            guard preparationCancellations.count < 4 else { throw ResourceOperationScopeError.busy }
            work = SharedOperation { try await self.performPreparationCancellation(plan) }
            preparationCancellations[plan.id] = work
        }
        try await work.value
    }

    private func performPreparationCancellation(_ plan: ResourcePreparationCancellationPlan) async throws {
        defer { preparationCancellations[plan.id] = nil }
        try await operations.run {
            let ids = try await self.store.cancelResourcePreparation(plan)
            for id in ids {
                try Task.checkCancellation()
                if let engine = await self.uploads { try await engine.drainRequestedCancellation(id: id) }
            }
        }
    }
    private func performDownloadCancellation(_ job: UUID) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        let journal = await store.resourceFileJournal()
        if try journal.downloadIsBackground(job) {
            if let backgroundDownloads { try await backgroundDownloads.requestCancellation(jobID: job) }
            else {
                // Native initialization will reconcile this durable command
                // when the account transport is attached after local startup.
                try await store.requestBackgroundDownloadCancellation(id: job, accountID: scope.accountID)
            }
            await downloads?.cancelBackgroundResumption(job)
        }
        else if let downloads { try await downloads.controlForegroundDownload(job, control: .cancel) }
        else { try await files.cancelForegroundDownload(job) }
    }
    public func pauseTransfer(_ id: ManagedResourceTransferID) async throws {
        try Task.checkCancellation()
        guard !closed else { throw ResourceStorageError.closed }
        if case .serverImport(let job) = id {
            try await operations.run { try await self.store.requestManagedImportPause(job) }
            return
        }
        if case .upload(let job) = id {
            let work: SharedOperation<Void>
            if let existing = uploadPauses[job] { work = existing }
            else {
                guard uploadPauses.count < 4 else { throw ResourceOperationScopeError.busy }
                work = SharedOperation { try await self.performUploadPause(job) }
                uploadPauses[job] = work
            }
            try await work.value
            return
        }
        guard case .download(let job) = id else { throw ResourceTransferManagementError.actionUnavailable }
        try await operations.run {
            let journal = await self.store.resourceFileJournal()
            if try journal.downloadIsBackground(job) {
                if let coordinator = await self.backgroundDownloads { try await coordinator.requestPause(jobID: job) }
                else { try await self.store.requestBackgroundDownloadPause(id: job, accountID: self.scope.accountID) }
            } else if let cache = await self.downloads { try await cache.controlForegroundDownload(job, control: .pause) }
            else { _ = try journal.requestForegroundDownloadControl(job, control: .pause, liveOwner: nil) }
        }
    }
    private func performUploadPause(_ job: UUID) async throws {
        defer { uploadPauses[job] = nil }
        try await operations.run {
            try await self.store.requestManagedUploadPause(job)
            if let engine = await self.uploads { try await engine.drainRequestedPause(id: job) }
        }
    }
    public func resumeTransfer(_ id: ManagedResourceTransferID) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        try await operations.run { try await self.store.resumeManagedResourceTransfer(id) }
    }

    /// The account runtime supplies its authenticated network leaf once. File
    /// ownership remains here for cache, avatars, staging and management UI.
    public func downloadCache(using network: ClientMediaDownloadService, automaticNetwork: ResourceAutomaticNetworkSource = .system, recoveryNow: @escaping @Sendable () -> Date = Date.init) async throws -> ResourceDownloadCache {
        guard !closed else { throw ResourceStorageError.closed }
        if let downloads { return downloads }
        let journal = await store.resourceFileJournal()
        guard !closed else { throw ResourceStorageError.closed }
        if let downloads { return downloads }
        let cache = try ResourceDownloadCache(files: files, journal: journal, network: network, progress: progress, background: backgroundDownloads, automaticNetwork: automaticNetwork, recoveryNow: recoveryNow)
        downloads = cache
        return cache
    }

    public func attachBackgroundDownloads(_ coordinator: BackgroundDownloadCoordinator) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        try await coordinator.requireAttachment(accountID: scope.accountID, files: files)
        guard !closed else { throw ResourceStorageError.closed }
        guard backgroundDownloads == nil || backgroundDownloads === coordinator else { throw ResourceStorageError.conflict }
        backgroundDownloads = coordinator
        await downloads?.attachBackgroundDownloads(coordinator)
        guard !closed else { await coordinator.close(); throw ResourceStorageError.closed }
    }

    public func containsSource(_ source: ResourceMessageSource, for key: ResourceKey) async throws -> Bool {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            let visible = try await self.store.resourceContainsSource(key, source: source)
            guard await !self.closed else { throw ResourceStorageError.closed }
            return visible
        }
    }

    public func details(for key: ResourceKey, beforeSources: ResourceSourceCursor? = nil) async throws -> ResourceDetailSnapshot? {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            let journal = await self.store.resourceFileJournal()
            let generation = try journal.currentAccessGeneration()
            guard try await self.store.resourceIsVisible(key) else { return nil }
            let variants = try await self.files.variantSnapshots(for: key)
            let metadata = try await self.store.resourceDetailMetadata(key, before: beforeSources)
            guard generation == (try journal.currentAccessGeneration()), let metadata else { return nil }
            return .init(descriptor: metadata.descriptor, sources: metadata.sources,
                nextSourceCursor: metadata.nextSourceCursor, variants: variants)
        }
    }

    public func storageSnapshot(reconcile: Bool = false) async throws -> ResourceStorageSnapshot {
        guard !closed else { throw ResourceStorageError.closed }
        do {
            let snapshot = try await operations.run {
                if reconcile { try await self.files.reconcileFiles() }
                var value = try await self.files.snapshot()
                value.indexBytes = await self.indexMeter.read()
                try Task.checkCancellation()
                return value
            }
            guard !closed else { throw ResourceStorageError.closed }
            return snapshot
        } catch is CancellationError where closed && !Task.isCancelled {
            // Account shutdown cancels the scoped read. Its caller still
            // needs to distinguish this from dismissing the storage view.
            throw ResourceStorageError.closed
        }
    }

    /// Creating/reconnecting a native session is account work too. Close drains
    /// setup and its cancelled result before retiring the scoped directories.
    package func withBackgroundSetup<Result: Sendable>(
        onCancelledValue: @escaping @Sendable (Result) async -> Void,
        _ operation: @escaping @Sendable (ResourceFileStore, AccountStorageScope) async throws -> Result
    ) async throws -> Result {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run(onCancelledValue: onCancelledValue) {
            try await operation(self.files, self.scope)
        }
    }

    public func setStoragePolicy(_ policy: ResourceStoragePolicy) async throws -> ResourceQuotaSnapshot {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run { try await self.files.setStoragePolicy(policy) }
    }

    public func planCleanup(fileIDs: [LocalResourceFileID]? = nil) async throws -> ResourceCleanupPlan {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run { try await self.files.planCleanup(fileIDs: fileIDs) }
    }

    public func planCleanup(resources: [ResourceKey]) async throws -> ResourceSelectionCleanupPlan {
        guard !closed else { throw ResourceStorageError.closed }
        guard !resources.isEmpty, resources.count <= 100 else { throw ResourceStorageError.invalidRecord }
        let resources = Array(Set(resources))
        return try await operations.run {
            let journal = await self.store.resourceFileJournal()
            var fileIDs = Set<LocalResourceFileID>(), unavailable = 0, absent = 0
            for resource in resources {
                try Task.checkCancellation()
                guard try await self.store.resourceIsVisible(resource) else { unavailable += 1; continue }
                let ids = try journal.cleanupFileIDs(for: resource)
                if ids.isEmpty { absent += 1 }
                fileIDs.formUnion(ids)
            }
            // An empty explicit selection must never become nil (all files).
            let plan = try await self.files.planCleanup(fileIDs: Array(fileIDs))
            return ResourceSelectionCleanupPlan(plan: plan, resourceCount: resources.count,
                unavailableResourceCount: unavailable, absentResourceCount: absent)
        }
    }

    public func commitCleanup(_ plan: ResourceCleanupPlan) async throws -> ResourceCleanupResult {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run { try await self.files.commitCleanup(plan) }
    }

    public func variants(for resource: ResourceKey) async throws -> [ResourceVariantSnapshot] {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            let journal = await self.store.resourceFileJournal()
            let generation = try journal.currentAccessGeneration()
            guard try await self.store.resourceIsVisible(resource) else { return [] }
            let values = try await self.files.variantSnapshots(for: resource)
            guard generation == (try journal.currentAccessGeneration()), try await self.store.resourceIsVisible(resource) else { return [] }
            return values
        }
    }

    public func setRetained(_ retained: Bool, variant: ResourceVariantKey) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        try await operations.run {
            if retained, try await !self.store.resourceIsVisible(variant.resource) { throw ResourceStorageError.unavailable }
            try await self.files.setVariantRetained(retained, key: variant)
        }
    }

    public func planUnavailableRetentionRelease() async throws -> ResourceUnavailableRetentionPlan {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run {
            let journal = await self.store.resourceFileJournal()
            let selection = try journal.unavailableRetentionSelections()
            return .init(id: UUID(), count: selection.values.count, hasMore: selection.hasMore,
                expiresAt: Date().addingTimeInterval(60), scope: self.scope, selections: selection.values)
        }
    }

    public func releaseUnavailableRetention(_ plan: ResourceUnavailableRetentionPlan) async throws -> ResourceUnavailableRetentionResult {
        guard !closed else { throw ResourceStorageError.closed }
        guard plan.scope == scope else { throw AccountStorageError.scopeMismatch }
        return try await operations.run {
            guard plan.expiresAt > Date() else { throw ResourceStorageError.expiredCleanupPlan }
            return try await self.files.releaseUnavailableRetention(plan.selections, expiresAt: plan.expiresAt)
        }
    }

    /// Security-scoped access remains the platform caller's responsibility.
    /// Only opaque asset identity and validated metadata enter the journal.
    public func importLocal(at source: URL, displayName: ResourceDisplayName, contentType: ResourceContentType,
                            purpose: LocalResourceAssetPurpose, imageDimensions: LocalResourceImageDimensions? = nil,
                            durationMilliseconds: Int64? = nil, previews: ResourceClientPreviews? = nil, id: LocalResourceAssetID = .init(),
                            maximumBytes: Int64 = 50 * 1_024 * 1_024, maximumSelections: Int = 64) async throws -> LocalResourceAsset {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run(onCancelledValue: { asset in
            try? await self.files.discardSelection(asset.id)
        }) {
            try await self.files.importOriginal(source: source, id: id, displayName: displayName, contentType: contentType,
                purpose: purpose, imageDimensions: imageDimensions, durationMilliseconds: durationMilliseconds, previews: previews,
                maximumBytes: maximumBytes, maximumSelections: maximumSelections)
        }
    }

    public func borrowLocalSelection(_ id: LocalResourceAssetID) async throws -> ResourceFileLease {
        try await borrowLocalOriginal(for: .selection(id))
    }

    /// Publishes bounded caller-owned bytes directly. No normalization or
    /// provider staging file is created outside the account file owner.
    public func importLocal(data: Data, displayName: ResourceDisplayName, contentType: ResourceContentType,
                            purpose: LocalResourceAssetPurpose, imageDimensions: LocalResourceImageDimensions? = nil,
                            durationMilliseconds: Int64? = nil, previews: ResourceClientPreviews? = nil, id: LocalResourceAssetID = .init(),
                            maximumBytes: Int64 = 50 * 1_024 * 1_024, maximumSelections: Int = 64) async throws -> LocalResourceAsset {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run(onCancelledValue: { asset in
            try? await self.files.discardSelection(asset.id)
        }) {
            try await self.files.importOriginal(data: data, id: id, displayName: displayName, contentType: contentType,
                purpose: purpose, imageDimensions: imageDimensions, durationMilliseconds: durationMilliseconds, previews: previews,
                maximumBytes: maximumBytes, maximumSelections: maximumSelections)
        }
    }

    public func borrowLocalOriginal(for context: LocalResourceReadContext) async throws -> ResourceFileLease {
        guard !closed else { throw ResourceStorageError.closed }
        let lease = try await files.borrowOriginal(for: context)
        guard !closed, !Task.isCancelled else { await lease.release(); throw CancellationError() }
        return lease
    }

    public func localAsset(_ id: LocalResourceAssetID) async throws -> LocalResourceAsset? {
        guard !closed else { throw ResourceStorageError.closed }
        return try await files.localAsset(id)
    }

    public func makeUploadPart(from source: ResourceFileLease, range: ResourceByteRange) async throws -> ResourceTemporaryFile {
        guard !closed else { throw ResourceStorageError.closed }
        return try await operations.run { try await self.files.makeUploadPart(from: source, range: range) }
    }

    public func discardLocalSelection(_ id: LocalResourceAssetID) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        // Idempotent dependency release is also required by cancelled callers.
        // FileStore serializes this synchronous mutation with its own close;
        // it neither publishes new bytes nor grants access after cancellation.
        try await files.discardSelection(id)
    }

    public func selectedLocalAssets(purpose: LocalResourceAssetPurpose) async throws -> [LocalResourceAsset] {
        guard !closed else { throw ResourceStorageError.closed }
        return try await files.selectedAssets(purpose: purpose)
    }

    /// Automatic housekeeping may defer when account work fills admission.
    /// Publication still enforces the durable byte quota independently.
    public func maintainCache(now: Date = Date()) async throws {
        do { try await maintainCache(maximumEntryCount: 256, maximumAge: 7 * 24 * 60 * 60, now: now) }
        catch ResourceOperationScopeError.busy { }
    }

    /// Controlled limits are internal so feature adapters cannot create a
    /// second production cache policy. Tests still use the real file owner.
    func maintainCache(maximumEntryCount: Int, maximumAge: TimeInterval, now: Date = Date()) async throws {
        guard !closed else { throw ResourceStorageError.closed }
        try await operations.run {
            try await self.files.reconcileFiles()
            try Task.checkCancellation()
            try await self.files.maintainCache(maximumEntryCount: maximumEntryCount, maximumAge: maximumAge, now: now)
        }
    }

    /// Page lifetime cancellation reaches HTTP. Account close cancels and
    /// drains both the request and its final database admission.
    public func synchronize(roomID: RoomID, query: RoomResourceQuery,
                            using reader: any RoomResourceDirectoryReading, restart: Bool = true) async throws -> RoomResourcePage? {
        guard !closed else { throw ResourceStorageError.closed }
        guard query.cursor == nil else { throw ResourceStorageError.invalidRecord }
        return try await operations.run {
            try await self.synchronizePage(roomID: roomID, query: query, reader: reader, restart: restart)
        }
    }

    private func synchronizePage(roomID: RoomID, query: RoomResourceQuery,
                                 reader: any RoomResourceDirectoryReading, restart: Bool) async throws -> RoomResourcePage? {
        guard !closed else { throw ResourceStorageError.closed }
        let scan: ResourceDirectoryScan
        if !restart, let existing = try await store.resourceDirectoryScan(roomID: roomID, category: query.category, before: query.before, after: query.after) {
            if existing.hasPage && existing.query.cursor == nil { return nil }
            scan = existing
        } else { scan = try await store.beginResourceDirectoryScan(roomID: roomID, query: query) }
        try Task.checkCancellation()
        guard !closed else { throw ResourceStorageError.closed }
        let page: RoomResourcePage
        do { page = try await reader.query(roomID: roomID, query: scan.query) }
        catch ClientResourceDirectoryError.notVisible {
            try Task.checkCancellation()
            guard !closed else { throw ResourceStorageError.closed }
            try await store.denyResourceDirectory(scan: scan)
            throw ClientResourceDirectoryError.notVisible
        }
        try Task.checkCancellation()
        guard !closed else { throw ResourceStorageError.closed }
        try await store.applyResourceDirectoryPage(page, to: scan)
        return page
    }

    private func start() async {
        let pulses = progress.updates
        progressObservation = Task { [weak self] in
            for await _ in pulses {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { break }
                guard !Task.isCancelled else { break }
                await self?.publishTransferProgress()
            }
        }
        let changes = await store.projectionChanges()
        guard !closed else { return }
        observation = Task { [weak self] in
            await self?.indexProjectionBatch()
            for await change in changes {
                guard !Task.isCancelled else { break }
                guard change.scopes.contains(.resources) else { continue }
                if !change.requiresImmediateRefresh {
                    do { try await Task.sleep(for: .milliseconds(250)) }
                    catch { break }
                }
                await self?.indexProjectionBatch()
                await self?.refreshAll()
            }
        }
    }

    private func indexProjectionBatch() async {
        guard !closed, !Task.isCancelled else { return }
        // Deletes and newly indexed facts emit the next resource invalidation.
        // One batch per pulse keeps page snapshots and close responsive.
        _ = try? await store.indexResourceProjectionBatch()
    }

    private func refreshAll() async {
        guard !closed else { return }
        for id in Array(subscriptions.keys) {
            guard !Task.isCancelled else { return }
            await refresh(id)
        }
        for id in Array(transferSubscriptions.keys) {
            guard !Task.isCancelled else { return }
            await refreshTransfer(id)
        }
        for id in Array(ownerSubscriptions.keys) {
            guard !Task.isCancelled else { return }
            await refreshOwner(id)
        }
    }

    private func refresh(_ id: UUID) async {
        guard !closed, var subscription = subscriptions[id] else { return }
        subscription.readGeneration &+= 1
        subscriptions[id] = subscription
        let query = subscription.query
        let snapshot: ResourceDirectorySnapshot
        do {
            snapshot = .available(try await store.resourceDirectory(roomID: query.roomID, kind: query.kind, category: query.category,
                search: query.search, retainedOnly: query.retainedOnly, before: query.before, limit: query.limit))
        } catch {
            let previous: ResourceDirectoryPage?
            switch subscription.previous {
            case .available(let page), .unavailable(let page?): previous = page
            default: previous = nil
            }
            snapshot = .unavailable(previous: previous)
        }
        guard !closed, var current = subscriptions[id], current.readGeneration == subscription.readGeneration,
              current.previous != snapshot else { return }
        current.previous = snapshot; subscriptions[id] = current
        current.continuation.yield(snapshot)
    }

    private func remove(_ id: UUID) { subscriptions.removeValue(forKey: id) }

    private func refreshTransfer(_ id: UUID) async {
        guard !closed, var subscription = transferSubscriptions[id] else { return }
        subscription.readGeneration &+= 1
        transferSubscriptions[id] = subscription
        let snapshot: ResourceTransferSnapshot
        do { snapshot = .available(try await store.managedResourceTransfers(subscription.query)) }
        catch { snapshot = .unavailable }
        guard !closed, var latest = transferSubscriptions[id], latest.readGeneration == subscription.readGeneration else { return }
        if latest.base != snapshot { nativeSampleGeneration &+= 1; nativeSamples.removeAll() }
        latest.base = snapshot
        // The first local page must never wait for an OS session query. Native
        // counters join the same snapshot on the coalesced observation loop.
        let merged = snapshot.applyingTransferProgress(progress.snapshot()).applyingTransferWaiting(progress.waitingSnapshot())
        let changed = latest.previous != merged
        latest.previous = merged; transferSubscriptions[id] = latest
        if changed { latest.continuation.yield(merged) }
    }
    private func publishTransferProgress() async {
        guard !closed, observesProgress else { return }
        let values = transferProgressValues()
        if !uploadObservers.isEmpty {
            let attempts = Self.uploadAttempts(in: values)
            for observer in uploadObservers.values { observer.yield(attempts) }
        }
        for id in Array(transferSubscriptions.keys) {
            guard var current = transferSubscriptions[id], let base = current.base else { continue }
            let merged = base.applyingTransferProgress(values).applyingTransferWaiting(progress.waitingSnapshot())
            guard current.previous != merged else { continue }
            current.previous = merged; transferSubscriptions[id] = current
            current.continuation.yield(merged)
        }
    }
    private func transferProgressValues() -> [ManagedResourceTransferID: ResourceTransferAttemptProgress] {
        var values = progress.snapshot()
        for (id, sample) in nativeSamples {
            // Two physical owners for the same canonical job are ambiguous;
            // do not invent progress by choosing or summing their byte counts.
            if values[id] != nil { values[id] = nil } else { values[id] = sample }
        }
        return values
    }
    private func startNativeProgressPolling() {
        guard nativeProgressPolling == nil else { return }
        let hub = progress
        nativeProgressPolling = Task {
            defer {
                nativeProgressPolling = nil
                if !closed, observesProgress { startNativeProgressPolling() }
            }
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(250))
                    let generation = nativeSampleGeneration
                    async let uploadValues = uploads?.nativeTransferProgress() ?? [:]
                    async let downloadValues = backgroundDownloads?.transferProgress() ?? [:]
                    let values = await (uploadValues, downloadValues)
                    guard !Task.isCancelled, !closed, observesProgress else { return }
                    // A query begun before a journal transition may describe
                    // the previous OS attempt. Never overlay it on the new one.
                    guard nativeSampleGeneration == generation else { continue }
                    nativeSamples = values.0.merging(values.1, uniquingKeysWith: { first, _ in first })
                    hub.requestRefresh()
                }
            } catch { }
        }
    }
    private func removeTransferSubscription(_ id: UUID) {
        transferSubscriptions.removeValue(forKey: id)
        stopUnusedPolling()
    }
    private func removeUploadObserver(_ id: UUID) {
        uploadObservers.removeValue(forKey: id)
        stopUnusedPolling()
    }
    private func stopUnusedPolling() {
        if !observesProgress { nativeProgressPolling?.cancel(); nativeSamples.removeAll(); nativeSampleGeneration &+= 1 }
    }
    private func refreshOwner(_ id: UUID) async {
        guard !closed, var subscription = ownerSubscriptions[id] else { return }
        subscription.readGeneration &+= 1; ownerSubscriptions[id] = subscription
        let snapshot: ResourceBusinessOwnerSnapshot
        do { snapshot = .available(try await store.resourceBusinessOwners(subscription.query)) }
        catch { snapshot = .unavailable }
        guard !closed, var current = ownerSubscriptions[id], current.readGeneration == subscription.readGeneration, current.previous != snapshot else { return }
        current.previous = snapshot; ownerSubscriptions[id] = current
        current.continuation.yield(snapshot)
    }
    private func removeOwnerSubscription(_ id: UUID) { ownerSubscriptions[id] = nil }
}
