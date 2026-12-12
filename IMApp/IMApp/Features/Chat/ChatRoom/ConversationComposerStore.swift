import Foundation
import IMClientKit
import IMCore
import Observation

extension MessageCommandLimits {
    func messageLengthFeedback(for text: String) -> String? {
        guard text.utf8.count > maxUTF8Bytes else { return nil }
        return "消息正文超过 \(maxUTF8Bytes) 字节（UTF-8），请缩短后再发送。"
    }
}

/// Owns the editable draft and observes account-owned durable sending work.
/// Timeline refreshes cannot supersede draft restoration or sending authority.
@MainActor
@Observable
final class ConversationComposerStore {
    enum SubmissionEffect { case none, refreshTimeline }

    private let roomID: String
    private let isGroupConversation: Bool
    private let sender: (any ConversationSending)?
    private let attachmentStager: (any ConversationAttachmentStaging)?
    private let resourceSender: (any DurableConversationSending)?
    private let publicIdentityResolver: (any ConversationPublicIdentityResolving)?
    private let sendingCapabilityReader: (any ConversationSendingCapabilityReading)?
    @ObservationIgnored private var didRestoreAttachmentDraft = false
    private var capabilityGeneration = 0

    @ObservationIgnored private var draftRevision: UInt64 = 0
    var draft: String {
        didSet { if oldValue != draft { draftRevision &+= 1 } }
    }
    var mentionHandlesText: String
    private(set) var replyTarget: ConversationMessageItem?
    private(set) var attachments: [ConversationAttachmentItem] = []
    private(set) var trackedSendIntentID: UUID?
    private(set) var sendFeedback: String?
    private(set) var isSending = false
    private(set) var canSendInDirectConversation: Bool?
    private(set) var availabilityFeedback: String?

    init(roomID: String, kind: ConversationKind, sender: (any ConversationSending)?,
         attachmentStager: (any ConversationAttachmentStaging)?,
         resourceSender: (any DurableConversationSending)?,
         publicIdentityResolver: (any ConversationPublicIdentityResolving)?,
         sendingCapabilityReader: (any ConversationSendingCapabilityReading)?,
         initialDraft: String?, initialMentionHandles: String?) {
        self.roomID = roomID
        isGroupConversation = kind.isGroup
        self.sender = sender
        self.attachmentStager = attachmentStager
        self.resourceSender = resourceSender
        self.publicIdentityResolver = publicIdentityResolver
        self.sendingCapabilityReader = sendingCapabilityReader
        draft = initialDraft ?? ""
        mentionHandlesText = initialMentionHandles ?? ""
    }

    func refreshSendingCapability() async {
        guard !isGroupConversation, let sendingCapabilityReader else { return }
        capabilityGeneration &+= 1
        let generation = capabilityGeneration
        do {
            let capability = try await sendingCapabilityReader.directSendingCapability(in: roomID)
            try Task.checkCancellation()
            guard generation == capabilityGeneration else { return }
            canSendInDirectConversation = capability
            availabilityFeedback = nil
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, generation == capabilityGeneration else { return }
            availabilityFeedback = "无法更新发送权限，请稍后重试。"
        }
    }

    private(set) var pendingResourceSends: [DurableConversationSendService.Pending] = []
    private(set) var pendingResourceSendPage=0
    private(set) var hasNextPendingResourceSendPage=false
    func nextPendingResourceSendPage() { guard hasNextPendingResourceSendPage else { return }; pendingResourceSends=[]; hasNextPendingResourceSendPage=false; pendingResourceSendPage += 1 }
    func previousPendingResourceSendPage() { guard pendingResourceSendPage > 0 else { return }; pendingResourceSends=[]; hasNextPendingResourceSendPage=false; pendingResourceSendPage -= 1 }

    @ObservationIgnored private var uploadAttempts: [UUID: ResourceTransferAttemptProgress] = [:]

    var observesUploads: Bool {
        pendingResourceSends.contains { $0.uploads.contains(where: \.acceptsProgress) }
    }

    func observeUploadProgress() async {
        guard observesUploads, let resourceSender else { return }
        defer { uploadAttempts = [:] }
        do {
            for await attempts in try await resourceSender.uploadProgressUpdates() {
                guard !Task.isCancelled, observesUploads else { return }
                applyUploadProgress(attempts)
            }
        } catch {
            if !Task.isCancelled { pendingObservationFailed() }
        }
    }

    // Only project bytes onto currently visible jobs. A delayed pulse cannot
    // reinsert a cancelled intent or undo an atomic handoff to the timeline.
    func applyUploadProgress(_ attempts: [UUID: ResourceTransferAttemptProgress]) {
        guard attempts != uploadAttempts else { return }
        uploadAttempts = attempts
        for index in pendingResourceSends.indices where !pendingResourceSends[index].uploads.isEmpty {
            var item = pendingResourceSends[index]
            item.applyProgress(attempts)
            if item != pendingResourceSends[index] { pendingResourceSends[index] = item }
        }
    }

