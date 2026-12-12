import CoreGraphics
import Foundation
import IMClientKit
import IMCore
import Observation

@MainActor
@Observable
final class ConversationDetailStore {
    static let initialTimelinePageSize = 80
    /// 聊天气泡最大 `260×320 pt`，3x 屏点对点清晰度对应 960 px。
    static let bubbleImageMaxPixelSize = 960
    /// 默认相册/拍照发图与内置缩放查看器的原图解码上限。
    static let originalImageMaxPixelSize = 2_560
    private static let timelinePageSize = 80
    /// 触发 1-RTT Tail-First 倒序首屏的最小未拉取缺口阈值。
    static let tailFirstLagThreshold: UInt64 = 200
    /// 混合大群恢复宽限期。
    ///
    /// 仅含元数据的修复唤醒与完整前台载荷可能来自不同的网关发布者。
    /// 一个短且有界的宽限期可以让有序载荷追上来，
    /// 而不至于把这种无害的顺序颠倒变成一次房间日志查询；
    /// 若载荷确实缺失，则仍会在 100 毫秒后回退。
    private static let hybridGroupRecoveryGrace: Duration = .milliseconds(100)
    /// 时间线保留上限。
    ///
    /// 它让 SwiftUI 的差异计算与重复渲染模型保持有界，
    /// 同时仍通过滑动键集窗口允许任意久远的历史。
    private static let maximumRetainedTimelineItems = 800

    enum State: Equatable {
        case loading
        case loaded
        case failed
    }

    enum InitialCatchUpState: Equatable {
        case ready
        case waitingForCatchUp
        case catchingUpInBackground
    }

    private let dataSource: any ConversationDataSource
    private let messageSearcher: (any ConversationMessageSearching)?
    private let messageWithdrawer: (any MessageWithdrawing)?
    private let messageEditor: (any MessageEditing)?
    private let readReceiptReporter: (any ConversationReadReporting)?
    private let favoriteSnapshots: FavoriteSnapshotService?
    private let messageForwarder: (any MessageForwarding)?
    private let makeForwardTargets: @MainActor () -> [ConversationForwardTarget]
    // 转发或复制附件时才遍历会话列表，避免在导航首帧构造所有转发目标。
    @ObservationIgnored private(set) lazy var forwardTargets = makeForwardTargets()
    private let groupAvatarManager: (any GroupAvatarManaging)?
    private let nameOperations: ProfileNameService?
    private let userID: String
    private let attachmentStager: (any ConversationAttachmentStaging)?
    private let resourceSender: (any DurableConversationSending)?
    private let mediaDownloader: (any ConversationMediaDownloading)?
    private let mediaThumbnails: LocalMediaThumbnailCache?
    private let projectionChangeNotifier: ProjectionChangeNotifier?
    private let roomSubscriptions: RoomSubscriptionCoordinator?
    private let activeHybridGroupSynchronizer: (any ActiveHybridGroupSynchronizing)?
    let liveActivity: ConversationActivityStore
    let groupReadReceipts: GroupReadReceiptStore
    let groupManagement: GroupManagementStore
    let composer: ConversationComposerStore
    let roomID: String
    let presentationKey: ProfileViewLookupKey?
    private(set) var title: String
    let kind: ConversationKind
    var isGroupConversation: Bool { kind.isGroup }
    var directAccountKind: AccountKind? { kind.directAccountKind }

    var ownAvatarKey: ProfileViewLookupKey? {
        guard let actor = try? UserID(userID) else { return nil }
        return .init(userID: actor, context: .relationship)
    }

    var authorPresentationContext: AuthorPresentationPageScope.Context? {
        guard let roomID = try? RoomID(roomID) else { return nil }
        switch kind {
        case .group: return .group(roomID)
        case .direct:
            guard let actor = try? UserID(userID), let presentationKey else { return nil }
            return .direct(roomID: roomID, actorUserID: actor, peerUserID: presentationKey.userID)
        case .unknown: return nil
        }
    }

    func authorPresentationKey(for message: ConversationMessageItem) -> ProfileViewLookupKey? {
        guard let sender = message.senderUserID else { return nil }
        return authorPresentationContext?.key(for: sender)
    }

    /// 私聊对方与标题使用同一展示授权。群成员和其他发送者保留房间上下文。
    func avatarKey(forAuthor author: ProfileViewLookupKey) -> ProfileViewLookupKey {
        guard case .direct = kind, let presentationKey, presentationKey.userID == author.userID,
              presentationKey.context == .directConversation else { return author }
        return presentationKey
    }

    private(set) var messages: [ConversationMessageItem] = [] {
        didSet { pruneMediaOutsideWindow() }
    }
    private(set) var timeline: [ConversationTimelineItem] = []
    private(set) var timelineRevision: UInt64 = 0
    @ObservationIgnored private(set) var visibleRead: VisibleConversationMessage?
    @ObservationIgnored private var lastReportedRead: UInt64 = 0
    private(set) var canLoadOlderTimeline = false
    /// 该房间的历史是否已被服务端保留裁剪掉一段。
    ///
    /// 缺口永久存在，界面据此在时间线顶部明确告知"更早的消息已不可用"。
    private(set) var isHistoryIncomplete = false
    private(set) var isLoadingOlderTimeline = false
    private(set) var isLoadingNewerTimeline = false
    private(set) var olderTimelineLoadFailed = false
    private(set) var isBrowsingHistoricalTimeline = false
    private(set) var isReturningToLatestTimeline = false
    var canLoadNewerTimeline: Bool { isBrowsingHistoricalTimeline && newerTimelineBoundary != nil }
    private(set) var state: State = .loading
    private(set) var initialCatchUpState: InitialCatchUpState = .ready
    private(set) var isSuppressingInitialTailFollow = false
    private(set) var pendingNewMessagesBannerCount = 0
    var initialCatchUpGrace: Duration = .milliseconds(280)
    private var initialCatchUpCompleted = false
    private var initialCatchUpWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var preCatchUpLastSequence: UInt64?
    private var hasDeferredCatchUpTimeline = false
    struct ActionNotice: Identifiable {
        let id = UUID()
        let text: String
    }
    var messageActionNotice: ActionNotice?
    private(set) var messageActionFeedback: String? {
        didSet { if messageActionFeedback != nil { messageActionNotice = nil } }
    }

    private func showActionNotice(_ text: String) {
        messageActionFeedback = nil
        messageActionNotice = ActionNotice(text: text)
    }
    @ObservationIgnored private(set) var mediaDownloadStates: [MediaID: ConversationMediaDownloadState] = [:]
    @ObservationIgnored private(set) var initialImagePreviews: [MediaID: SendableImage] = [:]
    @ObservationIgnored private let mediaNodes = MediaStateNodeStore()
    @ObservationIgnored private var activeDownloads: [MediaID: ManagedResourceTransfer] = [:]
    private(set) var coveringMedia: Set<UUID> = []

    @ObservationIgnored private var mediaCovers: [UUID: (mediaID: MediaID, invalidate: @MainActor () -> Void)] = [:]

    func beginMediaCover(id: UUID, mediaID: MediaID, invalidate: @escaping @MainActor () -> Void) {
        mediaCovers[id] = (mediaID, invalidate)
        setMediaPresented(true, id: id)
    }

    func setMediaPresented(_ shown: Bool, id: UUID) {
        if shown { coveringMedia.insert(id) }
        else {
            mediaCovers[id] = nil
            coveringMedia.remove(id)
        }
    }

    func observeDownloads(in center: ResourceCenter) async {
        guard let room = try? RoomID(roomID) else { return }
        do {
            let query = try ResourceTransferQuery(limit: 100)
            for await result in try await center.transferSnapshots(for: query) {
                try Task.checkCancellation()
                guard case .available(let page) = result else { continue }
                var next: [MediaID: ManagedResourceTransfer] = [:]
                for item in page.entries where item.purpose == .download && item.resource?.home == .room(room)
                    && item.group != .finished {
                    if next[item.mediaID] == nil { next[item.mediaID] = item }
                }
                let previous = activeDownloads
                activeDownloads = next
                for id in Set(previous.keys).union(next.keys) where previous[id] != next[id] {
                    guard let node = mediaNodes.existing(for: id) else { continue }
                    node.transfer = next[id]
                    guard next[id] == nil, node.downloadState != .downloading,
                          let message = messages.first(where: { !$0.isWithdrawn && $0.media.contains(.init(mediaID: id)) }) else { continue }
                    if node.downloadState == .failed { setMediaDownloadState(.notDownloaded, for: id) }
                    await restoreCachedMedia(.init(mediaID: id), from: message)
                }
            }
        } catch is CancellationError {} catch {
            if !Task.isCancelled { messageActionFeedback = "暂时无法更新附件进度，可在传输任务中查看。" }
        }
    }
    @ObservationIgnored private let forwardSelectionNodes = ForwardSelectionNodeStore()
    private var refreshGeneration = 0
    private var newerTimelineBoundary: ConversationTimelineCursor?
    private var timelineLocationID: UUID?
    private var refreshAfterTimelineLocation = false
    private let messageActions: ConversationMessageActionActivity
    private(set) var isSelectingMessagesForForward = false
    private(set) var selectedForwardCount = 0
    private struct SelectedForwardSource {
        let reference: ForwardMessageReference
        let roomSequence: UInt64
    }
    @ObservationIgnored private var selectedForwardSources: [String: SelectedForwardSource] = [:]
    var selectedForwardMessageIDs: Set<String> { Set(selectedForwardSources.keys) }
    private(set) var isForwardingMessages = false

    private(set) var readSyncArchiveCandidate: UUID?
    private(set) var readSyncArchives: [ReadReceiptArchive] = []
    private(set) var readSyncNeedsAttention = false
    private(set) var isResumingReadSync = false
    private(set) var readSyncFeedback: String?
    func observeReadSync() async {
        guard let manager = readReceiptReporter as? any ConversationReadSyncManaging else { return }
        do {
            for try await snapshot in try await manager.readSyncUpdates(roomID:roomID) {
                try Task.checkCancellation()
                let work = snapshot.work
                readSyncNeedsAttention = work?.scheduling == .needsAttention
                let canArchive = work?.lastErrorCode == "READ_RECEIPT_CURRENT_UNAVAILABLE"
                    || work?.lastErrorCode == "READ_RECEIPT_CONTROL_CAPACITY_REQUIRED"
                readSyncArchiveCandidate = readSyncNeedsAttention && work?.submissionStarted == true
                    && canArchive ? work?.id : nil
                readSyncArchives = snapshot.archives
                if !readSyncNeedsAttention {
                    readSyncFeedback = nil
                } else if work?.lastErrorCode == "READ_RECEIPT_CONTROL_CAPACITY_REQUIRED" {
                    readSyncFeedback = "待同步任务已满，原记录仍保留。你可以稍后继续核对，或重新归档。"
                }
            }
        } catch is CancellationError { }
        catch { readSyncFeedback = "无法读取已读同步状态。" }
    }
    func resumeReadSync() async {
        guard readSyncNeedsAttention, !isResumingReadSync,
              let manager = readReceiptReporter as? any ConversationReadSyncManaging else { return }
        isResumingReadSync = true
        defer { isResumingReadSync = false }
        do { try await manager.resumeReadConfirmation(roomID:roomID); readSyncFeedback = nil }
        catch { readSyncFeedback = "无法继续确认已读状态，请稍后重试。" }
    }

