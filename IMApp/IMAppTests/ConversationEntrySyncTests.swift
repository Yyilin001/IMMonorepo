import Foundation
import IMClientKit
import IMCore
import Testing
@testable import IMApp

@MainActor
struct ConversationEntrySyncTests {

    private actor MutableEntryDataSource: ConversationDataSource {
        private var messages: [ConversationMessageItem]
        private var checkpoint: ConversationRoomReadCheckpoint
        private let timelineOffset: UInt64
        private(set) var timelineReadCount = 0
        private(set) var lastTimelineLimit: Int?

        init(messages: [ConversationMessageItem], checkpoint: ConversationRoomReadCheckpoint, timelineOffset: UInt64 = 0) {
            self.timelineOffset = timelineOffset
            self.messages = messages
            self.checkpoint = checkpoint
        }

        func setMessages(_ updated: [ConversationMessageItem], applied: UInt64?) {
            messages = updated
            checkpoint = .init(knownHead: checkpoint.knownHead, appliedRoomSequence: applied)
        }

        func allConversationSummaries(for _: String, isArchived _: Bool) async throws -> [ConversationListItem] { [] }
        func conversationSummaryPage(
            for _: String,
            isArchived _: Bool,
            before _: ClientConversationListCursor?,
            limit _: Int
        ) async throws -> ConversationListPage {
            ConversationListPage(items: [], nextCursor: nil)
        }
        func timelineWindow(in _: String, for _: String, around _: String, before _: Int, after _: Int) async throws -> ConversationTimelineLocation { .unavailable }
        func roomLogHistoryIsIncomplete(roomID _: String) async throws -> Bool { false }
        func roomReadCheckpoint(roomID _: String) async throws -> ConversationRoomReadCheckpoint { checkpoint }

        func timelinePage(in _: String, for _: String, before cursor: ConversationTimelineCursor?, limit: Int) async throws -> ConversationTimelinePage {
            timelineReadCount += 1
            lastTimelineLimit = limit
            let candidates = messages.filter { $0.roomSequence - timelineOffset < (cursor?.timelineSequence ?? .max) }
            let items = candidates.suffix(limit).map { ConversationTimelineItem.message($0, timelineSequence: $0.roomSequence - timelineOffset) }
            return ConversationTimelinePage(items: items, olderCursor: candidates.count > limit ? items.first?.cursor : nil)
        }
    }

