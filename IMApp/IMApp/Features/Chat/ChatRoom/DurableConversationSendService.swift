import Foundation
import IMClientKit
import IMCore

protocol DurableConversationSending: Sendable {
    var recoveryError: String? { get async }
    func upload(_ attachment: StagedConversationAttachment, usage: ResourceUsage) async throws -> MediaReference
    func copyAttachments(sources: [ResourceImportSource], to room: RoomID) async throws
    func pending(in roomID: RoomID) async throws -> [DurableConversationSendService.Pending]
    func pendingPageUpdates(in roomID:RoomID,page:Int) -> AsyncThrowingStream<DurableConversationSendService.PendingPage,any Error>
    func uploadProgressUpdates() async throws -> AsyncStream<[UUID: ResourceTransferAttemptProgress]>
    func retry(intentID: UUID) async throws
    func cancel(intentID: UUID) async throws
    func runRecovery() async throws
    func close() async
    func freezeSend(text: String, mentions: [MentionTarget], replyTo: MessageReplyReference?, roomID: RoomID, attachments: [StagedConversationAttachment]) async throws
}

extension DurableConversationSending {
    var recoveryError: String? { get async { nil } }
    func uploadProgressUpdates() async throws -> AsyncStream<[UUID: ResourceTransferAttemptProgress]> {
        AsyncStream { $0.finish() }
    }
}