    func archiveUnavailableReadSync() async {
        guard let id = readSyncArchiveCandidate, !isResumingReadSync,
              let manager = readReceiptReporter as? any ConversationReadSyncManaging else { return }
        isResumingReadSync = true
        defer { isResumingReadSync = false }
        do {
            try await manager.archiveUnavailableRead(workID: id)
            readSyncFeedback = nil
        } catch OperationWorkError.capacityExceeded {
            readSyncFeedback = "归档空间已满，原操作仍保留。请恢复已有归档继续核对。"
        } catch { readSyncFeedback = "无法归档，原操作仍保留。" }
    }
    func restoreReadSyncArchive(_ id: UUID) async {
        guard !isResumingReadSync,
              let manager = readReceiptReporter as? any ConversationReadSyncManaging else { return }
        isResumingReadSync = true
        defer { isResumingReadSync = false }
        do {
            try await manager.restoreReadArchive(workID: id)
            readSyncFeedback = nil
        } catch OperationWorkError.capacityExceeded {
            readSyncFeedback = "核对队列已满，归档记录仍保留。请先处理已有核对任务。"
        } catch { readSyncFeedback = "暂时无法恢复核对，归档记录仍保留。" }
    }

    var hasGroupAvatarManagement: Bool { isGroupConversation && groupAvatarManager != nil && attachmentStager != nil }
    private(set) var messageMutations:[MessageMutationSnapshot] = []
    private(set) var mutationSyncFeedback:String?
    private(set) var resumingMutationID:UUID?
    func observeMessageMutations() async {
        guard let manager=messageEditor as? any MessageMutationManaging else { return }
        do {
            for try await snapshots in try await manager.mutationUpdates(roomID:roomID) {
                try Task.checkCancellation()
                messageMutations=snapshots
                mutationSyncFeedback=nil
            }
        } catch is CancellationError { }
        catch { mutationSyncFeedback="无法读取消息修改的确认状态。" }
    }
    func resumeMessageMutation(_ workID:UUID) async {
        guard resumingMutationID==nil,let snapshot=messageMutations.first(where:{$0.work.id==workID}),
            snapshot.work.scheduling == .needsAttention,
            let manager=messageEditor as? any MessageMutationManaging else { return }
        resumingMutationID=workID
        defer { resumingMutationID=nil }
        do { try await manager.resumeMutationConfirmation(workID:workID) }
        catch { mutationSyncFeedback="无法继续确认原消息操作，请稍后重试。" }
    }
    private(set) var forwardPlans:[ForwardPlanSnapshot] = []
    private(set) var forwardSyncFeedback:String?
    private(set) var changingForwardPlanID:UUID?
    func observeForwardPlans() async {
        guard let manager=messageForwarder as? any ForwardPlanManaging,let room=try? RoomID(roomID) else { return }
        do {
            for try await plans in await manager.updates(sourceRoomID:room) {
                try Task.checkCancellation();forwardPlans=plans;forwardSyncFeedback=nil
            }
        } catch is CancellationError { }
        catch { forwardSyncFeedback="无法读取已保存的转发进度。" }
    }
    func resumeForwardPlan(_ id:UUID) async {
        guard changingForwardPlanID==nil,forwardPlans.contains(where:{$0.work.id==id && $0.work.scheduling == .needsAttention}),
            let manager=messageForwarder as? any ForwardPlanManaging else { return }
        changingForwardPlanID=id;defer { changingForwardPlanID=nil }
        do { try await manager.resumeConfirmation(workID:id) }
        catch { forwardSyncFeedback="无法继续确认原转发计划。" }
    }
    func cancelRemainingForwardPlan(_ id:UUID) async {
        guard changingForwardPlanID==nil,forwardPlans.contains(where:{$0.work.id==id && !$0.work.execution.isTerminal}),
            let manager=messageForwarder as? any ForwardPlanManaging else { return }
        changingForwardPlanID=id;defer { changingForwardPlanID=nil }
        do { try await manager.cancelRemaining(workID:id) }
        catch { forwardSyncFeedback="无法保存停止剩余转发的请求。" }
    }
    var canEditOwnGroupNickname: Bool { isGroupConversation && nameOperations != nil }
    func ownGroupNicknameEditor() -> NameEditorStore? {
        guard isGroupConversation, let nameOperations, let room = try? RoomID(roomID) else { return nil }
        return .init(target: .group(room), service: nameOperations)
    }

    func groupAvatarManagementStore() -> GroupAvatarManagementStore? {
        guard isGroupConversation, let groupAvatarManager, let attachmentStager, let room = try? RoomID(roomID) else { return nil }
        return .init(roomID: room, manager: groupAvatarManager, stager: attachmentStager, notifier: projectionChangeNotifier)
    }


    init(environment: ConversationFeatureEnvironment, context: ConversationDetailContext) {
        dataSource = environment.projections.dataSource
        composer = ConversationComposerStore(
            roomID: context.roomID, kind: context.kind, sender: environment.messages.sender,
            attachmentStager: environment.media.attachmentStager, resourceSender: environment.media.resourceSender,
            publicIdentityResolver: environment.discovery.publicIdentityResolver,
            sendingCapabilityReader: environment.projections.dataSource as? any ConversationSendingCapabilityReading,
            initialDraft: context.initialDraft, initialMentionHandles: context.initialMentionHandles)
        let messageActions = ConversationMessageActionActivity()
        self.messageActions = messageActions
        groupManagement = GroupManagementStore(
            roomID: context.roomID, userID: environment.userID, kind: context.kind,
            groups: environment.groups,
            announcementReader: environment.projections.groupAnnouncementReader
                ?? (environment.projections.dataSource as? any GroupAnnouncementReading),
            policyReader: environment.projections.groupRolePolicyReader
                ?? (environment.projections.dataSource as? any GroupRolePolicyAccessing),
            messagePinner: environment.messages.groupPinner, messageModerator: environment.messages.moderator,
            publicIdentityResolver: environment.discovery.publicIdentityResolver, messageActions: messageActions)
        messageSearcher = environment.projections.messageSearcher
        messageWithdrawer = environment.messages.withdrawer
        messageEditor = environment.messages.editor
        readReceiptReporter = environment.messages.readReceiptReporter
        favoriteSnapshots = environment.messages.favoriteSnapshots
        messageForwarder = environment.messages.forwarder
        makeForwardTargets = context.makeForwardTargets
        groupAvatarManager = environment.groups.avatarManager
        nameOperations = environment.groups.nameOperations
        liveActivity = ConversationActivityStore(
            roomID: context.roomID, userID: environment.userID, kind: context.kind,
            activity: environment.runtime.liveActivity, roomSubscriptions: environment.runtime.roomSubscriptions)
        groupReadReceipts = GroupReadReceiptStore(
            roomID: context.roomID, kind: context.kind, reader: environment.groups.readReceiptReader)
        userID = environment.userID
        roomID = context.roomID
        title = context.title
        // A cached identity selects the lookup context; only the repository's
        // current lease permits display. Unknown rooms cannot infer a context.
        if case .direct = context.kind, let key = context.presentationKey, let actor = try? UserID(environment.userID),
           key.context == .directConversation, key.userID != actor {
            presentationKey = key
        } else {
            presentationKey = nil
        }
        kind = context.kind
        attachmentStager = environment.media.attachmentStager
        resourceSender = environment.media.resourceSender
        mediaDownloader = environment.media.downloader
        mediaThumbnails = environment.media.thumbnails
        projectionChangeNotifier = environment.runtime.projectionChangeNotifier
        activeHybridGroupSynchronizer = environment.runtime.activeHybridGroupSynchronizer
        roomSubscriptions = environment.runtime.roomSubscriptions
    }

    var canSearchMessages: Bool { messageSearcher != nil && (try? RoomID(roomID)) != nil }

    func messageSearchStore() -> ConversationSearchStore? {
        guard let messageSearcher, let roomID = try? RoomID(roomID) else { return nil }
        return .init(searcher: messageSearcher, scope: .room(roomID), actorUserID: try? .init(userID))
    }