    func applyPendingPage(_ result: DurableConversationSendService.PendingPage) {
        var items = result.items
        for index in items.indices where !uploadAttempts.isEmpty {
            items[index].applyProgress(uploadAttempts)
        }
        pendingResourceSends = items
        hasNextPendingResourceSendPage = result.hasNext
    }

    func pendingObservationFailed() {
        sendFeedback = "发送进度观察已暂停，重新进入会话后可继续查看。"
    }

    func observeResourceSends() async {
        guard let durable = resourceSender, let room = try? RoomID(roomID) else { return }
        do {
            let page=pendingResourceSendPage
            for try await result in durable.pendingPageUpdates(in:room,page:page) {
                try Task.checkCancellation()
                guard page == pendingResourceSendPage else { return }
                applyPendingPage(result)
            }
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            pendingObservationFailed()
        }
    }
    func retryResourceSend(_ id: UUID) async {
        guard let durable = resourceSender else { return }
        do { try await durable.retry(intentID: id) }
        catch { sendFeedback = "暂时无法恢复上传。" }
    }
    func cancelResourceSend(_ id: UUID) async {
        guard let durable = resourceSender else { return }
        do { try await durable.cancel(intentID: id); pendingResourceSends.removeAll { $0.id == id } }
        catch is CancellationError { return }
        catch { sendFeedback = "暂时无法取消，原消息和附件仍保留。" }
    }

    func observeSendConfirmation() async {
        guard let id = trackedSendIntentID, let tracking = sender as? any ConversationSendTracking else { return }
        do {
            for try await execution in await tracking.sendConfirmations(intentID: id) {
                try Task.checkCancellation()
                guard trackedSendIntentID == id else { return }
                switch execution {
                case .committed: sendFeedback = nil; return
                case .rejected, .conflicted: sendFeedback = "消息发送失败，请查看待处理消息。"; return
                case .closed, .expiredUnsubmitted: sendFeedback = "消息未发送，请查看待处理消息。"; return
                default: break
                }
            }
        } catch is CancellationError { }
        catch { if trackedSendIntentID == id { sendFeedback = "暂时无法确认发送状态，请查看待处理消息。" } }
    }

    private(set) var attachmentImportsInFlight = 0

    func sendDraft() async -> SubmissionEffect {
        guard attachmentImportsInFlight == 0 else { return .none }
        guard await restoreDraft() else { return .none }
        guard attachmentImportsInFlight == 0, !isSending else { return .none }
        guard isGroupConversation || canSendInDirectConversation != false else {
            sendFeedback = "当前无法向此会话发送消息。"
            return .none
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return .none }
        if let feedback = MessageCommandLimits.standard.messageLengthFeedback(for: text) {
            sendFeedback = feedback
            return .none
        }
        guard let sender else {
            sendFeedback = "实时网关尚未可用，无法发送。"
            return .none
        }
        let frozenAttachments = attachments.map(\.attachment)
        guard frozenAttachments.allSatisfy({ $0.availability == .local }) else {
            sendFeedback = "部分附件原件不可用，请移除后重新选择。"; return .none
        }
        let frozenReplyTarget = replyTarget
        let submittedDraftRevision = draftRevision
        isSending = true
        defer { isSending = false }
        do {
            // Resolve all user-entered intent before any attachment transfer.
            // An invalid mention must not spend upload/scan work or alter the
            // staged attachment state.
            let mentions = try await resolvedMentions()
            try Task.checkCancellation()
            if !frozenAttachments.isEmpty {
                guard let durable = resourceSender else {
                    sendFeedback = "附件发送暂不可用。"
                    return .none
                }
                let frozenReply = try frozenReplyTarget.map { try MessageReplyReference(messageID: .init($0.id)) }
                try await durable.freezeSend(text: text, mentions: mentions, replyTo: frozenReply, roomID: .init(roomID), attachments: frozenAttachments)
                // The journal now owns these files, including across process death.
                attachments = []
                clearDraft(ifUnchangedSince: submittedDraftRevision)
                mentionHandlesText = ""
                replyTarget = nil
                // The durable pending bubble owns preparation and confirmation progress.
                sendFeedback = nil
                return .none
            }
            let replyTo = try frozenReplyTarget.map { try MessageReplyReference(messageID: .init($0.id)) }
            let outcome: ConversationSendOutcome
            if let tracking = sender as? any ConversationSendTracking {
                trackedSendIntentID = try await tracking.enqueueTracked(text: text, mentions: mentions, entities: [], replyTo: replyTo, roomID: roomID)
                outcome = .queuedForRetry
            } else {
                outcome = try await sender.send(text: text, media: [], mentions: mentions, entities: [], replyTo: replyTo, in: roomID)
                try Task.checkCancellation()
            }
            // A tracked intent ID is a durable receipt. A late cancellation
            // must not leave its submitted draft available for a second send.
            switch outcome {
            case .accepted:
                sendFeedback = "已发送，正在同步。"
                await discardAttachmentsAfterDurableSend()
                clearDraft(ifUnchangedSince: submittedDraftRevision)
                mentionHandlesText = ""
                replyTarget = nil
            case .queuedForRetry:
                // Tracked sends display their progress on the pending message row.
                sendFeedback = sender is any ConversationSendTracking ? nil : "已安全保存，连接恢复后会重试。"
                await discardAttachmentsAfterDurableSend()
                clearDraft(ifUnchangedSince: submittedDraftRevision)
                mentionHandlesText = ""
                replyTarget = nil
            case .rejected(let code):
                sendFeedback = Self.sendRejectionFeedback(for: code)
            }
            return .refreshTimeline
        } catch is CancellationError {
            return .none
        } catch is ConversationMentionInputError {
            return .none
        } catch ResourceCapabilityError.fileTooLarge(let maximumBytes) {
            sendFeedback = "当前服务支持的附件上限为 \(ByteCountFormatter.string(fromByteCount: maximumBytes, countStyle: .file))。"
        } catch ResourceCapabilityError.usageUnavailable {
            sendFeedback = "当前服务暂未开放这种资源用途。"
        } catch ResourceCapabilityError.uploadModeUnavailable {
            sendFeedback = "当前服务暂不支持此设备的上传方式。"
        } catch ResourceJournalError.capacityExceeded {
            sendFeedback = "待处理附件已达上限，请先完成或取消部分任务。当前输入和附件已保留。"
        } catch {
            sendFeedback = "无法保存待发送消息。"
        }
        return .none
    }