/// Account lifetime owner; recovery survives page closure and reads only frozen
/// intents. Signed targets and UI drafts never become recovery inputs.
actor DurableConversationSendService: DurableConversationSending {
    private let store: GRDBLocalSyncStore
    private let engine: ResourceTransferEngine
    private let resources: ResourceCenter
    private let resourceBusiness: ResourceService?
    private let messages: MessageService?
    private let messageOperations: MessageSendOperationService
    private let imports: any ResourceImportControlling
    private let groupAvatars: GroupAvatarIntentEngine
    private let groupAvatarManager: GroupAvatarManagementService?
    private var closed = false
    private var recoveryRunning = false
    private(set) var recoveryError: String?
    private let operations = ResourceOperationScope()
    private var importOwner = UUID()

    init(store: GRDBLocalSyncStore, engine: ResourceTransferEngine, resources: ResourceCenter, messageOperations: MessageSendOperationService, messages: MessageService? = nil, resourceBusiness: ResourceService? = nil,
         imports: any ResourceImportControlling, groupAvatars: GroupAvatarIntentEngine,
         groupAvatarManager: GroupAvatarManagementService? = nil) {
        self.resourceBusiness = resourceBusiness
        self.messages = messages
        self.store = store; self.engine = engine; self.resources = resources; self.messageOperations = messageOperations; self.imports = imports
        self.groupAvatars = groupAvatars
        self.groupAvatarManager = groupAvatarManager
    }

    func prepare(_ attachment: StagedConversationAttachment, usage: ResourceUsage) async throws -> UUID {
        try requireOpen()
        return try await operations.run { try await self.performPrepare(attachment, usage: usage) }
    }

    private func performPrepare(_ attachment: StagedConversationAttachment, usage: ResourceUsage) async throws -> UUID {
        try requireOpen()
        if let resourceBusiness { return try await resourceBusiness.prepareUpload(id: attachment.id, localAssetID: attachment.localAssetID, usage: usage) }
        if let existing = try await store.resourceTransfer(id: attachment.id) {
            guard existing.request.usage == usage, existing.localAssetID == attachment.localAssetID else { throw ResourceJournalError.conflict }
            return existing.id
        }
        try requireOpen()
        guard let asset = try await self.resources.localAsset(attachment.localAssetID), asset.availability == .local else { throw ResourceStorageError.unavailable }
        let request = try ResourceUploadRequest(
            operationID: .init(attachment.id.uuidString),
            mediaID: .init(attachment.id.uuidString),
            usage: usage,
            contentType: asset.contentType.value,
            byteCount: asset.byteCount,
            checksum: asset.checksum,
            clientModes: [.httpPartPut, .httpPut],
            displayName: asset.displayName,
            clientImageDimensions: asset.imageDimensions,
            clientDurationMilliseconds: asset.durationMilliseconds,
            clientPreviews: asset.previews
        )
        _ = try await engine.prepare(id: attachment.id, request: request, localAssetID: attachment.localAssetID)
        return attachment.id
    }

    func upload(_ attachment: StagedConversationAttachment, usage: ResourceUsage) async throws -> MediaReference {
        try requireOpen()
        return try await operations.run { try await self.performUpload(attachment, usage: usage) }
    }

    private func performUpload(_ attachment: StagedConversationAttachment, usage: ResourceUsage) async throws -> MediaReference {
        try requireOpen()
        let id = try await performPrepare(attachment, usage: usage)
        // Persistence is the handoff. The account activity advances work;
        // this page owns only a bounded database observation.
        for try await value in store.resourceTransferUpdates(id: id) {
            try Task.checkCancellation()
            guard !closed, let job = value else { throw CancellationError() }
            if job.stage == .ready { return .init(mediaID: job.request.mediaID) }
            if job.needsAttention { throw ClientMediaTransferError.scanPending }
            if [.rejected,.cancelled,.expired].contains(job.stage) { throw ClientMediaTransferError.mediaRejected }
        }
        throw CancellationError()
    }

    func freezeSend(text: String, mentions: [MentionTarget], replyTo: MessageReplyReference?, roomID: RoomID, attachments: [StagedConversationAttachment]) async throws {
        try requireOpen()
        return try await operations.runDurableWrite { try await self.performFreezeSend(text: text, mentions: mentions, replyTo: replyTo, roomID: roomID, attachments: attachments) }
    }

    private func performFreezeSend(text: String, mentions: [MentionTarget], replyTo: MessageReplyReference?, roomID: RoomID, attachments: [StagedConversationAttachment]) async throws {
        try requireOpen()
        if let resourceBusiness, let messages {
            let intent = try SendIntent(id: UUID(), roomID: roomID, clientMessageID: .init(uuid: UUID()), text: text,
                mentions: mentions, replyTo: replyTo, attachmentJobIDs: attachments.map(\.id))
            try await resourceBusiness.send(intent, assets: attachments.map(\.localAssetID), messages: messages)
            return
        }
        var resources: [ResourcePreparedUpload] = []
        for attachment in attachments {
            try Task.checkCancellation()
            guard let asset = try await self.resources.localAsset(attachment.localAssetID), asset.availability == .local else { throw ResourceStorageError.unavailable }
            let request = try ResourceUploadRequest(operationID: .init(attachment.id.uuidString), mediaID: .init(attachment.id.uuidString), usage: .messageAttachment(roomID), contentType: asset.contentType.value, byteCount: asset.byteCount, checksum: asset.checksum, clientModes: [.httpPartPut, .httpPut], displayName: asset.displayName,
                clientImageDimensions: asset.imageDimensions, clientDurationMilliseconds: asset.durationMilliseconds,
                clientPreviews: asset.previews)
            resources.append(try .init(id: attachment.id, request: request, localAssetID: attachment.localAssetID))
        }
        let intent = try SendIntent(id: UUID(), roomID: roomID, clientMessageID: .init(UUID().uuidString), text: text, mentions: mentions, replyTo: replyTo, attachmentJobIDs: resources.map(\.id))
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        // All uploads and their consumer become recoverable in one transaction.
        if let messages { try await messages.sendPreparedAttachments(intent, resources: resources, using: engine) }
        else { try await engine.prepareSend(intent, resources: resources) }
    }

    func copyAttachments(sources: [ResourceImportSource], to room: RoomID) async throws {
        try requireOpen()
        return try await operations.runDurableWrite { try await self.performCopyAttachments(sources: sources, to: room) }
    }

    private func performCopyAttachments(sources: [ResourceImportSource], to room: RoomID) async throws {
        try requireOpen()
        guard !sources.isEmpty, sources.count <= MessageCommandLimits.maxMediaAttachments else { throw ResourceJournalError.invalidRecord }
        var jobs: [UUID] = []
        var prepared: [UUID: ResourceImportRequest] = [:]
        for source in sources {
            try Task.checkCancellation()
            let id = UUID()
            let request = try ResourceImportRequest(operationID: .init(id.uuidString), source: source, targetUsage: .messageAttachment(room), targetMediaID: .init(UUID().uuidString))
            try requireOpen()
            prepared[id] = request
            jobs.append(id)
        }
        let intent = try SendIntent(id: UUID(), roomID: room, clientMessageID: .init(UUID().uuidString), text: "", attachmentJobIDs: jobs)
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        try await store.freezeSendIntent(intent, imports: prepared)
    }
    private func advanceImport(_ job: ResourceImportJob) async throws -> Bool {
        try await resources.observingTransfer(.serverImport(job.id)) { try await self.performAdvanceImport(job) }
    }
    private func performAdvanceImport(_ job: ResourceImportJob) async throws -> Bool {
        try requireOpen()
        guard !job.cancellationRequested, job.control == .run else { return false }
        let status: ResourceImportStatus
        let due = try await store.resourceImportDeadline(job.id) ?? Date()
        let deadline = ContinuousClock.now.advanced(by: .seconds(max(0,due.timeIntervalSinceNow)))
        status = try await NetworkWorkScope.$context.withValue(.init(service: "resources", priority: .recovery, isRetry: job.attempts>1)) {
            try await HTTPRequestDeadline.$current.withValue(deadline) {
                if let saved = job.status { return try await self.imports.status(saved.locator) }
                if job.attempts > 1 {
                    // A previous create may have succeeded before its response
                    // was persisted. Reconcile using the same operation first.
                    let locator = try await self.store.resourceImportLocator(id: job.id)
                    do { return try await self.imports.status(locator) }
                    catch let failure as HTTPFailure where failure.statusCode == 404 {
                        try self.requireOpen()
                    }
                }
                return try await self.imports.create(job.request)
            }
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        try await store.saveResourceImport(status, id: job.id, owner: importOwner)
        return status.state == .ready
    }
    private func cancelImport(_ id: UUID) async throws {
        try await resources.observingTransfer(.serverImport(id)) { try await self.performCancelImport(id) }
    }
    private func performCancelImport(_ id: UUID) async throws {
        try requireOpen()
        try await store.requestImportCancellation(id: id)
        guard let job = try await store.resourceImport(id: id) else { return }
        try requireOpen()
        // The operation ID and target home were persisted before dispatch.
        // Cancelling an unsubmitted import must never create a remote copy.
        let locator = try await store.resourceImportLocator(id: id)
        try requireOpen()
        let result: ResourceImportStatus
        do { result = try await imports.cancel(locator) }
        catch let failure as HTTPFailure where failure.statusCode == 404 && job.status == nil {
            result = try .init(locator: locator, mediaID: job.request.targetMediaID, state: .cancelled, bindableUntil: nil)
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        try await store.saveResourceImport(result, id: id, owner: importOwner)
    }

    struct Pending: Identifiable, Hashable, Sendable {
        let id: UUID
        let createdAt: Date
        let text: String
        let completed: Int
        let total: Int
        var status: String
        let canRetry: Bool
        let retryTitle: String
        let canCancel: Bool
        var images: [PendingResourceSendSnapshot.LocalImage] = []
        var uploadProgress: Double? = nil
        var jobProgress: [UUID: Double] = [:]
        var uploads: [PreparingResourceSendPresentation.Upload] = []
        var reportsUpload = false

        var fileUploads: [PreparingResourceSendPresentation.Upload] {
            uploads.filter { upload in !images.contains { $0.jobID == upload.jobID } }
        }

        mutating func applyProgress(_ attempts: [UUID: ResourceTransferAttemptProgress]) {
            guard !uploads.isEmpty else { return }
            var sent = 0.0, total = 0.0
            for upload in uploads {
                let bytes = upload.transferredBytes(attempt: attempts[upload.jobID])
                sent += Double(bytes)
                total += Double(upload.totalBytes)
                jobProgress[upload.jobID] = Double(bytes) / Double(upload.totalBytes)
            }
            guard total > 0 else { return }
            uploadProgress = sent / total
            if reportsUpload {
                status = sent >= total ? "正在确认上传" : "正在上传 \(Int(sent * 100 / total))%"
            }
        }
    }
    struct PendingPage: Sendable {
        let items:[Pending]
        let hasNext:Bool
    }
    func pending(in roomID: RoomID) async throws -> [Pending] {
        try await pendingPage(in:roomID,page:0).items
    }
    private func pendingSnapshot(in roomID: RoomID, page: Int) async throws -> (PendingResourceSendSnapshot, String?) {
        try requireOpen()
        guard page >= 0 && page <= Int.max / 200 - 1 else { throw ResourceJournalError.invalidRecord }
        let snapshot = try await operations.run { try await self.store.pendingResourceSendSnapshot(in: roomID, page: page) }
        return (snapshot, recoveryError)
    }
    private func pendingPage(in roomID:RoomID,page:Int) async throws -> PendingPage {
        let (snapshot, error) = try await pendingSnapshot(in: roomID, page: page)
        return Self.present(snapshot, recoveryError: error)
    }
    func uploadProgressUpdates() async throws -> AsyncStream<[UUID: ResourceTransferAttemptProgress]> {
        try requireOpen()
        return try await resources.uploadProgressUpdates()
    }

    nonisolated func pendingPageUpdates(in roomID: RoomID, page: Int) -> AsyncThrowingStream<PendingPage, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observation = Task {
                do {
                    for try await _ in self.store.resourceSendChanges(in: roomID, page: page) {
                        continuation.yield(try await self.pendingPage(in: roomID, page: page))
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in observation.cancel() }
        }
    }

    nonisolated static func present(
        _ snapshot: PendingResourceSendSnapshot,
        recoveryError: String?
    ) -> PendingPage {
        var result: [Pending] = []
        for intent in snapshot.preparing {
            let localImages = snapshot.localImages[intent.id] ?? []
            var reportsUpload = false
            let status: String
            if let recoveryError {
                status = recoveryError
            } else if intent.isRejected {
                status = "附件处理失败"
            } else if intent.isExpired {
                status = "发送准备已过期，可重新准备后发送"
            } else if intent.isUserPaused {
                status = "附件准备已暂停，可取消后重新发送"
            } else if intent.isPaused {
                status = "上传已暂停，可重试"
            } else if intent.isProcessing {
                status = "正在安全处理"
            } else if intent.completed == intent.total {
                status = "等待发送"
            } else {
                reportsUpload = intent.uploads.contains { $0.confirmedBytes < $0.totalBytes || $0.acceptsProgress }
                status = "正在准备附件"
            }

            var item = Pending(
                id: intent.id,
                createdAt: intent.createdAt,
                text: intent.text,
                completed: intent.completed,
                total: intent.total,
                status: status,
                canRetry: !intent.isRejected && (intent.isExpired || (intent.isPaused && !intent.isUserPaused)),
                retryTitle: intent.isExpired ? "重新准备" : "重试准备",
                canCancel: true,
                images: localImages,
                uploads: intent.uploads,
                reportsUpload: reportsUpload
            )
            item.applyProgress([:])
            result.append(item)
        }
        for submitted in snapshot.submitted {
            let status = switch submitted.status {
            case .pending: "等待发送"
            case .waitingForNetwork: "等待网络连接后发送"
            case .waitingForAuthentication: "等待登录恢复后发送"
            case .acceptedAwaitingProjection: "服务器已受理，等待消息同步"
            case .confirmingOutcome: "正在确认原消息的发送结果"
            case .needsAttention: "原消息结果未知，确认已暂停"
            case .expiredUnsubmitted: "消息尚未提交，已超过发送确认期限"
            case .closed: "服务器已确认这条消息未发送"
            case .rejected: "这条消息未能发送"
            }
            let localImages = snapshot.localImages[submitted.id] ?? []
            var jobProgress: [UUID: Double] = [:]
            for image in localImages {
                jobProgress[image.jobID] = 1.0
            }
            let uploadProgress: Double? = localImages.isEmpty ? nil : 1.0
            result.append(.init(
                id: submitted.id,
                createdAt: submitted.createdAt,
                text: submitted.text,
                completed: 0,
                total: 0,
                status: status,
                canRetry: submitted.status == .closed || submitted.status == .rejected || submitted.status == .expiredUnsubmitted || submitted.status == .needsAttention,
                retryTitle: submitted.status == .needsAttention ? "继续确认" : "重新发送",
                canCancel: submitted.status == .closed || submitted.status == .rejected || submitted.status == .expiredUnsubmitted,
                images: localImages,
                uploadProgress: uploadProgress,
                jobProgress: jobProgress
            ))
        }
        return .init(items:result,hasNext:snapshot.hasNext)
    }
    func retry(intentID: UUID) async throws {
        try requireOpen()
        return try await operations.run { try await self.performRetry(intentID: intentID) }
    }

    private func performRetry(intentID: UUID) async throws {
        try requireOpen()
        guard try await store.preparingSendIntent(id:intentID) != nil else {
            try requireOpen()
            if try await store.sendIntentNeedsAttention(id:intentID) {
                if let messages { try await messages.retrySend(intentID) }
                else { try await messageOperations.resumeConfirmation(intentID:intentID) }
            } else { _ = try await store.replaceProvenUnsentSendIntent(intentID) }
            return
        }
        let retryID = try await store.retryPreparedSendIntent(intentID)
        guard let intent = try await store.preparingSendIntent(id: retryID) else { return }
        for id in intent.attachmentJobIDs {
            try requireOpen()
            try await store.retryResourceTransfer(id: id)
            try requireOpen()
            try await store.retryResourceImport(id: id)
        }
    }
    func cancel(intentID: UUID) async throws {
        try requireOpen()
        return try await operations.run { try await self.performCancel(intentID: intentID) }
    }

    private func performCancel(intentID: UUID) async throws {
        try requireOpen()
        if let resourceBusiness { try await resourceBusiness.cancelSend(intentID); return }
        guard try await store.preparingSendIntent(id:intentID) != nil else {
            try requireOpen()
            try await store.abandonProvenUnsentSendIntent(intentID)
            try await engine.releaseFinishedSources()
            return
        }
        // Stop any future handoff before cancelling a remote transfer.
        try requireOpen()
        let uploads = try await store.cancelSendIntent(intentID)
        for id in uploads { try await engine.cancel(id: id) }
        try await engine.releaseFinishedSources()
    }

    func close() async {
        closed = true
        async let drainOperations: Void = operations.close()
        async let drainGroupManagement: Void = groupAvatarManager?.close() ?? ()
        await groupAvatars.close()
        await engine.close()
        await drainOperations
        await drainGroupManagement
    }

    private func requireOpen() throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
    }

    /// The account runtime may own this activity directly and report infrastructure failures.
    func runRecovery() async throws {
        try requireOpen()
        guard !recoveryRunning else { throw ResourceOperationScopeError.busy }
        recoveryRunning = true
        // A previous run drained its I/O before dropping recoveryRunning.
        // Use a new execution generation so an unlock/retry also reclaims a
        // claim whose release failed while the protected database was locked.
        importOwner = UUID()
        recoveryError = nil
        defer { recoveryRunning = false }
        do {
            try await operations.run {
                try await self.store.recoverResourceImportExecutions(owner: self.importOwner)
                try await withThrowingTaskGroup(of: Void.self) { jobs in
                    jobs.addTask { try await self.store.runResourcePreparation(.handoff) { try await self.handoffReadySends() } }
                    jobs.addTask { try await self.store.runResourcePreparation(.imports) { try await self.recoverImports() } }
                    jobs.addTask { try await self.store.runResourcePreparation(.groupAvatars) { try await self.groupAvatars.recoverOnce() } }
                    jobs.addTask { try await self.store.runResourcePreparation(.release) { try await self.engine.releaseFinishedSources() } }
                    defer { jobs.cancelAll() }
                    _ = try await jobs.next()
                }
            }
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled || closed { await groupAvatars.stopRecoveryAndDrain() }
            else { recoveryError = "附件恢复已暂停，请重新连接账户后重试" }
            throw error
        }
    }

    private func recoverImports() async throws {
        try requireOpen()
        for candidate in try await store.dueResourceImports() {
            try requireOpen()
            guard try await store.claimResourceImport(candidate.id, owner: importOwner) else { continue }
            do {
                do {
                    guard let job = try await store.resourceImport(id: candidate.id) else { throw ResourceJournalError.invalidRecord }
                    if job.cancellationRequested {
                        let due = try await store.resourceImportDeadline(job.id) ?? Date()
                        let deadline = ContinuousClock.now.advanced(by: .seconds(max(0,due.timeIntervalSinceNow)))
                        try await NetworkWorkScope.$context.withValue(.init(service: "resources", priority: .recovery, isRetry: job.attempts>1)) {
                            try await HTTPRequestDeadline.$current.withValue(deadline) { try await self.cancelImport(job.id) }
                        }
                    } else { _ = try await advanceImport(job) }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    try requireOpen()
                    let http = error as? HTTPFailure
                    let transient: Bool
                    if let http {
                        transient = http.kind == .transport || http.kind == .deadlineExceeded || http.statusCode == 401 || http.statusCode == 408 || http.statusCode == 429 || (http.statusCode ?? 0)>=500
                    } else { transient = error is URLError || (error as? ClientMediaTransferError) == .authorizationUnavailable }
                    try await store.pauseResourceImport(id: candidate.id, owner: importOwner, retryNotBefore: http?.retryAfter, needsAttention: !transient)
                }
            } catch {
                try? await store.releaseResourceImportExecution(candidate.id, owner: importOwner)
                throw error
            }
            try await store.releaseResourceImportExecution(candidate.id, owner: importOwner)
        }
    }

    private func handoffReadySends() async throws {
        try requireOpen()
        if let resourceBusiness { try await resourceBusiness.handoffPreparedSends() }
        else {
            for intent in try await store.duePreparedSendIntents() {
                try requireOpen()
                do { _ = try await store.handOffSendIntent(intent.id) }
                catch is CancellationError { throw CancellationError() }
                catch ServerTimeAnchor.Failure.unavailable {
                    try requireOpen()
                    try await store.deferPreparedSendIntent(intent.id, consumeAttempt: false)
                }
                catch { try requireOpen(); try await store.deferPreparedSendIntent(intent.id) }
            }
        }
    }
}