    func refresh(scopes: ProjectionScopes = .all) async {
        if timelineLocationID != nil { refreshAfterTimelineLocation = true; return }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let refreshTimeline = scopes.contains(.conversationDetails) || scopes.contains(.conversationTimeline)
        let refreshMetadata = scopes.contains(.conversationDetails) || scopes.contains(.conversationMetadata)
        if refreshTimeline, state == .failed { state = .loading }
        do {
            // Preserve only the window the user explicitly loaded. The normal
            // path remains a small page, while edits/withdrawals inside the
            // visible window are refreshed from one SQLite snapshot.
            let page: ConversationTimelinePage?
            var pending: DurableConversationSendService.PendingPage?
            let pendingPage = composer.pendingResourceSendPage
            if refreshTimeline {
                let limit = min(Self.maximumRetainedTimelineItems, max(Self.initialTimelinePageSize, timeline.count))
                if let reader = dataSource as? any ConversationSendTimelineReading {
                    let (window, journal) = try await reader.sendTimeline(in: RoomID(roomID), for: UserID(userID),
                        before: newerTimelineBoundary, limit: limit, pendingPage: pendingPage)
                    page = window
                    pending = DurableConversationSendService.present(journal, recoveryError: await resourceSender?.recoveryError)
                } else {
                    page = try await dataSource.timelinePage(in: roomID, for: userID, before: newerTimelineBoundary, limit: limit)
                }
            } else { page = nil }
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            var refreshedTimeline = page?.items ?? timeline
            var refreshedMessages = refreshTimeline ? Self.messages(in: refreshedTimeline) : messages
            var deferredCount = 0
            if refreshTimeline, isSuppressingInitialTailFollow,
               let baseline = preCatchUpLastSequence, let latest = refreshedMessages.last?.roomSequence,
               latest > baseline, let tail = timeline.last {
                deferredCount = Int(clamping: latest - baseline)
                // 只延迟插入新消息。若尾页已经挤掉旧行，再按原窗口上界读一页本地投影，
                // 让撤回、编辑、已读等变化仍能更新正在看的行。
                if let first = timeline.first, page?.olderCursor != nil,
                   !refreshedTimeline.contains(where: { $0.id == first.id }) {
                    let upperBound = ConversationTimelineCursor(timelineSequence: tail.timelineSequence + 1, itemID: "")
                    refreshedTimeline = try await dataSource.timelinePage(
                        in: roomID, for: userID, before: upperBound, limit: timeline.count
                    ).items
                    try Task.checkCancellation()
                    guard generation == refreshGeneration else { return }
                }
                let updates = Dictionary(uniqueKeysWithValues: refreshedTimeline.map { ($0.id, $0) })
                refreshedTimeline = timeline.map { updates[$0.id] ?? $0 }
                refreshedMessages = Self.messages(in: refreshedTimeline)
            }
            // Publish the local timeline before unrelated profile/policy reads.
            // Redaction cleanup still precedes publication of image pixels.
            if refreshTimeline { await discardMediaRevokedByRedaction(previous: messages, refreshed: refreshedMessages) }
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            let isInitialPage = refreshTimeline && timeline.isEmpty
            if isInitialPage {
                await seedDecodedImagePreviews(from: refreshedMessages, generation: generation)
                try Task.checkCancellation()
                guard generation == refreshGeneration else { return }
            }
            // No suspension between the pending and committed publication. Both
            // sides describe the same SQLite snapshot even when receipt/sync race.
            if let pending {
                guard pendingPage == composer.pendingResourceSendPage else { return }
                composer.applyPendingPage(pending)
            }
            let timelineChanged = refreshTimeline && refreshedTimeline != timeline
            if refreshTimeline {
                if timelineChanged {
                    messages = refreshedMessages
                    timeline = refreshedTimeline
                    timelineRevision &+= 1
                    if isInitialPage { prepareInitialImagePreviews() }
                }
                if deferredCount > 0 {
                    pendingNewMessagesBannerCount = max(pendingNewMessagesBannerCount, deferredCount)
                    hasDeferredCatchUpTimeline = true
                } else {
                    if initialCatchUpState == .ready, !hasDeferredCatchUpTimeline {
                        preCatchUpLastSequence = nil
                        isSuppressingInitialTailFollow = false
                    }
                    canLoadOlderTimeline = page?.olderCursor != nil
                    if !canLoadOlderTimeline {
                        let hasGap = await hasOlderEventGap(before: refreshedMessages.first?.roomSequence)
                        try Task.checkCancellation()
                        guard generation == refreshGeneration else { return }
                        canLoadOlderTimeline = hasGap
                    }
                    if initialCatchUpState == .catchingUpInBackground,
                       !refreshedTimeline.isEmpty,
                       preCatchUpLastSequence == nil {
                        preCatchUpLastSequence = refreshedMessages.last?.roomSequence ?? 0
                        isSuppressingInitialTailFollow = true
                    }
                }
            }
            let keepLoadingForEmptyCatchUp = initialCatchUpState == .catchingUpInBackground
                && timeline.isEmpty
                && composer.pendingResourceSends.isEmpty
            if refreshTimeline, !keepLoadingForEmptyCatchUp { state = .loaded }
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            let refreshedHistoryIncomplete = refreshTimeline ? ((try? await dataSource.roomLogHistoryIsIncomplete(roomID: roomID)) ?? isHistoryIncomplete) : isHistoryIncomplete
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            if refreshMetadata, let titles = dataSource as? any ConversationTitleReading,
               let updatedTitle = try await titles.currentTitle(in: RoomID(roomID)) {
                try Task.checkCancellation()
                guard generation == refreshGeneration else { return }
                title = updatedTitle
            }
            if refreshMetadata { await composer.refreshSendingCapability() }
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            if refreshMetadata {
                await groupManagement.refreshMetadata()
                try Task.checkCancellation()
                guard generation == refreshGeneration else { return }
            }
            // 标记只增不减：一旦确认缺过历史，就不因一次读失败或旧快照而"变完整"。
            isHistoryIncomplete = isHistoryIncomplete || refreshedHistoryIncomplete
            isBrowsingHistoricalTimeline = newerTimelineBoundary != nil
            if !keepLoadingForEmptyCatchUp { state = .loaded }
            // Metadata-only events can advance the checkpoint without changing the rendered rows.
            if let visibleRead, visibleRead.messageID == messages.last?.id {
                await advanceReadLine(visibleRead)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            if timeline.isEmpty && composer.pendingResourceSends.isEmpty {
                state = .failed
            } else {
                state = .loaded
                messageActionFeedback = "无法刷新当前会话。"
            }
        }
    }

    func loadOlderTimeline() async {
        guard timelineLocationID == nil, !isLoadingOlderTimeline, !isLoadingNewerTimeline, !isReturningToLatestTimeline,
              canLoadOlderTimeline else { return }
        let cursor = timeline.first?.cursor
        let firstMessageSequence = messages.first?.roomSequence
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isLoadingOlderTimeline = true
        olderTimelineLoadFailed = false
        defer { isLoadingOlderTimeline = false }
        do {
            var page = try await dataSource.timelinePage(
                in: roomID,
                for: userID,
                before: cursor,
                limit: Self.timelinePageSize
            )
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            if let tailSync = activeHybridGroupSynchronizer as? any ActiveHybridGroupTailSynchronizing {
                // Timeline ordering includes activity rows. Only message room sequences
                // can be compared with the inclusive bounds of a room event gap.
                let gaps = try await tailSync.roomEventGaps(roomID: roomID)
                try Task.checkCancellation()
                guard generation == refreshGeneration else { return }
                if let gap = Self.nextOlderGap(in: gaps, before: firstMessageSequence),
                   page.items.isEmpty || Self.messages(in: page.items).contains(where: { $0.roomSequence < gap.startSequence }) {
                    guard gap.endSequence < .max, let result = try await tailSync.synchronizeTailPage(
                        roomID: roomID, beforeRoomSequence: gap.endSequence + 1, pageSize: Self.timelinePageSize
                    ) else { throw ClientProjectionError.invalidMessagePayload }
                    try Task.checkCancellation()
                    guard generation == refreshGeneration else { return }
                    page = try await dataSource.timelinePage(in: roomID, for: userID, before: cursor, limit: Self.timelinePageSize)
                    if let remaining = Self.nextOlderGap(in: result.remainingGaps, before: firstMessageSequence),
                       Self.messages(in: page.items).contains(where: { $0.roomSequence < remaining.startSequence }) {
                        throw ClientProjectionError.invalidMessagePayload
                    }
                }
            }
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            let existingIDs = Set(timeline.map(\.id))
            let older = page.items.filter { !existingIDs.contains($0.id) }
            if !older.isEmpty {
                await seedDecodedImagePreviews(from: Self.messages(in: older), generation: generation)
                try Task.checkCancellation()
                guard generation == refreshGeneration else { return }
            }
            let combined = older + timeline
            if combined.count > Self.maximumRetainedTimelineItems {
                let boundaryItem = combined[Self.maximumRetainedTimelineItems]
                newerTimelineBoundary = boundaryItem.cursor
                timeline = Array(combined.prefix(Self.maximumRetainedTimelineItems))
                isBrowsingHistoricalTimeline = true
            } else {
                timeline = combined
            }
            messages = Self.messages(in: timeline)
            timelineRevision &+= 1
            if page.olderCursor != nil {
                canLoadOlderTimeline = true
            } else {
                let hasGap = await hasOlderEventGap(before: messages.first?.roomSequence)
                try Task.checkCancellation()
                guard generation == refreshGeneration else { return }
                canLoadOlderTimeline = hasGap
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            olderTimelineLoadFailed = true
            messageActionFeedback = "无法加载更早的消息。"
        }
    }

    /// 处于历史滑动窗口中向下滚动时，自动向后加载较新的一页历史，直至无感衔接回最新尾部。
    func loadNewerTimeline() async {
        guard timelineLocationID == nil, !isLoadingNewerTimeline, !isLoadingOlderTimeline, !isReturningToLatestTimeline,
              isBrowsingHistoricalTimeline, newerTimelineBoundary != nil
        else { return }
        guard let anchor = messages.last(where: { !$0.isWithdrawn }) else {
            await returnToLatestTimeline()
            return
        }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isLoadingNewerTimeline = true
        defer { isLoadingNewerTimeline = false }
        do {
            let location = try await dataSource.timelineWindow(
                in: roomID,
                for: userID,
                around: anchor.id,
                before: 0,
                after: Self.timelinePageSize
            )
            try Task.checkCancellation()
            guard generation == refreshGeneration else { return }
            switch location {
            case .found(let page, let nextBoundary):
                let existingIDs = Set(timeline.map(\.id))
                let newer = page.items.filter { !existingIDs.contains($0.id) }
                if !newer.isEmpty {
                    await seedDecodedImagePreviews(from: Self.messages(in: newer), generation: generation)
                    try Task.checkCancellation()
                    guard generation == refreshGeneration else { return }
                }
                let combined = timeline + newer
                if combined.count > Self.maximumRetainedTimelineItems {
                    timeline = Array(combined.suffix(Self.maximumRetainedTimelineItems))
                    canLoadOlderTimeline = true
                } else {
                    timeline = combined
                }
                messages = Self.messages(in: timeline)
                newerTimelineBoundary = nextBoundary
                isBrowsingHistoricalTimeline = nextBoundary != nil
                timelineRevision &+= 1
            case .unavailable, .withdrawn:
                await returnToLatestTimeline()
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == refreshGeneration else { return }
            messageActionFeedback = "无法加载较新的消息。"
        }
    }

    func returnToLatestTimeline() async {
        guard !isLoadingOlderTimeline, !isReturningToLatestTimeline,
              let previousBoundary = newerTimelineBoundary
        else { return }
        isReturningToLatestTimeline = true
        defer { isReturningToLatestTimeline = false }
        timelineLocationID = nil
        refreshAfterTimelineLocation = false
        newerTimelineBoundary = nil
        await refresh()
        if isBrowsingHistoricalTimeline {
            // A failed/cancelled latest-page read keeps the historical window
            // and its retry boundary coherent.
            newerTimelineBoundary = previousBoundary
        }
    }

    /// 读取包含目标消息的时间线。
    ///
    /// 搜索与收藏可以直接跳到目标附近的有界快照，
    /// 包括位于历史窗口之外的更新目标。
    ///
    /// - Parameter messageID: 目标消息标识。
    func loadTimeline(containing messageID: String) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        timelineLocationID = id
        refreshGeneration &+= 1
        let generation = refreshGeneration
        do {
            let location = try await dataSource.timelineWindow(in: roomID, for: userID, around: messageID, before: 40, after: 39)
            try Task.checkCancellation()
            guard timelineLocationID == id, generation == refreshGeneration else { return }
            switch location {
            case .unavailable:
                if timeline.isEmpty { state = .failed }
                messageActionFeedback = "这条消息已不可用。"
            case .withdrawn:
                if timeline.isEmpty { state = .failed }
                messageActionFeedback = "这条消息已撤回。"
            case .found(let page, let boundary):
                let refreshedMessages = Self.messages(in: page.items)
                await discardMediaRevokedByRedaction(previous: messages, refreshed: refreshedMessages)
                try Task.checkCancellation()
                guard timelineLocationID == id, generation == refreshGeneration else { return }
                timeline = page.items
                messages = refreshedMessages
                newerTimelineBoundary = boundary
                isBrowsingHistoricalTimeline = boundary != nil
                canLoadOlderTimeline = page.olderCursor != nil
                timelineRevision &+= 1
                state = .loaded
                messageActionFeedback = nil
            }
        } catch is CancellationError { }
        catch {
            if timelineLocationID == id, !Task.isCancelled {
                if timeline.isEmpty { state = .failed }
                messageActionFeedback = "暂时无法定位这条消息，请重试。"
            }
        }
        guard timelineLocationID == id else { return }
        timelineLocationID = nil
        if refreshAfterTimelineLocation {
            refreshAfterTimelineLocation = false
            await refresh()
        }
    }

    private static func messages(
        in timeline: [ConversationTimelineItem]
    ) -> [ConversationMessageItem] {
        timeline.compactMap { item in
            guard case .message(let message, _) = item else { return nil }
            return message
        }
    }

    private func discardMediaRevokedByRedaction(
        previous: [ConversationMessageItem],
        refreshed: [ConversationMessageItem]
    ) async {
        let cache = mediaDownloader as? any ConversationMediaCacheDiscarding
        let withdrawnIDs = Set(refreshed.lazy.filter(\.isWithdrawn).map(\.id))
        for message in previous where !message.isWithdrawn && withdrawnIDs.contains(message.id) {
            for media in message.media {
                guard !Task.isCancelled else { return }
                outgoingPreviews.removeObject(forKey: media.mediaID.rawValue as NSString)
                if let location = try? MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id)) {
                    await cache?.invalidate(media, from: location)
                }
            }
        }
    }