    private func clearDraft(ifUnchangedSince revision: UInt64) {
        // A durable save may suspend while the focused input accepts the next draft.
        guard draftRevision == revision else { return }
        draft = ""
    }

    func beginReply(to message: ConversationMessageItem) {
        guard !message.isWithdrawn else { return }
        replyTarget = message
    }

    func cancelReply() {
        replyTarget = nil
    }

    private func resolvedMentions() async throws -> [MentionTarget] {
        let handles = mentionHandlesText
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !handles.isEmpty else { return [] }
        guard isGroupConversation else {
            sendFeedback = "仅群聊支持提及成员。"
            throw ConversationMentionInputError.invalidInput
        }
        guard handles.count <= MessageCommandLimits.maxMentions else {
            sendFeedback = "每条消息最多提及 \(MessageCommandLimits.maxMentions) 个目标。"
            throw ConversationMentionInputError.invalidInput
        }
        var mentions: [MentionTarget] = []
        for handle in handles {
            if handle.lowercased() == "@all" {
                mentions.append(.everyone)
                continue
            }
            // `@all` is a protocol-level target and needs no directory
            // lookup. Only exact member handles depend on that availability.
            guard let publicIdentityResolver else {
                sendFeedback = "身份目录暂不可用，无法解析提及对象。"
                throw ConversationMentionInputError.invalidInput
            }
            do {
                let identity = try await publicIdentityResolver.resolve(handle: handle)
                mentions.append(.user(identity.userID))
                try Task.checkCancellation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Exact-handle lookup is deliberately opaque: do not reveal
                // whether the target is absent, blocked, or unavailable.
                sendFeedback = "无法解析提及对象，请检查公开 ID 后重试。"
                throw ConversationMentionInputError.invalidInput
            }
        }
        guard Set(mentions).count == mentions.count else {
            sendFeedback = "提及对象不能重复。"
            throw ConversationMentionInputError.invalidInput
        }
        return mentions
    }

    private static func sendRejectionFeedback(for code: String) -> String {
        switch code {
        case "RATE_LIMITED":
            return "发送失败：发送频率已达上限，请稍后再试。"
        case "FORBIDDEN", "DIRECT_MESSAGE_RESTRICTED":
            // Do not disclose whether the receiver disabled stranger messages,
            // blocked the sender, or a separate room policy denied the action.
            return "当前无法向此会话发送消息。"
        case "MEDIA_UNAVAILABLE":
            return "附件暂不可用，请重新上传后再试。"
        case "NOT_FOUND":
            return "此会话已不可用，请返回会话列表刷新后再试。"
        default:
            return "发送被拒绝（\(code)）。"
        }
    }

    var canAddAttachment: Bool {
        !isSending
            && attachmentImportsInFlight == 0
            && (isGroupConversation || canSendInDirectConversation != false)
            && attachments.count < MessageCommandLimits.maxMediaAttachments
            && !attachments.contains(where: { $0.state == .uploading })
    }

