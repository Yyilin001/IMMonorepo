import Foundation
import IMCore

public protocol ResourceUploadControlling: Sendable {
    func create(_ request: ResourceUploadRequest) async throws -> ResourceUploadSession
    func status(_ locator: ResourceUploadLocator) async throws -> ResourceUploadSession
    func target(_ session: ResourceUploadSession) async throws -> ResourceTransferPlan?
    func finalize(_ session: ResourceUploadSession) async throws -> ResourceUploadSession
    func cancel(_ session: ResourceUploadSession) async throws -> ResourceUploadSession
}

public protocol BackgroundResourceUploadControlling: ResourceUploadControlling {
    func backgroundTarget(_ session: ResourceUploadSession) async throws -> ResourceTransferPlan?
}

public protocol ResourcePlanExecuting: Sendable {
    func upload(fileURL: URL, plan: ResourceTransferPlan) async throws
}

/// Account-owned foreground engine. The journal is the only recovery source;
/// short-lived targets are always obtained anew and never encoded into a row.
public actor ResourceTransferEngine {
    private let store: GRDBLocalSyncStore
    private let control: any ResourceUploadControlling
    private let executor: any ResourcePlanExecuting
    private let resources: ResourceCenter
    private let capabilities: ResourceCapabilitiesCache?
    private var background: BackgroundTransferCoordinator?
    func requireAttachment(resources: ResourceCenter, store: GRDBLocalSyncStore) throws {
        guard !closed else { throw ResourceStorageError.closed }
        guard self.resources === resources, self.store === store else { throw AccountStorageError.scopeMismatch }
    }

    /// The domain transaction already withdrew the parent intents. This only
    /// signals and drains owned I/O, without resetting cancellation's budget.
    func drainRequestedCancellation(id: UUID) async throws {
        guard !closed else { throw CancellationError() }
        try await operations.run {
            guard try await self.store.resourceTransfer(id: id)?.cancellationRequested == true else { return }
            if let flight = await self.flights[id] { flight.cancel(); _ = await flight.result }
            try await self.background?.cancel(jobID: id)
        }
    }
    /// User pause stops the local attempt, without aborting the remote upload.
    /// The durable control excludes new claims until explicit continuation.
    func drainRequestedPause(id: UUID) async throws {
        guard !closed else { throw CancellationError() }
        try await operations.run {
            guard try await self.store.resourceTransfer(id: id)?.control == .pause else { return }
            if let flight = await self.flights[id] { flight.cancel(); _ = await flight.result }
            try await self.background?.cancel(jobID: id)
        }
    }
    public func attachBackground(_ coordinator: BackgroundTransferCoordinator) async throws {
        try await coordinator.initialize()
        guard !closed, background == nil else { throw BackgroundTransferError.closed }
        background = coordinator
    }
    func nativeTransferProgress() async -> [ManagedResourceTransferID: ResourceTransferAttemptProgress] {
        guard !closed else { return [:] }
        return await background?.transferProgress() ?? [:]
    }
    private var closed = false
    private var ownerID = UUID()
    private var recovered = false
    private var recoveryRunning = false
    private var previewTask: Task<Void, Never>?
    private var recoveryFailure: (any Error)?
    private var recoveryWake: AsyncStream<Void>.Continuation?
    private let now: @Sendable () -> Date
    private let randomUnit: @Sendable () -> Double
    private let operations = ResourceOperationScope()
    private var flights: [UUID: SharedOperation<ResourceTransferJob>] = [:]

    public init(store: GRDBLocalSyncStore, control: any ResourceUploadControlling, executor: any ResourcePlanExecuting, resources: ResourceCenter, capabilities: ResourceCapabilitiesCache? = nil, now: @escaping @Sendable () -> Date = Date.init, randomUnit: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        self.store = store; self.control = control; self.executor = executor; self.resources = resources
        self.capabilities = capabilities
        self.now = now; self.randomUnit = randomUnit
    }

    public func prepare(id: UUID, request: ResourceUploadRequest, localAssetID: LocalResourceAssetID) async throws -> ResourceTransferJob {
        guard !closed else { throw CancellationError() }
        return try await operations.run { try await self.performPrepare(id: id, request: request, localAssetID: localAssetID) }
    }

    private func performPrepare(id: UUID, request: ResourceUploadRequest, localAssetID: LocalResourceAssetID) async throws -> ResourceTransferJob {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        // A persisted operation may already exist at an older backend after a lost
        // response. Its recovery must not be re-admitted against the new default.
        if try await store.resourceTransfer(id: id) == nil {
            try await capabilities?.validateNewUpload(request)
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        return try await store.prepareResourceTransfer(id: id, request: request, localAssetID: localAssetID)
    }

    public func prepareSend(_ intent: SendIntent, resources: [ResourcePreparedUpload]) async throws {
        guard !closed else { throw CancellationError() }
        try await operations.runDurableWrite {
            for resource in resources {
                try Task.checkCancellation()
                if try await self.store.resourceTransfer(id: resource.id) == nil {
                    try await self.capabilities?.validateNewUpload(resource.request)
                }
            }
            try Task.checkCancellation()
            try await self.store.freezeSendIntent(intent, resources: resources)
        }
    }

    public func refreshCapabilitiesIfNeeded() async throws {
        guard !closed else { throw CancellationError() }
        return try await operations.run { try await self.performRefreshCapabilities() }
    }

    private func performRefreshCapabilities() async throws {
        guard !closed else { throw CancellationError() }
        try await capabilities?.refreshIfNeeded()
    }

    public func resume(id: UUID) async throws -> ResourceTransferJob {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        return try await flight(id: id).value
    }

    private func flight(id: UUID) throws -> SharedOperation<ResourceTransferJob> {
        if let flight = flights[id] { return flight }
        guard flights.count < 2 else { throw ClientMediaTransferError.serverStatus(429) }
        // The account owns the work; a disappearing page only cancels its waiter.
        let flight = SharedOperation {
            try await self.resources.observingTransfer(.upload(id)) { try await self.performFlight(id: id) }
        }
        flights[id] = flight
        return flight
    }

    public func cancel(id: UUID) async throws {
        guard !closed else { throw CancellationError() }
        return try await operations.run { try await self.performCancel(id: id) }
    }

    private func performCancel(id: UUID) async throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        guard try await store.requestResourceCancellation(id: id) != nil else { return }
        if let flight = flights[id] { flight.cancel(); _ = await flight.result }
        try await background?.cancel(jobID: id)
    }

    public func releaseFinishedSources(id: UUID) async throws {
        guard !closed else { throw CancellationError() }
        return try await operations.run { try await self.performReleaseFinishedSources(id: id) }
    }

    private func performReleaseFinishedSources(id: UUID) async throws {
        guard !closed else { return }
        try await store.releaseResourceSource(id: id)
    }

    public func releaseFinishedSources() async throws {
        guard !closed else { throw CancellationError() }
        return try await operations.run { try await self.performReleaseFinishedSources() }
    }

    private func performReleaseFinishedSources() async throws {
        guard !closed else { throw CancellationError() }
        for id in try await store.releasableResourceJobs() {
            try Task.checkCancellation()
            try await performReleaseFinishedSources(id: id)
        }
    }

    public func close() async {
        closed = true
        previewTask?.cancel()
        await previewTask?.value
        recoveryWake?.finish()
        async let drainOperations: Void = operations.close()
        await capabilities?.close()
        let running = Array(flights.values)
        for flight in running { flight.cancel() }
        for flight in running { _ = await flight.result }
        flights.removeAll()
        await drainOperations
        await background?.close()
    }

    /// Account activity: durable due dates and database updates drive one short
    /// step per job. No request or provider target survives a step boundary.
    public func runRecovery() async throws {
        guard !closed else { throw CancellationError() }
        guard !recoveryRunning else { throw ResourceOperationScopeError.busy }
        recoveryRunning = true; recoveryFailure = nil
        let wakes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        recoveryWake = wakes.continuation
        defer { recoveryRunning = false; recoveryWake = nil; wakes.continuation.finish() }
        do {
            // A stopped activity drained its actual work. A fresh generation
            // can now reclaim a claim whose previous release failed in SQLite.
            if flights.isEmpty { ownerID = UUID(); recovered = false }
            try await recoverOnceIfNeeded()
            let schedule = CommandRetrySchedule(nextAttemptAt: { try await self.nextRecoveryAttempt() }, updates: store.resourceWorkSchedule().updates)
                .waking(on: wakes.stream)
            try await CommandRetryScheduler(schedule: schedule, flush: { try await self.startDueSteps() }).run()
            try Task.checkCancellation()
        } catch {
            // A scheduler waiter cancels independently of its shared step.
            // The account activity must explicitly cancel and drain that I/O.
            previewTask?.cancel()
            await previewTask?.value
            let running = Array(flights.values)
            for flight in running { flight.cancel() }
            for flight in running { _ = await flight.result }
            throw error
        }
    }

    private func nextRecoveryAttempt() async throws -> Date? {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        if let recoveryFailure { throw recoveryFailure }
        let nextPreview = previewTask == nil && control is any ResourcePreviewUploading ? try await store.nextPreviewAttempt() : nil
        guard flights.count < 2 else { return nextPreview }
        let due = try await store.nextResourceAttempt(excluding: Set(flights.keys))
        if let recoveryFailure { throw recoveryFailure }
        return [flights.count < 2 ? due : nil, nextPreview].compactMap { $0 }.min()
    }

    private func startDueSteps() async throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        if let recoveryFailure { throw recoveryFailure }
        if previewTask == nil, let client = control as? any ResourcePreviewUploading,
           let work = try await store.claimPreview(now: now()), !closed {
            previewTask = Task { await self.publishPreview(work, using: client) }
        }
        let due = try await store.dueResourceTransfers(now: now(), excluding: Set(flights.keys))
        for id in due {
            guard flights.count < 2 else { break }
            if flights[id] == nil { _ = try flight(id: id) }
        }
    }

    private func publishPreview(_ work: ResourcePreviewWork, using client: any ResourcePreviewUploading) async {
        defer { previewTask = nil; recoveryWake?.yield(()) }
        let job = work.job
        var completed = false
        var retryAt = now().addingTimeInterval(30)
        do {
            guard let previews = job.request.clientPreviews, let manifest = job.request.previewManifest,
                  let session = job.session, session.state == .completed, case .messageAttachment = job.request.usage
            else { throw ResourceJournalError.invalidRecord }
            try Task.checkCancellation()
            try await NetworkWorkScope.$context.withValue(.init(service: "resources", priority: .background)) {
                try await client.uploadPreview(work.slot, previews: previews, manifest: manifest, session: session)
            }
            completed = true
        } catch let error as HTTPFailure {
            retryAt = max(retryAt, error.retryAfter ?? retryAt)
        } catch is CancellationError { return }
        catch { /* Retry within the independent five-attempt budget. */ }
        do { try await store.finishPreview(work, completed: completed, retryAt: retryAt) }
        catch { recoveryFailure = error }
    }

    private func performFlight(id: UUID) async throws -> ResourceTransferJob {
        let owner = ownerID
        defer { flights.removeValue(forKey: id); recoveryWake?.yield(()) }
        do { return try await perform(id: id) }
        catch {
            let original = error
            do {
                if try await store.resourceExecutionIsOwned(id, owner: owner), recoveryRunning, !closed { recoveryFailure = original }
            } catch { if recoveryRunning, !closed { recoveryFailure = error } }
            throw original
        }
    }

    private func recoverOnceIfNeeded() async throws {
        guard !recovered else { return }
        try await store.recoverResourceExecutions(owner: ownerID)
        recovered = true
    }

    private func perform(id: UUID) async throws -> ResourceTransferJob {
        try await recoverOnceIfNeeded()
        guard let job = try await store.claimResourceStep(id: id, owner: ownerID, now: now()) else { return try await requireJob(id) }
        do {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            let seconds = max(0, (job.roundDeadline ?? now()).timeIntervalSince(now()))
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            try await HTTPRequestDeadline.$current.withValue(deadline) {
                try await NetworkWorkScope.$context.withValue(.init(service: "resources", priority: job.lastError == nil ? .interactive : .recovery, isRetry: job.lastError != nil && job.actionAttempts > 1)) {
                    try await self.executeAction(job)
                }
            }
            return try await requireJob(id)
        } catch {
            if error is CancellationError || Task.isCancelled || closed {
                try await store.failResourceStep(id: id, owner: ownerID, code: "cancelled", retryAt: nil, cancellation: true)
                throw CancellationError()
            }
            let http = error as? HTTPFailure
            let retryable: Bool
            if let http {
                switch http.kind {
                case .transport, .deadlineExceeded: retryable = true
                case .httpStatus:
                    // Object-provider denial may mean an expired signature. The
                    // persisted status action rechecks authority before a new plan;
                    // control-plane 403 remains terminal for this recovery round.
                    let providerSignatureDenied = (job.nextAction == .upload || job.nextAction == .create)
                        && http.service == "mediaProvider" && [401,403].contains(http.statusCode ?? 0)
                    retryable = providerSignatureDenied || http.statusCode == 401 || http.statusCode == 408 || http.statusCode == 429 || (http.statusCode ?? 0) >= 500
                default: retryable = false
                }
            } else { retryable = error is URLError || (error as? ClientMediaTransferError) == .authorizationUnavailable || (error as? ClientMediaTransferError) == .targetExpired }
            let policy = NetworkWorkPolicy.commandRecovery
            let next = retryable ? policy.nextAttempt(now: now(), startedAt: (job.roundDeadline ?? now()).addingTimeInterval(-policy.totalBudget), attemptsCompleted: job.actionAttempts, randomUnit: randomUnit(), serverRetryNotBefore: http?.retryAfter) : nil
            try await store.failResourceStep(id: id, owner: ownerID, code: retryable ? "transport" : "needsAttention", retryAt: next, serverRetryNotBefore: http?.retryAfter)
            throw error
        }
    }

    private func executeAction(_ job: ResourceTransferJob) async throws {
        let id = job.id
        switch job.nextAction {
        case .awaitingBackground:
            throw BackgroundTransferError.mappingConflict
        case .create:
            let request: ResourceUploadRequest
            if case .messageAttachment = job.request.usage, control is any ResourcePreviewUploading {
                request = try job.request.uploadDeclaration()
            } else { request = job.request }
            let session = try await control.create(request)
            try await save(session, id: id)
            try await finish(session: session, job: job)
        case .status:
            guard let saved = job.session else { throw ResourceJournalError.invalidRecord }
            let session = try await control.status(saved.locator)
            try await save(session, id: id)
            try await finish(session: session, job: job)
        case .upload:
            let lease = try await resources.borrowLocalOriginal(for: .upload(job.id))
            do { try await upload(job, lease: lease); await lease.release() }
            catch { await lease.release(); throw error }
        case .finalize:
            guard let session = job.session else { throw ResourceJournalError.invalidRecord }
            let result = try await control.finalize(session)
            try await save(result, id: id)
            try await finish(session: result, job: job)
        case .cancel:
            let session: ResourceUploadSession
            if let saved = job.session {
                session = try await control.status(saved.locator)
            } else {
                // This claim counts as one attempt. Only an earlier claimed
                // create can leave the original operation's outcome unknown.
                guard job.totalAttempts > 1 else { throw ResourceJournalError.invalidRecord }
                session = try await control.create(job.request.uploadDeclaration())
            }
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            let terminal = [.completed, .cancelled, .failed, .expired].contains(session.state)
            let result = terminal ? session : try await control.cancel(session)
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            try await store.confirmResourceCancellation(id: id, session: result)
            try await store.finishResourceStep(id: id, owner: ownerID, next: .cancel, retryAt: now())
        }
    }

    private func upload(_ job: ResourceTransferJob, lease: ResourceFileLease) async throws {
        let id = job.id, file = lease.fileURL
        if let session = job.session, let controller = control as? any MultipartPlanning, let capabilities {
            try await capabilities.refreshIfNeeded()
            if let layout = await capabilities.multipartLayout(for: job.request),
               NetworkWorkScope.context?.priority == .interactive {
                try await uploadBatch(job: job, session: session, lease: lease, controller: controller,
                                      width: layout.width, limit: layout.limit)
                return
            }
        }
        guard let session = job.session else { throw ResourceJournalError.invalidRecord }
        let target: ResourceTransferPlan?
        if background != nil, case .messageAttachment = job.request.usage,
           let controller = control as? any BackgroundResourceUploadControlling {
            try await capabilities?.refreshIfNeeded()
            if await capabilities?.allowsBackground() == true { target = try await controller.backgroundTarget(session) }
            else { target = try await control.target(session) }
        } else { target = try await control.target(session) }
        guard let plan = target else {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            guard job.request.clientModes.contains(.httpPartPut) else { throw ClientMediaTransferError.invalidTarget }
            var confirmedBytes: Int64 = 0
            for part in session.confirmedParts {
                guard part.byteCount <= job.request.byteCount - confirmedBytes else { throw ClientMediaTransferError.invalidTarget }
                confirmedBytes += part.byteCount
            }
            guard confirmedBytes == job.request.byteCount else { throw ClientMediaTransferError.invalidTarget }
            try await store.finishResourceStep(id: id, owner: ownerID, next: .finalize, retryAt: now())
            return
        }
        try Task.checkCancellation()
        try validateUploadPlan(plan, for: job.request)
        if plan.backgroundAuthorization != nil {
            guard let background else { throw BackgroundTransferError.unsupported }
            try await background.enqueue(job: job, resourceOwner: ownerID, plan: plan, source: lease)
            return
        }
        do {
            if plan.mode == .httpPartPut {
                try await uploadPart(id: id, lease: lease, plan: plan, generation: session.generation)
            } else { try await uploadAttempt(id: id, file: file, plan: plan) }
        } catch let failure as HTTPFailure {
            // An immutable single-object upload may already exist after a
            // lost success response. Only the control plane can verify its
            // size and digest; a conflict itself is never proof of success.
            guard plan.mode == .httpPut, failure.kind == .httpStatus,
                  failure.service == "mediaProvider", failure.statusCode == 409 else { throw failure }
        }
        try Task.checkCancellation()
        try await store.finishResourceStep(id: id, owner: ownerID, next: plan.mode == .httpPartPut ? .status : .finalize, retryAt: now())
    }

    private func uploadBatch(job: ResourceTransferJob, session: ResourceUploadSession, lease: ResourceFileLease,
                             controller: any MultipartPlanning, width: Int64, limit: Int) async throws {
        let total = job.request.byteCount
        let count = Int((total - 1) / width + 1)
        let confirmed = Set(session.confirmedParts.map(\.number))
        guard session.confirmedParts.allSatisfy({
            $0.number <= count && $0.byteCount == min(width, total - Int64($0.number - 1) * width)
        }) else { throw ClientMediaTransferError.invalidTarget }
        let numbers = Array((1...count).filter { !confirmed.contains($0) }.prefix(limit))
        if numbers.isEmpty {
            try await store.finishResourceStep(id: job.id, owner: ownerID, next: .finalize, retryAt: now())
            return
        }
        let plans = try await controller.multipartTargets(session, numbers: numbers)
        // Validate the entire batch before reading any source bytes.
        for plan in plans {
            try validateUploadPlan(plan, for: job.request)
            guard let number = plan.partNumber, numbers.contains(number), let range = plan.byteRange,
                  range.lowerBound == Int64(number - 1) * width,
                  range.upperBound == min(Int64(number) * width, total) - 1
            else { throw ClientMediaTransferError.invalidTarget }
        }
        var previous: (bytes: Int64, seconds: TimeInterval)?
        for plan in plans {
            try Task.checkCancellation()
            guard !closed, let current = try await store.resourceTransfer(id: job.id),
                  current.control == .run, !current.cancellationRequested else { throw CancellationError() }
            // A short remaining grant is renewed by a new authoritative status
            // round. Never reuse an expired signed URL after suspension.
            let started = now()
            guard ResourceByteBudget.canStartNextPart(bytes: plan.expectedByteCount,
                remaining: plan.expiresAt.timeIntervalSince(started), previous: previous)
            else { break }
            try await uploadPart(id: job.id, lease: lease, plan: plan, generation: session.generation)
            previous = (plan.expectedByteCount, now().timeIntervalSince(started))
        }
        try await store.finishResourceStep(id: job.id, owner: ownerID, next: .status, retryAt: now())
    }

    private func uploadPart(id: UUID, lease: ResourceFileLease, plan: ResourceTransferPlan, generation: Int64) async throws {
        guard let range = plan.byteRange, let number = plan.partNumber else { throw ClientMediaTransferError.invalidTarget }
        let part = try await resources.makeUploadPart(from: lease, range: range)
        do {
            if let checksum = plan.checksum,
               try ResourceFileDigest.sha256(fileURL: part.fileURL, expectedByteCount: plan.expectedByteCount) != checksum.value {
                throw ClientMediaTransferError.checksumMismatch
            }
            try await uploadAttempt(id: id, file: part.fileURL, plan: plan)
            try Task.checkCancellation()
            try await store.recordUploadedPart(id: id, owner: ownerID, generation: generation,
                                               number: number, bytes: plan.expectedByteCount)
            try await part.release()
        } catch { try? await part.release(); throw error }
    }

    private func validateUploadPlan(_ plan: ResourceTransferPlan, for request: ResourceUploadRequest) throws {
        guard request.clientModes.contains(plan.mode) else { throw ClientMediaTransferError.invalidTarget }
        guard plan.expiresAt > now() else { throw ClientMediaTransferError.targetExpired }
        switch plan.mode {
        case .httpPut:
            guard plan.expectedByteCount == request.byteCount, plan.checksum.map({ $0 == request.checksum }) ?? true else {
                throw ClientMediaTransferError.invalidTarget
            }
        case .httpPartPut:
            guard let range = plan.byteRange, range.upperBound < request.byteCount else { throw ClientMediaTransferError.invalidTarget }
        default: throw ClientMediaTransferError.invalidTarget
        }
    }
    private func uploadAttempt(id: UUID, file: URL, plan: ResourceTransferPlan) async throws {
        let reporter = try await resources.beginUploadProgress(job: id, expectedBytes: plan.expectedByteCount, partNumber: plan.partNumber)
        // The executor returns only after the actual URLSession task drains.
        // The attempt is ephemeral and never becomes recovery authority.
        defer { reporter.end() }
        try await ResourceTransferProgressScope.$reporter.withValue(reporter) {
            try await executor.upload(fileURL: file, plan: plan)
        }
    }

    private func finish(session: ResourceUploadSession, job: ResourceTransferJob) async throws {
        let processing = session.resourceState != .ready && (session.state == .finalizing || session.state == .completed)
        if processing && (job.pollAttempts >= 60 || session.expiresAt <= now()) {
            try await store.failResourceStep(id: job.id, owner: ownerID, code: "processingBudgetExhausted", retryAt: nil)
            return
        }
        let next: ResourceTransferJob.Action = session.state == .created || session.state == .uploading ? .upload : .status
        let delay = processing ? NetworkWorkPolicy.resourceProcessingPollDelay(attempt: job.pollAttempts, serverDelay: session.retryNotBefore?.timeIntervalSince(now())) : max(0, session.retryNotBefore?.timeIntervalSince(now()) ?? 0)
        try await store.finishResourceStep(id: job.id, owner: ownerID, next: next, retryAt: now().addingTimeInterval(delay), processingPoll: processing, preserveBudget: !processing && job.lastError != nil && next == .upload)
    }

    private func save(_ session: ResourceUploadSession, id: UUID) async throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        try await store.saveResourceSession(session, for: id)
    }
    private func requireJob(_ id: UUID) async throws -> ResourceTransferJob {
        guard let result = try await store.resourceTransfer(id: id) else { throw ResourceJournalError.invalidRecord }
        return result
    }
}