    func observeResourceSends() async {
        guard let reader = dataSource as? any ConversationSendTimelineReading,
              let room = try? RoomID(roomID) else { await composer.observeResourceSends(); return }
        let page = composer.pendingResourceSendPage
        do {
            for try await _ in await reader.sendTimelineChanges(in: room, page: page) {
                try Task.checkCancellation()
                guard page == composer.pendingResourceSendPage else { return }
                if let projectionChangeNotifier {
                    await projectionChangeNotifier.publish(.init(scopes: .conversationTimeline, requiresImmediateRefresh: false, roomIDs: [roomID]))
                } else { await refresh(scopes: .conversationTimeline) }
            }
        } catch {
            if !Task.isCancelled { composer.pendingObservationFailed() }
        }
    }

    func observeProjectionChanges(skipInitialCatchUpGate: Bool = false) async {
        if !skipInitialCatchUpGate {
            await prepareInitialCatchUpGateIfNeeded()
        }
        guard let projectionChangeNotifier else {
            await refresh()
            return
        }
        await ProjectionRefreshObserver.run(await projectionChangeNotifier.updates(
            scopes: [.conversationDetails, .conversationTimeline, .conversationMetadata], roomID: roomID
        )) { [self] request in
            await refresh(scopes: request.scopes)
        }
    }

    /// 用户点击“新消息”胶囊或主动回到最新尾部时，解除首屏锚点锁定并一次性切到最新窗口。
    func acknowledgePendingNewMessages() async {
        let shouldRefresh = hasDeferredCatchUpTimeline || isSuppressingInitialTailFollow || pendingNewMessagesBannerCount > 0
        isSuppressingInitialTailFollow = false
        pendingNewMessagesBannerCount = 0
        preCatchUpLastSequence = nil
        hasDeferredCatchUpTimeline = false
        if shouldRefresh {
            await refresh(scopes: .conversationTimeline)
        }
    }

    private func prepareInitialCatchUpGateIfNeeded() async {
        guard activeHybridGroupSynchronizer != nil,
              !initialCatchUpCompleted,
              timeline.isEmpty,
              state == .loading,
              timelineLocationID == nil
        else { return }
        guard let checkpoint = try? await dataSource.roomReadCheckpoint(roomID: roomID),
              let knownHead = checkpoint.knownHead,
              (checkpoint.appliedRoomSequence ?? 0) < knownHead
        else { return }

        initialCatchUpState = .waitingForCatchUp
        await waitForInitialCatchUp(timeout: initialCatchUpGrace)
        guard !Task.isCancelled else { return }
        if initialCatchUpCompleted {
            initialCatchUpState = .ready
        } else {
            initialCatchUpState = .catchingUpInBackground
        }
    }