    @discardableResult
    func stageAttachment(from sourceURL: URL) async -> Bool {
        await stageAttachment(.file(sourceURL))
    }

    @discardableResult
    func stageAttachment(photo: NormalizedPhoto) async -> Bool {
        await stageAttachment(.photo(photo))
    }

    private enum AttachmentImportSource { case file(URL), photo(NormalizedPhoto) }

    private func stageAttachment(_ source: AttachmentImportSource) async -> Bool {
        guard await restoreDraft() else { return false }
        guard canAddAttachment else {
            sendFeedback = "每条消息最多可添加 \(MessageCommandLimits.maxMediaAttachments) 个附件。"
            return false
        }
        guard let attachmentStager else {
            sendFeedback = "附件暂不可用。"
            return false
        }
        attachmentImportsInFlight += 1
        defer { attachmentImportsInFlight -= 1 }
        do {
            let purpose = LocalResourceAssetPurpose.messageDraft(try .init(roomID))
            let attachment: StagedConversationAttachment
            switch source {
            case .file(let url): attachment = try await attachmentStager.stageImportedFile(at: url, purpose: purpose)
            case .photo(let photo): attachment = try await attachmentStager.stageNormalizedPhoto(photo, purpose: purpose)
            }
            if Task.isCancelled {
                await attachmentStager.discard(attachment)
                return false
            }
            attachments.append(.init(attachment: attachment, state: .staged))
            sendFeedback = nil
            return true
        } catch is CancellationError {
            return false
        } catch ConversationAttachmentStagingError.previewGenerationFailed {
            sendFeedback = "无法在设备上生成照片预览，请重新选择照片。"
        } catch ConversationAttachmentStagingError.notRegularFile {
            sendFeedback = "只能添加普通文件。"
        } catch ConversationAttachmentStagingError.invalidByteCount {
            sendFeedback = "无法添加空文件。"
        } catch ConversationAttachmentStagingError.fileTooLarge {
            sendFeedback = "附件不能超过 50 MB。"
        } catch ConversationAttachmentStagingError.stagingQuotaExceeded {
            sendFeedback = "设备上的待上传附件过多，请移除部分附件后重试。"
        } catch {
            sendFeedback = "无法准备附件。"
        }
        return false
    }

    @discardableResult
    func restoreDraft() async -> Bool {
        if didRestoreAttachmentDraft { return true }
        guard let attachmentStager else { didRestoreAttachmentDraft = true; return true }
        do {
            let selected = try await attachmentStager.selectedAttachments(purpose: .messageDraft(try .init(roomID)))
            try Task.checkCancellation()
            guard !didRestoreAttachmentDraft else { return true }
            let known = Set(attachments.map { $0.attachment.localAssetID })
            attachments.append(contentsOf: selected.filter { !known.contains($0.localAssetID) }.map {
                .init(attachment: $0, state: $0.availability == .local ? .staged : .failed)
            })
            didRestoreAttachmentDraft = true
            if selected.contains(where: { $0.availability != .local }) { sendFeedback = "部分附件原件不可用，请移除后重新选择。" }
            return true
        } catch is CancellationError { return false }
        catch { sendFeedback = "无法读取本机附件草稿，请重试。"; return false }
    }

    func borrowAttachment(id: UUID) async throws -> ResourceFileLease {
        guard let item = attachments.first(where: { $0.id == id }), let attachmentStager else { throw ResourceStorageError.unavailable }
        let lease = try await attachmentStager.borrow(.selection(item.attachment.localAssetID))
        guard !Task.isCancelled, attachments.contains(where: { $0.id == id }) else { await lease.release(); throw CancellationError() }
        return lease
    }

    func borrowPendingImage(jobID: UUID) async throws -> ResourceFileLease {
        guard pendingResourceSends.contains(where: { $0.images.contains(where: { $0.jobID == jobID }) }),
              let attachmentStager else { throw ResourceStorageError.unavailable }
        let lease = try await attachmentStager.borrow(.upload(jobID))
        guard !Task.isCancelled else { await lease.release(); throw CancellationError() }
        return lease
    }

    func moveAttachment(id: UUID, step: Int) {
        guard !isSending, let index = attachments.firstIndex(where: { $0.id == id }),
              step == -1 || step == 1, attachments.indices.contains(index + step) else { return }
        attachments.swapAt(index, index + step)
    }

    func removeAttachment(id: UUID) async {
        guard !isSending else { return }
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        let attachment = attachments.remove(at: index).attachment
        await attachmentStager?.discard(attachment)
    }

    private func discardAttachmentsAfterDurableSend() async {
        let staged = attachments.map(\.attachment)
        attachments = []
        for attachment in staged {
            await attachmentStager?.discard(attachment)
        }
    }


}

private enum ConversationMentionInputError: Error, Sendable {
    case invalidInput
}