    private actor GatedCatchUpSynchronizer: ActiveHybridGroupSynchronizing {
        nonisolated let usesRuntimeRecoveryClock = false
        private var pages: [ActiveHybridGroupSyncOutcome]
        private let onPageApplied: @Sendable (Int) async -> Void
        private var gate: CheckedContinuation<Void, Never>?
        private var isBlocked: Bool
        private(set) var pageCalls = 0
        private var wakeWaiter: CheckedContinuation<ActiveHybridGroupWake, Error>?

        init(
            pages: [ActiveHybridGroupSyncOutcome],
            initiallyBlocked: Bool = false,
            onPageApplied: @escaping @Sendable (Int) async -> Void = { _ in }
        ) {
            self.pages = pages
            self.isBlocked = initiallyBlocked
            self.onPageApplied = onPageApplied
        }

        func unblock() {
            isBlocked = false
            gate?.resume()
            gate = nil
        }

        func subscribe(roomID _: String) async throws -> ActiveHybridGroupSubscriptionOutcome {
            .subscribed(highWatermark: 0)
        }

        func synchronizeOnePage(roomID _: String) async throws -> ActiveHybridGroupSyncOutcome {
            if isBlocked {
                await withCheckedContinuation { continuation in
                    gate = continuation
                }
            }
            try Task.checkCancellation()
            pageCalls += 1
            let outcome = pages.isEmpty ? .synchronized(appliedEventCount: 0, hasMore: false) : pages.removeFirst()
            await onPageApplied(pageCalls)
            return outcome
        }

        func applyLiveEvent(_: ActiveHybridGroupWake) async throws -> Bool { false }

        func nextWake() async throws -> ActiveHybridGroupWake {
            try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    wakeWaiter = continuation
                }
            }, onCancel: {
                Task { await self.cancelWake() }
            })
        }

        func unsubscribe(roomID _: String) async {
            cancelWake()
        }

        private func cancelWake() {
            wakeWaiter?.resume(throwing: CancellationError())
            wakeWaiter = nil
        }
    }

    private static func makeStore(
        dataSource: any ConversationDataSource,
        roomID: String,
        notifier: ProjectionChangeNotifier,
        synchronizer: any ActiveHybridGroupSynchronizing
    ) -> ConversationDetailStore {
        ConversationDetailStore(
            environment: .init(
                userID: "current-user",
                projections: .init(dataSource: dataSource),
                runtime: .init(
                    projectionChangeNotifier: notifier,
                    activeHybridGroupSynchronizer: synchronizer
                )
            ),
            context: .init(
                roomID: roomID,
                title: "测试群",
                kind: .group
            )
        )
    }

    private static func makeMessage(seq: UInt64, text: String) -> ConversationMessageItem {
        ConversationMessageItem(
            id: "msg-\(seq)",
            roomSequence: seq,
            revision: 1,
            text: text,
            createdAt: Date(timeIntervalSince1970: Double(seq)),
            isOutgoing: false,
            isWithdrawn: false
        )
    }

    @Test("多页追平仅在整轮结束后触发一次定向刷新，不逐页刷屏")
    func multiPageCatchUpCoalescesNotifications() async throws {
        let oldMsg = Self.makeMessage(seq: 1, text: "旧消息")
        let newMsg = Self.makeMessage(seq: 300, text: "最新消息")
        let source = MutableEntryDataSource(
            messages: [oldMsg],
            checkpoint: .init(knownHead: 300, appliedRoomSequence: 1)
        )
        let notifier = ProjectionChangeNotifier()
        let updates = await notifier.updates(scopes: [.conversationTimeline], roomID: "room-batch")
        var publishedRequests: [ConversationChangeNotifier.Request] = []
        let counterTask = Task {
            for await request in updates {
                publishedRequests.append(request)
            }
        }
        await Task.yield()

        let sync = GatedCatchUpSynchronizer(
            pages: [
                .synchronized(appliedEventCount: 100, hasMore: true),
                .synchronized(appliedEventCount: 100, hasMore: true),
                .synchronized(appliedEventCount: 99, hasMore: false)
            ],
            onPageApplied: { page in
                if page == 3 {
                    await source.setMessages([oldMsg, newMsg], applied: 300)
                }
            }
        )
        let store = Self.makeStore(
            dataSource: source,
            roomID: "room-batch",
            notifier: notifier,
            synchronizer: sync
        )

        let pollTask = Task { await store.pollVisibleHybridGroupEvents() }
        for _ in 0..<200 {
            if await sync.pageCalls == 3 && publishedRequests.contains(where: { $0.roomIDs == ["room-batch"] }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        pollTask.cancel()
        await pollTask.value
        counterTask.cancel()
        await counterTask.value

        let roomScoped = publishedRequests.filter { $0.roomIDs == ["room-batch"] }
        #expect(await sync.pageCalls == 3)
        #expect(roomScoped.count == 1)
    }

    @Test("存在未拉取缺口且在宽限期内追平时，直接展示最新消息不暴露旧消息")
    func entryGateWaitsWithinGraceAndRendersLatestDirectly() async throws {
        let oldMsg = Self.makeMessage(seq: 1, text: "旧消息")
        let latestMsg = Self.makeMessage(seq: 20, text: "最新消息")
        let source = MutableEntryDataSource(
            messages: [oldMsg],
            checkpoint: .init(knownHead: 20, appliedRoomSequence: 1)
        )
        let notifier = ProjectionChangeNotifier()
        let sync = GatedCatchUpSynchronizer(
            pages: [.synchronized(appliedEventCount: 19, hasMore: false)],
            initiallyBlocked: true,
            onPageApplied: { _ in
                await source.setMessages([oldMsg, latestMsg], applied: 20)
            }
        )
        let store = Self.makeStore(
            dataSource: source,
            roomID: "room-gate",
            notifier: notifier,
            synchronizer: sync
        )
        store.initialCatchUpGrace = .milliseconds(500)

        let observeTask = Task { await store.observeProjectionChanges() }
        let pollTask = Task { await store.pollVisibleHybridGroupEvents() }

        // 等待进入门控态，此时界面应仍处于 loading，尚未读取/展示旧消息
        for _ in 0..<100 {
            if store.initialCatchUpState == .waitingForCatchUp { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.initialCatchUpState == .waitingForCatchUp)
        #expect(store.state == .loading)
        #expect(store.messages.isEmpty)

        // 放行同步：应在宽限期内追平并一次性渲染最新消息
        await sync.unblock()
        for _ in 0..<200 {
            if store.state == .loaded && store.messages.last?.id == latestMsg.id { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(store.state == .loaded)
        #expect(store.initialCatchUpState == .ready)
        #expect(store.messages == [oldMsg, latestMsg])
        #expect(store.pendingNewMessagesBannerCount == 0)
        #expect(!store.isSuppressingInitialTailFollow)

        observeTask.cancel()
        pollTask.cancel()
        await observeTask.value
        await pollTask.value
    }

    @Test("大缺口超过宽限期时先锁住旧消息锚点，追平后展示新消息胶囊，点击后再切到最新")
    func largeGapTimeoutLocksOldTimelineAndShowsNewMessagesBanner() async throws {
        let oldMsg = Self.makeMessage(seq: 1, text: "旧消息")
        let newMsg1 = Self.makeMessage(seq: 201, text: "新消息1")
        let newMsg2 = Self.makeMessage(seq: 202, text: "新消息2")
        let source = MutableEntryDataSource(
            messages: [oldMsg],
            checkpoint: .init(knownHead: 202, appliedRoomSequence: 1)
        )
        let notifier = ProjectionChangeNotifier()
        let sync = GatedCatchUpSynchronizer(
            pages: [.synchronized(appliedEventCount: 201, hasMore: false)],
            initiallyBlocked: true,
            onPageApplied: { _ in
                await source.setMessages([newMsg1, newMsg2], applied: 202)
            }
        )
        let store = Self.makeStore(
            dataSource: source,
            roomID: "room-timeout",
            notifier: notifier,
            synchronizer: sync
        )
        store.initialCatchUpGrace = .milliseconds(30)

        let observeTask = Task { await store.observeProjectionChanges() }
        let pollTask = Task { await store.pollVisibleHybridGroupEvents() }

        // 等待宽限期超时，先展示旧消息并锁定锚点
        for _ in 0..<200 {
            if store.state == .loaded && store.initialCatchUpState == .catchingUpInBackground { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.state == .loaded)
        #expect(store.initialCatchUpState == .catchingUpInBackground)
        #expect(store.messages == [oldMsg])
        #expect(store.isSuppressingInitialTailFollow)

        // 放行后台追平：旧时间线必须保持不动，改为弹出新消息胶囊
        await sync.unblock()
        for _ in 0..<200 {
            if store.initialCatchUpState == .ready && store.pendingNewMessagesBannerCount > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.messages == [oldMsg])
        #expect(store.pendingNewMessagesBannerCount == 201)

        // 用户点击胶囊：一次性切到最新消息
        await store.acknowledgePendingNewMessages()
        #expect(store.messages == [newMsg1, newMsg2])
        #expect(store.pendingNewMessagesBannerCount == 0)
        #expect(!store.isSuppressingInitialTailFollow)

        observeTask.cancel()
        pollTask.cancel()
        await observeTask.value
        await pollTask.value
    }

    @Test("超时后立即应用可见行撤回和编辑，仅延迟新尾部", arguments: [0, 1, 100])
    func timedOutEntryAppliesVisibleRevisions(newMessageCount: Int) async throws {
        let old = Self.makeMessage(seq: 1, text: "即将撤回")
        let second = Self.makeMessage(seq: 2, text: "编辑之前")
        let withdrawn = ConversationMessageItem(id: old.id, roomSequence: 1, revision: 2, text: "",
                                                createdAt: old.createdAt, isOutgoing: false, isWithdrawn: true)
        let edited = ConversationMessageItem(id: second.id, roomSequence: 2, revision: 2, text: "已编辑",
                                             createdAt: second.createdAt, isOutgoing: false, isWithdrawn: false)
        let newMessages = (0..<newMessageCount).map { Self.makeMessage(seq: UInt64($0 + 5), text: "新消息") }
        let head = UInt64(newMessageCount + 4)
        let source = MutableEntryDataSource(messages: [old, second],
                                           checkpoint: .init(knownHead: head, appliedRoomSequence: 2))
        let sync = GatedCatchUpSynchronizer(
            pages: [.synchronized(appliedEventCount: 2 + newMessageCount, hasMore: false)],
            onPageApplied: { _ in await source.setMessages([withdrawn, edited] + newMessages, applied: head) }
        )
        let store = Self.makeStore(dataSource: source, roomID: "room-revision", notifier: .init(), synchronizer: sync)
        store.initialCatchUpGrace = .zero
        let observer = Task { await store.observeProjectionChanges() }
        defer { observer.cancel() }
        for _ in 0..<200 {
            if store.isSuppressingInitialTailFollow { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.messages == [old, second])
        #expect(store.isSuppressingInitialTailFollow)
        let poller = Task { await store.pollVisibleHybridGroupEvents() }
        defer { poller.cancel() }
        for _ in 0..<200 {
            if store.initialCatchUpState == .ready && store.messages == [withdrawn, edited] { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.messages == [withdrawn, edited])
        #expect(store.isSuppressingInitialTailFollow == (newMessageCount > 0))
        #expect((store.pendingNewMessagesBannerCount > 0) == (newMessageCount > 0))
        if newMessageCount == 0 {
            let next = Self.makeMessage(seq: 5, text: "后续实时消息")
            await source.setMessages([withdrawn, edited, next], applied: 5)
            await store.refresh(scopes: .conversationTimeline)
            #expect(store.messages.last == next)
        }
    }

    @Test("本地无缓存且超时追平时保持 loading，不闪现暂无消息空态")
    func emptyLocalCacheKeepsLoadingUntilCatchUpCompletes() async throws {
        let latestMsg = Self.makeMessage(seq: 50, text: "首屏消息")
        let source = MutableEntryDataSource(
            messages: [],
            checkpoint: .init(knownHead: 50, appliedRoomSequence: 0)
        )
        let notifier = ProjectionChangeNotifier()
        let sync = GatedCatchUpSynchronizer(
            pages: [.synchronized(appliedEventCount: 50, hasMore: false)],
            initiallyBlocked: true,
            onPageApplied: { _ in
                await source.setMessages([latestMsg], applied: 50)
            }
        )
        let store = Self.makeStore(
            dataSource: source,
            roomID: "room-empty-catchup",
            notifier: notifier,
            synchronizer: sync
        )
        store.initialCatchUpGrace = .milliseconds(30)

        let observeTask = Task { await store.observeProjectionChanges() }
        let pollTask = Task { await store.pollVisibleHybridGroupEvents() }

        for _ in 0..<200 {
            if store.initialCatchUpState == .catchingUpInBackground { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(store.state == .loading)

        await sync.unblock()
        for _ in 0..<200 {
            if store.state == .loaded && store.messages == [latestMsg] { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.state == .loaded)
        #expect(store.messages == [latestMsg])

        observeTask.cancel()
        pollTask.cancel()
        await observeTask.value
        await pollTask.value
    }

    @Test("点击会话瞬间触发进房抢跑预拉取并发布单房间增量刷新")
    func tapPrefetchSynchronizesOnePageAndPublishesRoomScopedUpdate() async throws {
        let source = MutableEntryDataSource(messages: [], checkpoint: .unknown)
        let notifier = ProjectionChangeNotifier()
        let updates = await notifier.updates(scopes: [.conversationTimeline], roomID: "room-prefetch")
        var requests: [ConversationChangeNotifier.Request] = []
        let observer = Task {
            for await req in updates {
                requests.append(req)
            }
        }
        await Task.yield()

        let sync = GatedCatchUpSynchronizer(
            pages: [.synchronized(appliedEventCount: 12, hasMore: false)]
        )
        let listStore = ConversationListStore(
            environment: .init(
                userID: "current-user",
                projections: .init(dataSource: source),
                runtime: .init(
                    projectionChangeNotifier: notifier,
                    activeHybridGroupSynchronizer: sync
                )
            )
        )

        listStore.prefetchRoomOnEntry(roomID: "room-prefetch")
        for _ in 0..<200 {
            if await sync.pageCalls == 1 && requests.contains(where: { $0.roomIDs == ["room-prefetch"] }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        observer.cancel()
        await observer.value

        #expect(await sync.pageCalls == 1)
        #expect(requests.contains(where: { $0.roomIDs == ["room-prefetch"] }))
    }

    private actor EntryImageReader: ConversationMediaDownloading {
        private(set) var started: [MediaMessageLocation] = []
        private(set) var cancelled: [MediaMessageLocation] = []

        func cachedFile(_ media: MediaReference, message: MediaMessageLocation?) -> DownloadedConversationMedia? { nil }
        func borrowCached(_ media: MediaReference, message: MediaMessageLocation?) -> ConversationMediaFileLease? { nil }

        func localBubblePreview(_ media: MediaReference, message: MediaMessageLocation, presentation: MediaPresentation,
                                thumbnails: LocalMediaThumbnailCache) async throws -> ConversationBubblePreview? {
            #expect(media.mediaID == presentation.mediaID)
            started.append(message)
            do { try await Task.sleep(for: .seconds(10)) }
            catch {
                if Task.isCancelled { cancelled.append(message) }
                throw error
            }
            return nil
        }

        func download(_ media: MediaReference, message: MediaMessageLocation?) throws -> DownloadedConversationMedia {
            Issue.record("点击会话不能发起原件下载")
            throw MediaFileAccessError.unavailable
        }

        func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) throws -> DownloadedConversationMedia {
            Issue.record("进房预读只允许使用本地图片")
            throw MediaFileAccessError.unavailable
        }

        func waitFor(startCount: Int, cancelCount: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while started.count < startCount || cancelled.count < cancelCount {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    @Test("点击会话即预读最近的本机图片，切换、定位消息和退出都会取消不再需要的预读")
    func tapPreparesLocalImagesWithoutWaitingForSyncOrOpeningTheDetail() async throws {
        let messages: [ConversationMessageItem] = try (1...10).map { index in
            let media = MediaReference(mediaID: .init(uuid: UUID()))
            let file = index == 9
            let presentation = try MediaPresentation(mediaID: media.mediaID, kind: file ? .file : .image,
                contentType: file ? "application/octet-stream" : "image/png", byteCount: 32)
            return .init(id: MessageID(uuid: UUID()).rawValue, roomSequence: UInt64(index), revision: 1,
                         text: "", media: [media], mediaPresentations: [presentation],
                         createdAt: .now, isOutgoing: false, isWithdrawn: index == 10)
        }
        let source = MutableEntryDataSource(messages: messages, checkpoint: .unknown)
        let reader = EntryImageReader(), cache = LocalMediaThumbnailCache(directories: [])
        let first = RoomID(uuid: UUID()), second = RoomID(uuid: UUID())
        let list = ConversationListStore(environment: .init(userID: UserID(uuid: UUID()).rawValue,
            projections: .init(dataSource: source), media: .init(downloader: reader, thumbnails: cache)))
        list.prefetchRoomOnEntry(roomID: first.rawValue)
        list.prefetchRoomOnEntry(roomID: first.rawValue)
        try await reader.waitFor(startCount: 4, cancelCount: 0)
        #expect(await source.timelineReadCount == 1)
        #expect(await source.lastTimelineLimit == 8)
        let requests = await reader.started
        #expect(Set(requests.map(\.messageID.rawValue)) == Set(messages[4...7].map(\.id)))
        #expect(requests.allSatisfy { $0.roomID == first })

        list.prefetchRoomOnEntry(roomID: second.rawValue)
        list.cancelEntryImages(in: first)
        try await reader.waitFor(startCount: 8, cancelCount: 4)
        #expect(await reader.cancelled.allSatisfy { $0.roomID == first })
        list.prefetchRoomOnEntry(roomID: first.rawValue, focusedMessageID: .init(uuid: UUID()))
        try await reader.waitFor(startCount: 8, cancelCount: 8)
        #expect(await source.timelineReadCount == 2)
        list.prefetchRoomOnEntry(roomID: first.rawValue)
        try await reader.waitFor(startCount: 12, cancelCount: 8)
        list.cancelEntryImages(in: first)
        try await reader.waitFor(startCount: 12, cancelCount: 12)
        #expect(await reader.started.count == 12)
        #expect(await source.timelineReadCount == 3)
        await cache.close()
    }

    private actor TailFirstFakeSynchronizer: ActiveHybridGroupTailSynchronizing {
        nonisolated let usesRuntimeRecoveryClock = false
        private let failTailWithUnsupported: Bool
        private var gaps: [RoomEventGap]
        private let onTailPull: @Sendable (UInt64) async -> Int
        private(set) var tailPullCalls: [UInt64] = []
        private(set) var forwardPullCalls = 0
        private var wakeWaiter: CheckedContinuation<ActiveHybridGroupWake, Error>?

        init(
            failTailWithUnsupported: Bool = false,
            gaps: [RoomEventGap] = [],
            onTailPull: @escaping @Sendable (UInt64) async -> Int = { _ in 0 }
        ) {
            self.failTailWithUnsupported = failTailWithUnsupported
            self.gaps = gaps
            self.onTailPull = onTailPull
        }

        func subscribe(roomID _: String) async throws -> ActiveHybridGroupSubscriptionOutcome {
            .subscribed(highWatermark: 0)
        }

        func synchronizeOnePage(roomID _: String) async throws -> ActiveHybridGroupSyncOutcome {
            forwardPullCalls += 1
            return .synchronized(appliedEventCount: 1, hasMore: false)
        }

        func synchronizeTailPage(
            roomID _: String,
            beforeRoomSequence: UInt64,
            pageSize _: Int
        ) async throws -> GroupEventTailApplyResult? {
            tailPullCalls.append(beforeRoomSequence)
            if failTailWithUnsupported {
                throw RealtimeTransportError.server(code: "INVALID_ARGUMENT", retryable: false, retryAfterSeconds: 0, currentRevision: nil)
            }
            let applied = await onTailPull(beforeRoomSequence)
            if beforeRoomSequence > 0 {
                gaps.removeAll()
            }
            return GroupEventTailApplyResult(
                appliedEventCount: applied,
                remainingGaps: gaps,
                appliedContinuousCursor: 10,
                tailAppliedCursor: 5000,
                historyIncomplete: false
            )
        }

        func roomEventGaps(roomID _: String) async throws -> [RoomEventGap] { gaps }
        func applyLiveEvent(_: ActiveHybridGroupWake) async throws -> Bool { false }

        func nextWake() async throws -> ActiveHybridGroupWake {
            try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    wakeWaiter = continuation
                }
            }, onCancel: { Task { await self.cancelWake() } })
        }

        func unsubscribe(roomID _: String) async { cancelWake() }
        private func cancelWake() {
            wakeWaiter?.resume(throwing: CancellationError())
            wakeWaiter = nil
        }
    }

    @Test("旧缓存非空时先补最近一段缺口，失败保留当前窗口和重试入口")
    func olderCachedPageNeverSkipsMissingEvents() async {
        let previous = (1...10).map { Self.makeMessage(seq: UInt64($0), text: "旧缓存") }
        let current = (251...330).map { Self.makeMessage(seq: UInt64($0), text: "尾页") }
        let middle = (171...250).map { Self.makeMessage(seq: UInt64($0), text: "历史") }
        for shouldFail in [true, false] {
            let source = MutableEntryDataSource(messages: previous + current, checkpoint: .unknown)
            let sync = TailFirstFakeSynchronizer(failTailWithUnsupported: shouldFail, gaps: [.init(startSequence: 11, endSequence: 250)]) { _ in
                await source.setMessages(previous + middle + current, applied: 10)
                return 80
            }
            let store = Self.makeStore(dataSource: source, roomID: "history-gap", notifier: .init(), synchronizer: sync)
            await store.refresh()
            await store.loadOlderTimeline()
            #expect(await sync.tailPullCalls == [251])
            #expect(store.messages == (shouldFail ? current : middle + current))
            #expect(store.olderTimelineLoadFailed == shouldFail)
            #expect(store.canLoadOlderTimeline)
        }
    }

    @Test("时间线排序号小于缺口起点仍按房间事件序号倒拉")
    func historyGapUsesRoomSequenceInsteadOfTimelineOrder() async {
        let tail = Self.makeMessage(seq: 251, text: "尾部")
        let next = Self.makeMessage(seq: 250, text: "前一条")
        let source = MutableEntryDataSource(messages: [tail], checkpoint: .unknown, timelineOffset: 248)
        let sync = TailFirstFakeSynchronizer(gaps: [.init(startSequence: 11, endSequence: 250)]) { _ in
            await source.setMessages([next, tail], applied: 10)
            return 1
        }
        let store = Self.makeStore(dataSource: source, roomID: "history-offset", notifier: .init(), synchronizer: sync)
        await store.refresh()
        #expect(store.canLoadOlderTimeline)
        await store.loadOlderTimeline()
        #expect(await sync.tailPullCalls == [251])
        #expect(store.messages == [next, tail])
    }

    @Test("超大缺口优先走 1-RTT Tail-First 倒序首屏，无需正向逐页拉取")
    func hugeLagUsesSingleRTTTailFirstPull() async throws {
        let latest = Self.makeMessage(seq: 5000, text: "最新尾部消息")
        let source = MutableEntryDataSource(
            messages: [Self.makeMessage(seq: 10, text: "旧消息")],
            checkpoint: .init(knownHead: 5000, appliedRoomSequence: 10)
        )
        let notifier = ProjectionChangeNotifier()
        let sync = TailFirstFakeSynchronizer(
            gaps: [RoomEventGap(startSequence: 11, endSequence: 4920)],
            onTailPull: { before in
                if before == 0 {
                    await source.setMessages([latest], applied: 5000)
                    return 80
                }
                return 0
            }
        )
        let store = Self.makeStore(
            dataSource: source,
            roomID: "room-tail-first",
            notifier: notifier,
            synchronizer: sync
        )

        let observeTask = Task { await store.observeProjectionChanges() }
        let pollTask = Task { await store.pollVisibleHybridGroupEvents() }

        for _ in 0..<200 {
            if store.state == .loaded && store.messages == [latest] { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(await sync.tailPullCalls == [0])
        #expect(await sync.forwardPullCalls == 0)
        #expect(store.messages == [latest])
        #expect(store.canLoadOlderTimeline == true)

        observeTask.cancel()
        pollTask.cancel()
        await observeTask.value
        await pollTask.value
    }

    @Test("旧版服务端不支持 Tail-First 时自动静默回退到正向游标拉取")
    func unsupportedTailFirstFallsBackToForwardPull() async throws {
        let source = MutableEntryDataSource(
            messages: [],
            checkpoint: .init(knownHead: 5000, appliedRoomSequence: 10)
        )
        let notifier = ProjectionChangeNotifier()
        let sync = TailFirstFakeSynchronizer(failTailWithUnsupported: true)
        let store = Self.makeStore(
            dataSource: source,
            roomID: "room-tail-fallback",
            notifier: notifier,
            synchronizer: sync
        )

        let pollTask = Task { await store.pollVisibleHybridGroupEvents() }
        for _ in 0..<200 {
            if await sync.forwardPullCalls >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        pollTask.cancel()
        await pollTask.value

        #expect(await sync.tailPullCalls == [0])
        #expect(await sync.forwardPullCalls >= 1)
    }

    private actor PaginatedHistoryDataSource: ConversationDataSource {
        private let items: [ConversationTimelineItem]

        init(count: Int) {
            self.items = (1...count).map { seq in
                let msg = ConversationMessageItem(
                    id: "hist-\(seq)",
                    roomSequence: UInt64(seq),
                    revision: 1,
                    text: "消息 \(seq)",
                    createdAt: Date(timeIntervalSince1970: Double(seq)),
                    isOutgoing: false,
                    isWithdrawn: false
                )
                return ConversationTimelineItem.message(msg, timelineSequence: UInt64(seq))
            }
        }

        func allConversationSummaries(for _: String, isArchived _: Bool) async throws -> [ConversationListItem] { [] }
        func conversationSummaryPage(for _: String, isArchived _: Bool, before _: ClientConversationListCursor?, limit _: Int) async throws -> ConversationListPage {
            .init(items: [], nextCursor: nil)
        }
        func roomLogHistoryIsIncomplete(roomID _: String) async throws -> Bool { false }
        func roomReadCheckpoint(roomID _: String) async throws -> ConversationRoomReadCheckpoint { .unknown }

        func timelinePage(in _: String, for _: String, before cursor: ConversationTimelineCursor?, limit: Int) async throws -> ConversationTimelinePage {
            let filtered: [ConversationTimelineItem]
            if let cursor {
                filtered = items.filter { $0.cursor.timelineSequence < cursor.timelineSequence }
            } else {
                filtered = items
            }
            let slice = Array(filtered.suffix(limit))
            let olderCursor = filtered.count > slice.count ? slice.first?.cursor : nil
            return ConversationTimelinePage(items: slice, olderCursor: olderCursor)
        }

        func timelineWindow(in _: String, for _: String, around messageID: String, before: Int, after: Int) async throws -> ConversationTimelineLocation {
            guard let index = items.firstIndex(where: {
                if case .message(let msg, _) = $0 { return msg.id == messageID }
                return false
            }) else { return .unavailable }
            let start = max(0, index - before)
            let end = min(items.count - 1, index + after)
            let slice = Array(items[start...end])
            let olderCursor = start > 0 ? slice.first?.cursor : nil
            let newerBoundary = end < items.count - 1 ? items[end + 1].cursor : nil
            return .found(page: ConversationTimelinePage(items: slice, olderCursor: olderCursor), newerBoundary: newerBoundary)
        }
    }

    @Test("双向滑动窗口：向上翻越 800 条进入历史态后，向下 loadNewerTimeline 自动衔接回最新尾部")
    func bidirectionalTimelineWindowAutoLoadsNewerBackToLatest() async throws {
        let source = PaginatedHistoryDataSource(count: 920)
        let store = ConversationDetailStore(
            environment: .init(userID: "current-user", projections: .init(dataSource: source)),
            context: .init(roomID: "room-bidir", title: "长历史", kind: .group)
        )

        await store.refresh()
        #expect(store.timeline.count == 80)
        #expect(!store.isBrowsingHistoricalTimeline)
        #expect(!store.canLoadNewerTimeline)

        // 连续向上加载 10 页（超过 800 条窗口上限），触发尾部裁剪进入历史模式
        for _ in 0..<10 {
            await store.loadOlderTimeline()
        }
        #expect(store.timeline.count == 800)
        #expect(store.isBrowsingHistoricalTimeline)
        #expect(store.canLoadNewerTimeline)
        let tailSeqBeforeNewer = store.messages.last?.roomSequence ?? 0
        #expect(tailSeqBeforeNewer < 920)

        // 向下自动加载较新历史，直至重新衔接回最新第 920 条
        var steps = 0
        while store.canLoadNewerTimeline && steps < 5 {
            await store.loadNewerTimeline()
            steps += 1
        }
        #expect(!store.isBrowsingHistoricalTimeline)
        #expect(!store.canLoadNewerTimeline)
        #expect(store.messages.last?.roomSequence == 920)
        #expect(store.timeline.count == 800)
        #expect(store.canLoadOlderTimeline)
    }

    private final class ObservationFlag: @unchecked Sendable {
        var fired = false
    }

    @Test("单条消息内容变更不触发 rowIDs 观察失效，仅更新对应 MessageRowNode 且支持弱引用自动回收")
    func singleMessageContentEditIsolatesObservationToOneNode() {
        let presentation = MessageTimelinePresentation()
        let msg1 = Self.makeMessage(seq: 1, text: "第一条")
        let msg2 = Self.makeMessage(seq: 2, text: "第二条")
        let initial: [MessageTimelineRow] = [
            .committed(.message(msg1, timelineSequence: 1)),
            .committed(.message(msg2, timelineSequence: 2))
        ]
        presentation.publish(initial)

        var node1: MessageRowNode? = presentation.rowNode(for: initial[0].id)
        let node2 = presentation.rowNode(for: initial[1].id)
        #expect(node1 != nil && node2 != nil)
        #expect(presentation.rowNodes.liveNodeCount == 2)

        let rowIDsInvalidated = ObservationFlag()
        let node1Invalidated = ObservationFlag()
        let node2Invalidated = ObservationFlag()
        withObservationTracking { _ = presentation.rowIDs } onChange: { rowIDsInvalidated.fired = true }
        withObservationTracking { _ = node1?.row } onChange: { node1Invalidated.fired = true }
        withObservationTracking { _ = node2?.row } onChange: { node2Invalidated.fired = true }

        // 仅修改 msg-1 正文（模拟编辑/撤回/reaction），ID 顺序不变
        let editedMsg1 = ConversationMessageItem(
            id: msg1.id, roomSequence: 1, revision: 2, text: "第一条（已编辑）",
            createdAt: msg1.createdAt, isOutgoing: false, isWithdrawn: false
        )
        presentation.publish([
            .committed(.message(editedMsg1, timelineSequence: 1)),
            .committed(.message(msg2, timelineSequence: 2))
        ])

        #expect(!rowIDsInvalidated.fired)
        #expect(node1Invalidated.fired)
        #expect(!node2Invalidated.fired)

        // 释放 node1 后弱引用池自动回收
        node1 = nil
        #expect(presentation.rowNodes.liveNodeCount == 1)
    }

    @Test("单条媒体状态与多选转发勾选状态按节点隔离，不影响其他消息行")
    func mediaAndForwardSelectionNodesIsolateObservation() throws {
        let roomUUID = UUID().uuidString.lowercased()
        let msg1 = ConversationMessageItem(
            id: UUID().uuidString.lowercased(), roomSequence: 1, revision: 1, text: "消息A",
            createdAt: Date(timeIntervalSince1970: 1), isOutgoing: false, isWithdrawn: false
        )
        let msg2 = ConversationMessageItem(
            id: UUID().uuidString.lowercased(), roomSequence: 2, revision: 1, text: "消息B",
            createdAt: Date(timeIntervalSince1970: 2), isOutgoing: false, isWithdrawn: false
        )
        let source = MutableEntryDataSource(messages: [msg1, msg2], checkpoint: .unknown)
        let store = ConversationDetailStore(
            environment: .init(userID: "current-user", projections: .init(dataSource: source)),
            context: .init(roomID: roomUUID, title: "测试", kind: .group)
        )

        let selNode1 = store.forwardSelectionNode(for: msg1.id)
        let selNode2 = store.forwardSelectionNode(for: msg2.id)
        let sel1Changed = ObservationFlag()
        let sel2Changed = ObservationFlag()
        let countChanged = ObservationFlag()
        withObservationTracking { _ = selNode1.isSelected } onChange: { sel1Changed.fired = true }
        withObservationTracking { _ = selNode2.isSelected } onChange: { sel2Changed.fired = true }
        withObservationTracking { _ = store.selectedForwardCount } onChange: { countChanged.fired = true }

        store.beginForwardSelection(with: msg1)
        #expect(sel1Changed.fired)
        #expect(!sel2Changed.fired)
        #expect(countChanged.fired)
        #expect(selNode1.isSelected)
        #expect(!selNode2.isSelected)
        #expect(store.selectedForwardCount == 1)

        store.endForwardSelection()
        #expect(!selNode1.isSelected)
        #expect(store.selectedForwardCount == 0)

        let mediaA = try MediaID("00000000-0000-0000-0000-000000000701")
        let mediaB = try MediaID("00000000-0000-0000-0000-000000000702")
        let nodeA = store.mediaStateNode(for: mediaA)
        let nodeB = store.mediaStateNode(for: mediaB)
        let mediaAChanged = ObservationFlag()
        let mediaBChanged = ObservationFlag()
        withObservationTracking { _ = nodeA.downloadState } onChange: { mediaAChanged.fired = true }
        withObservationTracking { _ = nodeB.downloadState } onChange: { mediaBChanged.fired = true }

        nodeA.downloadState = .downloading
        #expect(mediaAChanged.fired)
        #expect(!mediaBChanged.fired)
    }
}