    private func waitForInitialCatchUp(timeout: Duration) async {
        guard !initialCatchUpCompleted else { return }
        guard timeout > .zero else { return }
        let id = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            self?.cancelInitialCatchUpWaiter(id)
        }
        defer { timeoutTask.cancel() }
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if initialCatchUpCompleted || Task.isCancelled {
                    continuation.resume()
                    return
                }
                initialCatchUpWaiters[id] = continuation
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelInitialCatchUpWaiter(id)
            }
        })
    }

    private func cancelInitialCatchUpWaiter(_ id: UUID) {
        if let continuation = initialCatchUpWaiters.removeValue(forKey: id) {
            continuation.resume()
        }
    }

    private func finishInitialCatchUp(didApplyEvents: Bool) async {
        let wasWaitingOrBackground = initialCatchUpState != .ready
        initialCatchUpCompleted = true
        initialCatchUpState = .ready
        let waiters = Array(initialCatchUpWaiters.values)
        initialCatchUpWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        // 通知可能先于本函数被消费。再确认一次可见尾部，避免仅编辑、撤回或空轮询留下永久锁定。
        if wasWaitingOrBackground, (isSuppressingInitialTailFollow && !hasDeferredCatchUpTimeline)
            || (!didApplyEvents && state == .loading) {
            await refresh(scopes: .conversationTimeline)
        }
    }

    /// 轮询当前可见房间的持久化事件（合同 §3：按房间游标恢复）。
    ///
    /// 该任务由详情视图的 `.task` 修饰符持有，因此用户离开会话或场景销毁时会自动停止。
    /// 生产房间在既有 TLS 连接上等待服务端唤醒；30 秒一次的游标拉取仅作为丢消息后的恢复手段。
    ///
    /// 私聊与群聊均按房间游标补齐未读尾部。同步实现根据成员权限决定能否补拉，
    /// 房间容量等级不改变公共内容的恢复来源。
    func pollVisibleHybridGroupEvents() async {
        guard let activeHybridGroupSynchronizer
        else { return }
        if let roomSubscriptions, let parsedRoom = try? RoomID(roomID) {
            let scoped = ScopedActiveRoomSynchronizer(roomID: parsedRoom, owner: roomSubscriptions, base: activeHybridGroupSynchronizer)
            await observeActiveRoom(scoped)
            await scoped.close()
            return
        }
        await observeActiveRoom(activeHybridGroupSynchronizer)
    }

    private func observeActiveRoom(_ activeHybridGroupSynchronizer: any ActiveHybridGroupSynchronizing) async {
        let subscription: ActiveHybridGroupSubscriptionOutcome
        do {
            subscription = try await activeHybridGroupSynchronizer.subscribe(roomID: roomID)
        } catch is CancellationError {
            return
        } catch {
            // The transient recovery path below still preserves local history
            // while the foreground connection is being re-established.
            await pollHybridGroupFallback(activeHybridGroupSynchronizer)
            return
        }
        switch subscription {
        case .notHybridRoom:
            if !initialCatchUpCompleted {
                await finishInitialCatchUp(didApplyEvents: false)
            }
            return
        case .subscribed:
            await runSubscribedHybridGroup(activeHybridGroupSynchronizer)
            await activeHybridGroupSynchronizer.unsubscribe(roomID: roomID)
        }
    }

    private func runSubscribedHybridGroup(_ synchronizer: any ActiveHybridGroupSynchronizing) async {
        var requiresDurablePull = true
        var attemptedTailFirst = false
        while !Task.isCancelled {
            do {
                if requiresDurablePull {
                    if !attemptedTailFirst {
                        attemptedTailFirst = true
                        if await attemptTailFirstEntryIfNeeded(synchronizer) {
                            requiresDurablePull = false
                            continue
                        }
                    }
                    let shouldContinue = try await synchronizeHybridGroupUntilIdle(synchronizer)
                    guard shouldContinue else { return }
                }
                let wake = try await nextHybridWakeOrFallback(synchronizer)
                if let wake, wake.roomID != roomID {
                    continue
                }
                if let wake {
                    if try await synchronizer.applyLiveEvent(wake) {
                        requiresDurablePull = false
                    } else {
                        requiresDurablePull = try await shouldPullAfterHybridGroupRecoveryGrace(
                            initialWake: wake,
                            synchronizer: synchronizer
                        )
                    }
                } else {
                    // The low-frequency fallback is deliberately a durable
                    // pull, because it has no event payload to apply.
                    requiresDurablePull = true
                }
            } catch is CancellationError {
                return
            } catch {
                // A broken connection may fail immediately. Slow only this
                // failure path so it cannot become a hot sync loop; normal
                // foreground delivery still waits for a TLS wake.
                requiresDurablePull = true
                await waitAfterRealtimeWakeFailure(error)
            }
        }
    }

    /// 在混合大群恢复宽限期内等待，并判断是否应当改为拉取。
    ///
    /// 正文可能只覆盖已知水位的一部分，短暂缺口与元数据提示共享同一个有界等待。
    /// 只有经过验证的连续正文可以推进游标；新提示不会延长截止时间。
    ///
    /// - Parameters:
    ///   - initialWake: 首次收到的唤醒信息。
    ///   - synchronizer: 当前混合大群同步实现。
    /// - Returns: 宽限期结束后需要按游标拉取时为 `true`。
    /// - Throws: 任务取消或同步实现失败时抛出。
    private func shouldPullAfterHybridGroupRecoveryGrace(
        initialWake: ActiveHybridGroupWake,
        synchronizer: any ActiveHybridGroupSynchronizing
    ) async throws -> Bool {
        var requiredHighWatermark = initialWake.highWatermark
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.hybridGroupRecoveryGrace)

        while !Task.isCancelled, clock.now < deadline {
            let remaining = clock.now.duration(to: deadline)
            guard let wake = try await nextHybridWake(
                synchronizer,
                timeout: remaining
            ) else { return true }
            guard wake.roomID == roomID else { continue }
            requiredHighWatermark = max(
                requiredHighWatermark,
                wake.highWatermark
            )
            if try await synchronizer.applyLiveEvent(wake),
               wake.highWatermark >= requiredHighWatermark {
                return false
            }
        }
        try Task.checkCancellation()
        return true
    }

    /// 混合大群的低频兜底轮询。
    ///
    /// 已注入的测试替身与刻意不可用的实时路径都会以远低的频率使用同一套持久化同步引擎；
    /// 它绝不是常规在线混合大群的投递路径。
    ///
    /// - Parameter synchronizer: 当前混合大群同步实现。
    private func pollHybridGroupFallback(_ synchronizer: any ActiveHybridGroupSynchronizing) async {
        while !Task.isCancelled {
            do {
                let shouldContinue = try await synchronizeHybridGroupUntilIdle(synchronizer)
                guard shouldContinue else { return }
                try await Task.sleep(for: .seconds(30))
            } catch is CancellationError {
                return
            } catch {
                await waitAfterRealtimeWakeFailure(error)
            }
        }
    }

    private func synchronizeHybridGroupUntilIdle(_ synchronizer: any ActiveHybridGroupSynchronizing) async throws -> Bool {
        var totalApplied = 0
        do {
            while !Task.isCancelled {
                switch try await synchronizer.synchronizeOnePage(roomID: roomID) {
                case .notHybridRoom:
                    if totalApplied > 0 {
                        await publishRoomTimelineChange()
                    }
                    if !initialCatchUpCompleted {
                        await finishInitialCatchUp(didApplyEvents: totalApplied > 0)
                    }
                    return false
                case .synchronized(let appliedEventCount, let hasMore):
                    totalApplied += appliedEventCount
                    if hasMore {
                        await Task.yield()
                    } else {
                        if totalApplied > 0 {
                            await publishRoomTimelineChange()
                        }
                        if !initialCatchUpCompleted {
                            await finishInitialCatchUp(didApplyEvents: totalApplied > 0)
                        }
                        return true
                    }
                }
            }
            if totalApplied > 0 {
                await publishRoomTimelineChange()
            }
            if !initialCatchUpCompleted {
                await finishInitialCatchUp(didApplyEvents: totalApplied > 0)
            }
            return false
        } catch {
            if totalApplied > 0 {
                await publishRoomTimelineChange()
            }
            if !initialCatchUpCompleted {
                await finishInitialCatchUp(didApplyEvents: totalApplied > 0)
            }
            throw error
        }
    }

    private func publishRoomTimelineChange() async {
        await projectionChangeNotifier?.publish(
            .init(
                scopes: [.conversationTimeline, .conversations],
                requiresImmediateRefresh: true,
                roomIDs: [roomID]
            )
        )
    }

    /// 进房缺口超过阈值时，优先尝试 1-RTT 倒序尾部拉取直达最新一屏。
    /// 若服务端尚未支持 `GroupEventTailPull`，静默回退到常规正向拉取。
    private func attemptTailFirstEntryIfNeeded(_ synchronizer: any ActiveHybridGroupSynchronizing) async -> Bool {
        guard let tailSync = synchronizer as? any ActiveHybridGroupTailSynchronizing,
              let checkpoint = try? await dataSource.roomReadCheckpoint(roomID: roomID)
        else { return false }
        let applied = checkpoint.appliedRoomSequence ?? 0
        let isLarge = checkpoint.capacityClass == .large
        let shouldUseTailFirst: Bool
        if let knownHead = checkpoint.knownHead, knownHead > applied {
            shouldUseTailFirst = isLarge || (knownHead - applied > Self.tailFirstLagThreshold)
        } else {
            shouldUseTailFirst = isLarge && applied == 0
        }
        guard shouldUseTailFirst else { return false }
        do {
            guard let result = try await tailSync.synchronizeTailPage(
                roomID: roomID,
                beforeRoomSequence: 0,
                pageSize: Self.initialTimelinePageSize
            ) else { return false }
            if result.appliedEventCount > 0 {
                await publishRoomTimelineChange()
            }
            if !initialCatchUpCompleted {
                await finishInitialCatchUp(didApplyEvents: result.appliedEventCount > 0)
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            // 兼容旧版服务端或瞬态失败：回退到正向顺序拉取。
            return false
        }
    }

    private static func nextOlderGap(in gaps: [RoomEventGap], before sequence: UInt64?) -> RoomEventGap? {
        gaps.filter { $0.endSequence < (sequence ?? .max) }.max { $0.endSequence < $1.endSequence }
    }

    private func hasOlderEventGap(before sequence: UInt64?) async -> Bool {
        guard let tailSync = activeHybridGroupSynchronizer as? any ActiveHybridGroupTailSynchronizing,
              let gaps = try? await tailSync.roomEventGaps(roomID: roomID)
        else { return false }
        return Self.nextOlderGap(in: gaps, before: sequence) != nil
    }

    /// 等待下一次混合大群唤醒或兜底超时。
    ///
    /// 代理唤醒提供常规的前台延迟；计时器只用于恢复丢失的尽力而为唤醒，
    /// 刻意不做成一秒一次的轮询。
    ///
    /// - Parameter synchronizer: 当前混合大群同步实现。
    /// - Returns: 本次唤醒信息；无唤醒时返回 `nil`。
    /// - Throws: 任务取消或同步实现失败时抛出。
    private func nextHybridWakeOrFallback(_ synchronizer: any ActiveHybridGroupSynchronizing) async throws -> ActiveHybridGroupWake? {
        if synchronizer.usesRuntimeRecoveryClock { return try await synchronizer.nextWake() }
        return try await withThrowingTaskGroup(of: ActiveHybridGroupWake?.self) { group in
            group.addTask { try await synchronizer.nextWake() }
            group.addTask {
                try await Task.sleep(for: .seconds(30))
                return nil
            }
            guard let result = try await group.next() else { throw CancellationError() }
            group.cancelAll()
            return result
        }
    }

    private func nextHybridWake(
        _ synchronizer: any ActiveHybridGroupSynchronizing,
        timeout: Duration
    ) async throws -> ActiveHybridGroupWake? {
        guard timeout > .zero else { return nil }
        return try await withThrowingTaskGroup(
            of: ActiveHybridGroupWake?.self
        ) { group in
            group.addTask { try await synchronizer.nextWake() }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return result
        }
    }

    private func waitAfterRealtimeWakeFailure(_ error: any Error) async {
        var seconds = 1
        if case .server(_, true, let retryAfter, _) = error as? RealtimeTransportError {
            seconds = max(seconds, Int(retryAfter))
        }
        do {
            try await Task.sleep(for: .seconds(seconds))
        } catch {
            // The owning detail-view task will exit on cancellation.
        }
    }

    func stopReportingVisibleMessages() {
        visibleRead = nil
    }

    func reportVisibleMessage(_ visible: VisibleConversationMessage) async {
        guard !Task.isCancelled, visible.roomID == roomID, visible.timelineRevision == timelineRevision else { return }
        visibleRead = visible
        await advanceReadLine(visible)
    }

    private func advanceReadLine(_ visible: VisibleConversationMessage) async {
        guard let readReceiptReporter, !Task.isCancelled, visibleRead == visible,
              visible.roomID == roomID, timelineRevision == visible.timelineRevision,
              let message = messages.last(where: { $0.id == visible.messageID }) else { return }
        var target = message.roomSequence
        // Only a matching projected tail proves the events after this row are metadata.
        // A new message can already be in SQLite before its UI refresh starts.
        if message.id == messages.last?.id, newerTimelineBoundary == nil, !isSuppressingInitialTailFollow,
           let checkpoint = try? await dataSource.roomReadCheckpoint(roomID: roomID),
           checkpoint.latestMessageSequence == message.roomSequence,
           let applied = checkpoint.appliedRoomSequence {
            target = max(target, min(applied, checkpoint.knownHead ?? applied))
        }
        guard !Task.isCancelled, visibleRead == visible, timelineRevision == visible.timelineRevision,
              timelineLocationID == nil, target > lastReportedRead else { return }
        do {
            _ = try await readReceiptReporter.recordReadThrough(roomID: roomID, roomSequence: target)
            lastReportedRead = max(lastReportedRead, target)
            if let parsedRoom = try? RoomID(roomID) {
                await DeliveredNotificationReconciler.shared.reconcileRead(
                    roomID: parsedRoom, readThroughSequence: target
                )
            }
        } catch {
            // The next exposure or refresh can retry a failed durable write.
        }
    }

    func sendDraft() async {
        guard case .refreshTimeline = await composer.sendDraft() else { return }
        if isSuppressingInitialTailFollow {
            await acknowledgePendingNewMessages()
            return
        }
        if isBrowsingHistoricalTimeline {
            await returnToLatestTimeline()
        } else {
            await refresh(scopes: .conversationTimeline)
        }
    }

    func copyAttachments(_ message: ConversationMessageItem, to targetRoomID: String) async -> Bool {
        guard !message.isWithdrawn, !message.media.isEmpty,
              let durable = resourceSender else {
            messageActionFeedback = "暂时无法复制附件。"
            return false
        }
        do {
            let source = try MediaMessageLocation(roomID: .init(roomID), messageID: .init(message.id))
            let sources = message.media.map { ResourceImportSource.message(location: source, mediaID: $0.mediaID, variantID: nil) }
            try await durable.copyAttachments(sources: sources, to: .init(targetRoomID))
            showActionNotice("正在复制附件，完成后将自动发送。")
            return true
        } catch is CancellationError { return false }
        catch { messageActionFeedback = "暂时无法复制附件。"; return false }
    }

    func replyPreview(for reference: MessageReplyReference) -> String {
        guard let target = messages.first(where: { $0.id == reference.messageID.rawValue }) else {
            return "原消息不可用"
        }
        return target.text.isEmpty ? "附件" : target.text
    }

    // A file handle reserves one of the account cache's grants independently of
    // the decoder lease. Retain only a small seed for rows not yet displayed.
    @ObservationIgnored private var retainedFileMediaIDs: [MediaID] = []

    private func pruneMediaOutsideWindow() {
        let retained = Set(messages.lazy.filter { !$0.isWithdrawn }.flatMap(\.media).map(\.mediaID))
        for (id, pending) in initialPreviewTasks where !containsMedia(.init(mediaID: id), from: pending.message) {
            initialPreviewTasks.removeValue(forKey: id)?.task.cancel()
        }
        mediaDownloadStates = mediaDownloadStates.filter { retained.contains($0.key) }
        imagePreviewStates = imagePreviewStates.filter { retained.contains($0.key) }
        retainedFileMediaIDs.removeAll { !retained.contains($0) }
        decodedPreviewSizes = decodedPreviewSizes.filter { retained.contains($0.key) }
        initialImagePreviews = initialImagePreviews.filter { retained.contains($0.key) }
        mediaNodes.resetUnavailable(retaining: retained)
    }

    private func retainRecentFile(for mediaID: MediaID) {
        retainedFileMediaIDs.removeAll { $0 == mediaID }
        retainedFileMediaIDs.append(mediaID)
        if retainedFileMediaIDs.count > 32 {
            releaseRowFiles(for: retainedFileMediaIDs[0])
        }
    }

    /// Any still-presented row or viewer owns its own reference. The node pool
    /// holds only weak references, so view teardown also releases those grants.
    func releaseRowFiles(for mediaID: MediaID) {
        retainedFileMediaIDs.removeAll { $0 == mediaID }
        if case .downloaded = mediaDownloadStates[mediaID] { mediaDownloadStates[mediaID] = nil }
        if case .downloaded = imagePreviewStates[mediaID] { imagePreviewStates[mediaID] = nil }
    }

    func mediaDownloadState(for media: MediaReference) -> ConversationMediaDownloadState {
        mediaDownloadStates[media.mediaID] ?? mediaNodes.existing(for: media.mediaID)?.downloadState ?? .notDownloaded
    }

    private func previewState(for mediaID: MediaID) -> ConversationMediaDownloadState? {
        imagePreviewStates[mediaID] ?? mediaNodes.existing(for: mediaID)?.previewState
    }

    /// 返回指定媒体资源的独立 `@Observable` 节点，确保单个媒体下载/预览变化只重绘该槽位。
    func mediaStateNode(for mediaID: MediaID) -> MediaStateNode {
        if let existing = mediaNodes.existing(for: mediaID) { return existing }
        let node = mediaNodes.node(
            for: mediaID,
            downloadState: mediaDownloadStates[mediaID] ?? .notDownloaded,
            previewState: imagePreviewStates[mediaID],
            initialPreview: initialImagePreviews[mediaID]
        )
        node.transfer = activeDownloads[mediaID]
        return node
    }

    /// 返回指定消息多选转发勾选状态的独立 `@Observable` 节点。
    func forwardSelectionNode(for messageID: String) -> ForwardSelectionNode {
        forwardSelectionNodes.node(
            for: messageID,
            isSelected: selectedForwardSources[messageID] != nil
        )
    }

    private func setMediaDownloadState(_ state: ConversationMediaDownloadState, for mediaID: MediaID) {
        mediaDownloadStates[mediaID] = state
        if case .downloaded = state { mediaNodes.existing(for: mediaID)?.needsAuthorization = false }
        if case .downloaded = state { retainRecentFile(for: mediaID) }
        mediaNodes.setDownloadState(state, for: mediaID)
    }

    private func setImagePreviewState(_ state: ConversationMediaDownloadState?, for mediaID: MediaID) {
        imagePreviewStates[mediaID] = state
        if case .downloaded = state { retainRecentFile(for: mediaID) }
        mediaNodes.setPreviewState(state, for: mediaID)
    }

    private func setInitialImagePreview(_ image: SendableImage?, for mediaID: MediaID) {
        initialImagePreviews[mediaID] = image
        mediaNodes.setInitialPreview(image, for: mediaID)
    }

    @ObservationIgnored private(set) var imagePreviewStates: [MediaID: ConversationMediaDownloadState] = [:]
    @ObservationIgnored private var imagePreviewRequestIDs: [MediaID: UUID] = [:]
    @ObservationIgnored private var initialPreviewTasks: [MediaID: (message: ConversationMessageItem, task: Task<Void, Never>)] = [:]

    private func containsMedia(_ media: MediaReference, from message: ConversationMessageItem) -> Bool {
        messages.contains {
            $0.id == message.id && $0.revision == message.revision && !$0.isWithdrawn && $0.media.contains(media)
        }
    }

    /// Navigation may not have started an entry read (for example a deep link).
    /// Join any matching work now, without holding back the message snapshot.
    private func prepareInitialImagePreviews() {
        guard mediaDownloader != nil, mediaThumbnails != nil else { return }
        for message in messages.suffix(8).reversed() where !message.isWithdrawn {
            for media in message.media {
                guard !Task.isCancelled, initialPreviewTasks.count < 4 else { return }
                let id = media.mediaID
                guard previewState(for: id) == nil, initialPreviewTasks[id] == nil,
                      message.mediaPresentations.contains(where: {
                          $0.mediaID == id && [.image, .animatedImage, .video].contains($0.kind)
                      }) else { continue }
                let task = Task<Void, Never>(priority: .userInitiated) { [weak self] in
                    defer { if !Task.isCancelled { self?.initialPreviewTasks[id] = nil } }
                    await self?.readImagePreview(media, from: message, demand: .initial)
                }
                initialPreviewTasks[id] = (message, task)
            }
        }
    }

    func cancelInitialImagePreviews() {
        for pending in initialPreviewTasks.values { pending.task.cancel() }
        initialPreviewTasks.removeAll()
    }

    /// Strict cache-only first snapshot: no authorization request, file read,
    /// decode, shared-flight wait or network operation is admitted here.
    private func seedDecodedImagePreviews(from snapshot: [ConversationMessageItem], generation: Int) async {
        guard let mediaDownloader, let mediaThumbnails else { return }
        var inspected = 0
        for message in snapshot.reversed() where !message.isWithdrawn {
            for media in message.media {
                guard !Task.isCancelled, generation == refreshGeneration, inspected < 8 else { return }
                guard message.mediaPresentations.contains(where: {
                    $0.mediaID == media.mediaID && ($0.kind == .image || $0.kind == .animatedImage || $0.kind == .video)
                }) else { continue }
                inspected += 1
                do {
                    let location = try MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id))
                    // 优先复用大预览与气泡清晰度缓存，兼容旧 320px 缩略图缓存。
                    for size in [MediaImagePreviewSize.large, .thumbnail] {
                        guard let file = try await mediaDownloader.cachedImagePreview(media, message: location, size: size) else { continue }
                        let cachedImage: SendableImage?
                        if let sharp = await mediaThumbnails.cachedThumbnail(fileURL: file.fileURL, maximumPixelSize: Self.bubbleImageMaxPixelSize) {
                            cachedImage = sharp
                        } else {
                            cachedImage = await mediaThumbnails.cachedThumbnail(fileURL: file.fileURL, maximumPixelSize: MediaImagePreviewSize.thumbnail.rawValue)
                        }
                        guard let image = cachedImage else { continue }
                        try Task.checkCancellation()
                        guard generation == refreshGeneration else { return }
                        let cost = image.image.estimatedMemoryBytes
                        guard retainedImagePreviewBytes + cost <= 16 * 1_024 * 1_024 else { return }
                        retainImagePreview(image, for: media.mediaID)
                        setImagePreviewState(.downloaded(file), for: media.mediaID)
                        break
                    }
                } catch is CancellationError { return }
                catch { continue }
            }
        }
    }

    // Owned by this conversation; pending and confirmed rows have different lifetimes.
    @ObservationIgnored private let outgoingPreviews: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 32
        return cache
    }()

    func rememberOutgoingPreview(_ image: PlatformImage, for mediaID: MediaID) {
        let cost = image.estimatedMemoryBytes
        guard cost > 0 else { return }
        outgoingPreviews.setObject(image, forKey: mediaID.rawValue as NSString, cost: cost)
    }

    func outgoingPreview(for mediaID: MediaID) -> PlatformImage? {
        outgoingPreviews.object(forKey: mediaID.rawValue as NSString)
    }

    private var retainedImagePreviewBytes: Int {
        initialImagePreviews.values.reduce(0) { $0 + $1.image.estimatedMemoryBytes }
    }

    // Keep the measured aspect ratio when decoded pixels leave the seed cache.
    // The original's descriptor deliberately omits unverified client dimensions.
    @ObservationIgnored private var decodedPreviewSizes: [MediaID: LocalResourceImageDimensions] = [:]

    func previewDimensions(for mediaID: MediaID) -> LocalResourceImageDimensions? {
        if let measured = decodedPreviewSizes[mediaID] { return measured }
        guard let pixels = outgoingPreview(for: mediaID)?.cgImageCompat else { return nil }
        return try? .init(width: pixels.width, height: pixels.height)
    }

    private func retainImagePreview(_ image: SendableImage, for mediaID: MediaID) {
        if let pixels = image.image.cgImageCompat {
            decodedPreviewSizes[mediaID] = try? .init(width: pixels.width, height: pixels.height)
        }
        let seedBudget = 16 * 1_024 * 1_024
        let cost = image.image.estimatedMemoryBytes
        setInitialImagePreview(nil, for: mediaID)
        while retainedImagePreviewBytes + cost > seedBudget || initialImagePreviews.count >= 32 {
            guard let oldest = initialImagePreviews.keys.first else { break }
            setInitialImagePreview(nil, for: oldest)
        }
        if cost <= seedBudget { setInitialImagePreview(image, for: mediaID) }
    }

    func loadMediaRow(_ media: MediaReference, from message: ConversationMessageItem, presentation: MediaPresentation) async {
        if presentation.canDownsampleLocalOriginal {
            // A local preview miss may already have restored the original.
            await loadImagePreview(media, from: message)
            guard !Task.isCancelled else { return }
            await restoreCachedMedia(media, from: message)
        } else if [.image, .animatedImage, .video].contains(presentation.kind) {
            async let cached: Void = restoreCachedMedia(media, from: message)
            async let preview: Void = loadImagePreview(media, from: message)
            _ = await (cached, preview)
        } else { await restoreCachedMedia(media, from: message) }
    }

    private enum PreviewDemand { case initial, visible, afterInitialRead }

    func loadImagePreview(_ media: MediaReference, from message: ConversationMessageItem) async {
        if let pending = initialPreviewTasks[media.mediaID] {
            await pending.task.value
            guard !pending.task.isCancelled else { return }
            await readImagePreview(media, from: message, demand: .afterInitialRead)
        } else {
            await readImagePreview(media, from: message, demand: .visible)
        }
    }

    private func readImagePreview(_ media: MediaReference, from message: ConversationMessageItem, demand: PreviewDemand) async {
        guard !Task.isCancelled, !message.isWithdrawn, containsMedia(media, from: message),
              let mediaDownloader, let mediaThumbnails else { return }
        if case .downloaded = previewState(for: media.mediaID) { return }
        let localOnly = demand == .initial
        let requestID = UUID()
        imagePreviewRequestIDs[media.mediaID] = requestID
        defer { if imagePreviewRequestIDs[media.mediaID] == requestID { imagePreviewRequestIDs[media.mediaID] = nil } }
        if !localOnly { setImagePreviewState(.downloading, for: media.mediaID) }
        do {
            let location = try MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id))
            let file: DownloadedConversationMedia, image: SendableImage
            if demand != .afterInitialRead,
               let presentation = message.mediaPresentations.first(where: { $0.mediaID == media.mediaID }),
               let local = try await mediaDownloader.localBubblePreview(media, message: location,
                   presentation: presentation, thumbnails: mediaThumbnails) {
                try Task.checkCancellation()
                guard imagePreviewRequestIDs[media.mediaID] == requestID, containsMedia(media, from: message) else { return }
                if local.isOriginal, mediaDownloadState(for: media) == .notDownloaded {
                    setMediaDownloadState(.downloaded(local.file), for: media.mediaID)
                }
                file = local.file
                image = local.image
            } else {
                guard !localOnly, !Task.isCancelled, imagePreviewRequestIDs[media.mediaID] == requestID,
                      containsMedia(media, from: message) else { return }
                do {
                    file = try await mediaDownloader.imagePreview(media, message: location, size: .large)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if ResourceFailure.deniesAccess(error) { throw error }
                    file = try await mediaDownloader.imagePreview(media, message: location, size: .thumbnail)
                }
                try Task.checkCancellation()
                let lease = try await file.borrowFile()
                let decoded = await mediaThumbnails.thumbnail(fileURL: lease.fileURL,
                    maximumPixelSize: Self.bubbleImageMaxPixelSize, priority: .visible)
                await lease.release()
                try Task.checkCancellation()
                guard let decoded else { throw MediaFileAccessError.unavailable }
                image = decoded
            }
            try Task.checkCancellation()
            guard imagePreviewRequestIDs[media.mediaID] == requestID, containsMedia(media, from: message) else { return }
            // Keep only a small seed window; row-owned pixels and the account
            // thumbnail cache handle older rows without retaining the whole history.
            retainImagePreview(image, for: media.mediaID)
            setImagePreviewState(.downloaded(file), for: media.mediaID)
            outgoingPreviews.removeObject(forKey: media.mediaID.rawValue as NSString)
        } catch is CancellationError {
            if !localOnly, imagePreviewRequestIDs[media.mediaID] == requestID { setImagePreviewState(nil, for: media.mediaID) }
        } catch {
            if !Task.isCancelled, imagePreviewRequestIDs[media.mediaID] == requestID, containsMedia(media, from: message) {
                if ResourceFailure.deniesAccess(error) { clearDeniedMedia(media.mediaID) }
                else if !localOnly { setImagePreviewState(.failed, for: media.mediaID) }
            }
        }
    }

    private func clearDeniedMedia(_ mediaID: MediaID) {
        for cover in mediaCovers.values where cover.mediaID == mediaID { cover.invalidate() }
        initialPreviewTasks.removeValue(forKey: mediaID)?.task.cancel()
        imagePreviewRequestIDs[mediaID] = nil
        outgoingPreviews.removeObject(forKey: mediaID.rawValue as NSString)
        setInitialImagePreview(nil, for: mediaID)
        setImagePreviewState(.failed, for: mediaID)
        setMediaDownloadState(.failed, for: mediaID)
        mediaNodes.existing(for: mediaID)?.needsAuthorization = false
    }

    func loadSearchMediaThumbnail(presentation: MediaPresentation, messageID: MessageID) async -> PlatformImage? {
        guard let mediaDownloader, let mediaThumbnails,
              let room = try? RoomID(roomID),
              !Task.isCancelled else { return nil }
        let media = MediaReference(mediaID: presentation.mediaID)
        let location = MediaMessageLocation(roomID: room, messageID: messageID)
        do {
            if let local = try await mediaDownloader.localBubblePreview(media, message: location,
                presentation: presentation, thumbnails: mediaThumbnails) {
                return local.image.image
            }
            try Task.checkCancellation()
            let file = try await mediaDownloader.imagePreview(media, message: location, size: .thumbnail)
            let lease = try await file.borrowFile()
            let thumbnail = await mediaThumbnails.thumbnail(fileURL: lease.fileURL, maximumPixelSize: MediaImagePreviewSize.thumbnail.rawValue)
            await lease.release()
            try Task.checkCancellation()
            return thumbnail?.image
        } catch {
            return nil
        }
    }

    /// Keep the selected thumbnail visible while the viewer upgrades it. A
    /// missing or offline large rendition never triggers an original download.
    func expandedImage(_ media: MediaReference, from message: ConversationMessageItem) async -> PlatformImage? {
        guard !Task.isCancelled, containsMedia(media, from: message), let mediaDownloader, let mediaThumbnails,
              let presentation = message.mediaPresentations.first(where: { $0.mediaID == media.mediaID }) else { return nil }
        do {
            let location = try MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id))
            let image = try await mediaDownloader.expandedPreview(media, message: location, presentation: presentation,
                                                                  thumbnails: mediaThumbnails)
            guard !Task.isCancelled, containsMedia(media, from: message) else { return nil }
            return image?.image
        } catch {
            if !Task.isCancelled, ResourceFailure.deniesAccess(error) { clearDeniedMedia(media.mediaID) }
            return nil
        }
    }

    func imagePreviewUnavailable(_ file: DownloadedConversationMedia) {
        guard previewState(for: file.mediaID) == .downloaded(file) else { return }
        setImagePreviewState(.failed, for: file.mediaID)
        setInitialImagePreview(nil, for: file.mediaID)
    }

    /// The original is never prefetched as a replacement for a failed rendition.
    /// Limit this opt-in fallback to known, bounded image objects.
    static func allowsOriginalWithoutPreview(_ presentation: MediaPresentation) -> Bool {
        (presentation.kind == .image || presentation.kind == .animatedImage)
            && MediaPresentation.previewableOriginalByteCount.contains(presentation.byteCount)
    }

    func originalWithoutPreview(_ media: MediaReference, from message: ConversationMessageItem) async -> PlatformImage? {
        guard let presentation = message.mediaPresentations.first(where: { $0.mediaID == media.mediaID }),
              Self.allowsOriginalWithoutPreview(presentation) else { return nil }
        return await originalImage(media, from: message)
    }

    /// 只检查本机已落盘的原图（零网络请求）：
    /// - 用户此前点击过「查看原件」且本地资源未被清理时，直接返回原图；
    /// - 从未下载或资源已被清理时返回 `nil`，由查看器展示大预览并重新提供「查看原件」入口。
    func cachedOriginalImage(_ media: MediaReference, from message: ConversationMessageItem) async -> PlatformImage? {
        guard !Task.isCancelled, !message.isWithdrawn, containsMedia(media, from: message),
              let mediaDownloader, let mediaThumbnails else { return nil }
        do {
            let location = try MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id))
            guard let image = try await mediaDownloader.localOriginalImage(
                media,
                message: location,
                thumbnails: mediaThumbnails,
                maximumPixelSize: Self.originalImageMaxPixelSize
            ) else {
                if case .downloaded = mediaDownloadState(for: media) {
                    setMediaDownloadState(.notDownloaded, for: media.mediaID)
                }
                return nil
            }
            guard !Task.isCancelled, containsMedia(media, from: message) else { return nil }
            return image.image
        } catch {
            if !Task.isCancelled, ResourceFailure.deniesAccess(error) { clearDeniedMedia(media.mediaID) }
            else if case .downloaded = mediaDownloadState(for: media) {
                setMediaDownloadState(.notDownloaded, for: media.mediaID)
            }
            return nil
        }
    }

    /// 只检查本机已落盘的原件句柄（零网络请求），用于动图或超大原图重开时自动复用。
    func cachedLocalFile(_ media: MediaReference, from message: ConversationMessageItem) async -> DownloadedConversationMedia? {
        guard !Task.isCancelled, !message.isWithdrawn, containsMedia(media, from: message),
              let mediaDownloader else { return nil }
        do {
            let location = try MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id))
            guard let file = try await mediaDownloader.localFile(media, message: location) else {
                if case .downloaded = mediaDownloadState(for: media) {
                    setMediaDownloadState(.notDownloaded, for: media.mediaID)
                }
                return nil
            }
            guard !Task.isCancelled, containsMedia(media, from: message) else { return nil }
            return file
        } catch {
            if !Task.isCancelled, ResourceFailure.deniesAccess(error) { clearDeniedMedia(media.mediaID) }
            else if case .downloaded = mediaDownloadState(for: media) {
                setMediaDownloadState(.notDownloaded, for: media.mediaID)
            }
            return nil
        }
    }

    func originalImage(_ media: MediaReference, from message: ConversationMessageItem) async -> PlatformImage? {
        guard !Task.isCancelled, !message.isWithdrawn, messages.contains(where: {
            $0.id == message.id && $0.revision == message.revision && !$0.isWithdrawn && $0.media.contains(media)
        }) else { return nil }
        await downloadMedia(media, from: message)
        guard case .downloaded(let file) = mediaDownloadState(for: media), let mediaThumbnails else { return nil }
        do {
            let lease = try await file.borrowFile()
            let image = await mediaThumbnails.thumbnail(fileURL: lease.fileURL, maximumPixelSize: Self.originalImageMaxPixelSize)
            await lease.release()
            guard !Task.isCancelled, messages.contains(where: { $0.id == message.id && $0.revision == message.revision && !$0.isWithdrawn && $0.media.contains(media) }) else { return nil }
            return image?.image
        } catch { return nil }
    }

    func restoreCachedMedia(_ media: MediaReference, from message: ConversationMessageItem) async {
        guard !Task.isCancelled, !message.isWithdrawn, containsMedia(media, from: message), let mediaDownloader,
              mediaDownloadState(for: media) == .notDownloaded else { return }
        do {
            let location = try MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id))
            let cached: DownloadedConversationMedia?
            if let presence = try await mediaDownloader.originalAvailability(media, message: location) {
                try Task.checkCancellation()
                guard mediaDownloadState(for: media) == .notDownloaded, containsMedia(media, from: message) else { return }
                mediaNodes.existing(for: media.mediaID)?.needsAuthorization = presence == .needsAuthorization
                guard presence == .authorized else { return }
                cached = try await mediaDownloader.localFile(media, message: location)
            } else {
                cached = try await mediaDownloader.cachedFile(media, message: location)
            }
            try Task.checkCancellation()
            guard let file = cached, mediaDownloadState(for: media) == .notDownloaded, containsMedia(media, from: message) else { return }
            setMediaDownloadState(.downloaded(file), for: media.mediaID)
        } catch {
            // A passive cache lookup never overrides an explicit download or
            // turns an offline/unauthorized cache miss into a failed transfer.
        }
    }

    func mediaFileUnavailable(_ downloaded: DownloadedConversationMedia) {
        guard mediaDownloadState(for: .init(mediaID: downloaded.mediaID)) == .downloaded(downloaded) else { return }
        setMediaDownloadState(.notDownloaded, for: downloaded.mediaID)
        setInitialImagePreview(nil, for: downloaded.mediaID)
        messageActionFeedback = "本地附件已不可用，请重新下载。"
    }

    func localPlaybackFile(_ media: MediaReference, from message: ConversationMessageItem) async throws -> DownloadedConversationMedia? {
        guard containsMedia(media, from: message), let mediaDownloader else {
            throw MediaFileAccessError.unavailable
        }
        let location = try MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id))
        do {
            let file = try await mediaDownloader.localFile(media, message: location)
            guard !Task.isCancelled, containsMedia(media, from: message) else { throw CancellationError() }
            return file
        } catch {
            if ResourceFailure.deniesAccess(error) { clearDeniedMedia(media.mediaID) }
            throw error
        }
    }

    func openPlayback(_ media: MediaReference, from message: ConversationMessageItem) async throws -> ResourcePlaybackSession? {
        guard containsMedia(media, from: message), let mediaDownloader else {
            throw MediaFileAccessError.unavailable
        }
        let location = try MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id))
        do {
            let session = try await mediaDownloader.playback(media, message: location)
            guard !Task.isCancelled, containsMedia(media, from: message) else {
                await session?.close()
                throw CancellationError()
            }
            return session
        } catch {
            if ResourceFailure.deniesAccess(error) { clearDeniedMedia(media.mediaID) }
            throw error
        }
    }

    func downloadMedia(_ media: MediaReference, from message: ConversationMessageItem) async {
        guard !message.isWithdrawn, message.media.contains(media) else { return }
        guard let mediaDownloader else {
            messageActionFeedback = "附件下载暂不可用。"
            return
        }
        guard mediaDownloadState(for: media) != .downloading else { return }
        setMediaDownloadState(.downloading, for: media.mediaID)
        do {
            let location = try MediaMessageLocation(roomID: RoomID(roomID), messageID: MessageID(message.id))
            let downloaded = try await mediaDownloader.download(media, message: location)
            try Task.checkCancellation()
            guard messages.contains(where: { $0.id == message.id && $0.revision == message.revision && !$0.isWithdrawn && $0.media.contains(media) }) else {
                setMediaDownloadState(.notDownloaded, for: media.mediaID)
                return
            }
            setMediaDownloadState(.downloaded(downloaded), for: media.mediaID)
            messageActionFeedback = nil
        } catch is CancellationError {
            setMediaDownloadState(.notDownloaded, for: media.mediaID)
        } catch {
            if ResourceFailure.deniesAccess(error) { clearDeniedMedia(media.mediaID) }
            else { setMediaDownloadState(.failed, for: media.mediaID) }
            messageActionFeedback = ResourceFailure.message(error)
        }
    }

    func canWithdrawMessage(_ message: ConversationMessageItem) -> Bool {
        message.isOutgoing && !message.isWithdrawn && message.revision > 0 && !isMessageActionInFlight(message)
    }

    func isMessageActionInFlight(_ message: ConversationMessageItem) -> Bool {
        messageActions.contains(message.id)
    }

    func withdrawMessage(_ message: ConversationMessageItem) async {
        guard canWithdrawMessage(message) else { return }
        guard beginMessageAction(for: message) else { return }
        defer { finishMessageAction(for: message) }
        guard let messageWithdrawer else {
            messageActionFeedback = "撤回暂不可用。"
            return
        }
        do {
            let outcome = try await messageWithdrawer.withdraw(
                messageID: message.id,
                in: roomID,
                expectedMessageRevision: message.revision
            )
            try Task.checkCancellation()
            switch outcome {
            case .accepted:
                if let parsedMessageID = try? MessageID(message.id) {
                    Task { await DeliveredNotificationReconciler.shared.reconcileWithdrawnMessage(parsedMessageID) }
                }
                messageActionFeedback = nil
                await refresh()
            case .queuedForRetry:
                if let parsedMessageID = try? MessageID(message.id) {
                    Task { await DeliveredNotificationReconciler.shared.reconcileWithdrawnMessage(parsedMessageID) }
                }
                messageActionFeedback = "撤回请求已安全保存，连接恢复后会重试。"
            case .rejected:
                messageActionFeedback = "无法撤回这条消息，请刷新后重试。"
            }
        } catch is CancellationError {
            return
        } catch {
            messageActionFeedback = "无法保存撤回请求。"
        }
    }

    func canEditMessage(_ message: ConversationMessageItem) -> Bool {
        message.isOutgoing && !message.isWithdrawn && message.revision > 0 && !isMessageActionInFlight(message)
    }

    /// 编辑一条消息，并返回编辑器是否可以安全关闭。
    ///
    /// 被拒绝的命令会保留输入文本，便于用户修改或重试。
    ///
    /// - Parameters:
    ///   - message: 目标消息。
    ///   - text: 编辑后的正文。
    /// - Returns: 编辑器可以关闭时为 `true`。
    func editMessage(_ message: ConversationMessageItem, text: String) async -> Bool {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canEditMessage(message), !trimmedText.isEmpty else { return false }
        if let feedback = MessageCommandLimits.standard.messageLengthFeedback(for: trimmedText) {
            messageActionFeedback = feedback
            return false
        }
        guard beginMessageAction(for: message) else { return false }
        defer { finishMessageAction(for: message) }
        guard let messageEditor else {
            messageActionFeedback = "编辑暂不可用。"
            return false
        }
        do {
            let outcome = try await messageEditor.edit(
                messageID: message.id,
                in: roomID,
                expectedMessageRevision: message.revision,
                text: trimmedText
            )
            try Task.checkCancellation()
            switch outcome {
            case .accepted:
                messageActionFeedback = nil
                await refresh()
                return true
            case .queuedForRetry:
                messageActionFeedback = "编辑已安全保存，连接恢复后会重试。"
                return true
            case .rejected(let code):
                messageActionFeedback = code == "REVISION_CONFLICT"
                    ? "这条消息已更新，请查看最新内容后再编辑。"
                    : "无法编辑这条消息，请刷新后重试。"
                return false
            }
        } catch is CancellationError {
            return false
        } catch MessageMutationAdmissionError.confirmationRequired {
            messageActionFeedback = "上次编辑尚未确认，请在会话设置中继续同步。"
            return false
        } catch {
            messageActionFeedback = "无法保存编辑。"
            return false
        }
    }


    func createFavorite(_ message: ConversationMessageItem) async {
        guard !message.isWithdrawn, let favoriteSnapshots else { return }
        do {
            _ = try await favoriteSnapshots.create(roomID: .init(roomID), messageID: .init(message.id), revision: message.revision)
            showActionNotice("已收藏")
        } catch is CancellationError { } catch { messageActionFeedback = "无法保存收藏。" }
    }

    func beginForwardSelection(with message: ConversationMessageItem? = nil) {
        isSelectingMessagesForForward = true
        if let message { toggleForwardSelection(for: message) }
    }

    func endForwardSelection() {
        isSelectingMessagesForForward = false
        selectedForwardSources.removeAll()
        selectedForwardCount = 0
        forwardSelectionNodes.clearAll()
    }

    func toggleForwardSelection(for message: ConversationMessageItem) {
        guard !message.isWithdrawn else { return }
        if selectedForwardSources[message.id] != nil {
            selectedForwardSources.removeValue(forKey: message.id)
            selectedForwardCount = selectedForwardSources.count
            forwardSelectionNodes.setSelected(false, for: message.id)
        } else if selectedForwardSources.count < ForwardMessagesCommand.maximumSourceMessages {
            do {
                let reference = ForwardMessageReference(roomID: try .init(roomID), messageID: try .init(message.id), revision: try .init(message.revision))
                selectedForwardSources[message.id] = .init(reference: reference, roomSequence: message.roomSequence)
                selectedForwardCount = selectedForwardSources.count
                forwardSelectionNodes.setSelected(true, for: message.id)
            } catch {
                messageActionFeedback = "此消息暂不能转发，请刷新后重新选择。"
            }
        } else {
            messageActionFeedback = "一次最多转发 \(ForwardMessagesCommand.maximumSourceMessages) 条消息。"
        }
    }

    func selectedForForward(_ message: ConversationMessageItem) -> Bool {
        selectedForwardSources[message.id] != nil
    }

    /// 转发选中的消息，并返回目标选择页是否可以安全关闭。
    ///
    /// 已排队的命令是持久化的，因此此时离开页面同样是安全的。
    ///
    /// - Parameter targetRoomIDs: 目标房间标识列表。
    /// - Returns: 可以关闭目标选择页时为 `true`。
    func forwardSelectedMessages(to targetRoomIDs: [String]) async -> Bool {
        guard !isForwardingMessages else { return false }
        let sources = selectedForwardSources.values.sorted {
            if $0.roomSequence != $1.roomSequence { return $0.roomSequence < $1.roomSequence }
            return $0.reference.messageID.rawValue < $1.reference.messageID.rawValue
        }.map(\.reference)
        guard !sources.isEmpty else {
            messageActionFeedback = "请选择要转发的消息。"
            return false
        }
        guard !targetRoomIDs.isEmpty else {
            messageActionFeedback = "请选择至少一个目标会话。"
            return false
        }
        guard let messageForwarder else {
            messageActionFeedback = "转发暂不可用。"
            return false
        }
        isForwardingMessages = true
        defer { isForwardingMessages = false }
        do {
            switch try await messageForwarder.forward(sources: sources, targetRoomIDs: targetRoomIDs) {
            case .completed(let succeeded, let failed):
                if failed == 0 {
                    showActionNotice("已转发 \(succeeded) 条消息")
                } else {
                    messageActionFeedback = "已转发 \(succeeded) 条；\(failed) 条未能发送。"
                }
                endForwardSelection()
                await refresh()
                return true
            case .queued:
                showActionNotice("正在转发，可在会话设置中查看进度。")
                endForwardSelection()
                return true
            case .rejected:
                messageActionFeedback = "无法转发所选消息，请检查后重试。"
                return false
            }
        } catch is CancellationError {
            return false
        } catch ForwardPlanAdmissionError.confirmationRequired {
            messageActionFeedback = "上次转发尚未确认，请在会话设置中继续处理。"
            return false
        } catch OperationWorkError.capacityExceeded {
            messageActionFeedback = "待处理任务已达上限，已选择的消息和目标仍保留。"
            return false
        } catch {
            messageActionFeedback = "无法保存转发操作。"
            return false
        }
    }

    private func beginMessageAction(for message: ConversationMessageItem) -> Bool {
        messageActions.begin(message.id)
    }

    private func finishMessageAction(for message: ConversationMessageItem) {
        messageActions.finish(message.id)
    }


}
