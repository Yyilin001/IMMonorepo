import Foundation
import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
import Testing
@testable import IMApp

@MainActor
@Suite("search continuation ownership", .timeLimit(.minutes(1)))
struct ConversationSearchConcurrencyTests {
    @Test("长消息展示命中片段，强调原文的全角字符")
    func matchingExcerptPreservesSourceText() {
        let body = String(repeating: "历史消息。", count: 50) + "\n👩🏽‍💻 ＡＢＣ"
        var result = MessageSearchHit(messageID: .init(uuid: UUID()), roomID: .init(uuid: UUID()),
            roomSequence: 1, senderUserID: .init(uuid: UUID()), text: body, createdAt: .distantPast)
        result.matchRanges = [(body as NSString).range(of: "ＡＢＣ")]
        let excerpt = MessageSearchView.highlightedBody(result)
        #expect(String(excerpt.characters) == "…👩🏽‍💻 ＡＢＣ")
        let emphasized = excerpt.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
        #expect(emphasized.map { String(excerpt[$0.range].characters) } == ["ＡＢＣ"])
    }

    @Test("房间及全局链接搜索跨过空首批，后续空批保留继续加载入口", arguments: [true, false])
    func emptySearchPagesRetainContinuation(inRoom: Bool) async {
        let match = hit("https://example.com/query")
        let client = SearchPageBarrier(first: hit("candidate"), emptyFirstPage: true)
        let store = ConversationSearchStore(searcher: client, scope: inRoom ? .room(match.roomID) : .allMessages)
        store.query = "query"
        store.contentFilter = .link
        let search = Task { await store.search(debounce: false) }
        await client.waitForPage()
        #expect(store.hits.isEmpty && !store.hasNoResults)
        let next = MessageSearchCursor(storage: .global(createdAt: match.createdAt, messageID: match.messageID),
                                       context: testSearchContext("query"), watermark: 1)
        await client.finishPage(.init(hits: [], nextCursor: next))
        await search.value
        #expect(store.hits.isEmpty && !store.hasNoResults && store.canLoadMore)
        #expect(await client.pageCalls == 1)
        let load = Task { await store.loadMore() }
        await client.waitForPage()
        await client.finishPage(.init(hits: [match], nextCursor: nil))
        await load.value
        #expect(store.hits == [match])
        #expect(store.roomGroups.first?.latestHit == match)
        #expect(!store.hasNoResults && !store.canLoadMore)
    }

    @Test("空首批后的分页中断支持重试，游标耗尽才显示空态")
    func emptySearchPageFailureCanRetry() async {
        let client = SearchPageBarrier(first: hit("candidate"), emptyFirstPage: true)
        let store = ConversationSearchStore(searcher: client)
        store.query = "query"
        let search = Task { await store.search(debounce: false) }
        await client.waitForPage()
        await client.failPage(URLError(.cannotOpenFile))
        await search.value
        #expect(store.paginationFailure == .unavailable && !store.hasNoResults)
        let retry = Task { await store.loadMore() }
        await client.waitForPage()
        await client.finishPage(.init(hits: [], nextCursor: nil))
        await retry.value
        #expect(store.hasNoResults)
    }

    @Test("重复加载只发一页并按消息 ID 去重")
    func paginationIsSingleFlightAndDeduplicated() async throws {
        let first = hit("first"), second = hit("second")
        let client = SearchPageBarrier(first: first)
        let store = ConversationSearchStore(searcher: client)
        store.query = "query"
        await store.search()
        let load = Task { await store.loadMore() }
        await client.waitForPage()
        #expect(store.isLoadingMore)
        for _ in 0..<19 { await store.loadMore() }
        #expect(await client.pageCalls == 1)
        await client.finishPage(.init(hits: [first, second, second], nextCursor: nil))
        await load.value
        #expect(store.hits.map(\.messageID) == [first.messageID, second.messageID])
        #expect(!store.canLoadMore)
        #expect(!store.isLoadingMore)
    }

    @Test("新搜索开始后旧分页不能追加结果或修改当前加载状态")
    func oldPageCannotPublishIntoNewQuery() async throws {
        let first = hit("first"), old = hit("old page")
        let client = SearchPageBarrier(first: first)
        let store = ConversationSearchStore(searcher: client)
        store.query = "query"
        await store.search()
        let load = Task { await store.loadMore() }
        await client.waitForPage()
        store.query = "new query"
        await store.search()
        await client.finishPage(.init(hits: [old], nextCursor: nil))
        await load.value
        #expect(store.hits.map(\.messageID) == [first.messageID])
        #expect(store.canLoadMore)
        #expect(store.state == .loaded)
    }

    @Test("筛选名称只选择完整权限上下文，不返回缓存文案或猜测未知房间")
    func senderFilterUsesScopedLookup() async throws {
        let client = SearchPageBarrier(first: hit("first"))
        let actor = UserID(uuid: UUID()), peer = UserID(uuid: UUID()), stranger = UserID(uuid: UUID())
        let group = RoomID(uuid: UUID()), direct = RoomID(uuid: UUID()), unknown = RoomID(uuid: UUID())
        let store = ConversationSearchStore(searcher: client, actorUserID: actor)
        await client.setContext(.group(title: "Group"), for: group)
        await client.setContext(.direct(peerUserID: peer), for: direct)
        for (user, room, expected) in [
            (peer, group, ProfileViewLookupKey(userID: peer, context: .room(group))),
            (peer, direct, .init(userID: peer, context: .room(direct))),
            (actor, direct, .init(userID: actor, context: .room(direct)))
        ] {
            store.filterToSender(user, in: room)
            #expect(store.senderPresentationKey == nil)
            await store.refreshSenderPresentationContext()
            #expect(store.senderPresentationKey == expected)
        }
        for (user, room) in [(stranger, direct), (peer, unknown)] {
            store.filterToSender(user, in: room)
            await store.refreshSenderPresentationContext()
            #expect(store.senderPresentationKey == nil)
        }
        store.clearSenderFilter()
        #expect(store.senderFilter == nil && store.senderPresentationKey == nil)
        let scoped = ConversationSearchStore(searcher: client, scope: .room(group), actorUserID: actor)
        scoped.filterToSender(peer, in: direct)
        await scoped.refreshSenderPresentationContext()
        #expect(scoped.senderPresentationKey == .init(userID: peer, context: .room(group)))
    }

    @Test("迟到的资料路由查询不能跨越筛选替换和重新选择", arguments: [false, true])
    func staleSenderContext(clears: Bool) async throws {
        let client = SearchPageBarrier(first: hit("first")), peer = UserID(uuid: UUID())
        let room = RoomID(uuid: UUID()), other = RoomID(uuid: UUID())
        let store = ConversationSearchStore(searcher: client)
        await client.pauseNextContext()
        store.filterToSender(peer, in: room)
        let old = Task { await store.refreshSenderPresentationContext() }
        await client.waitForContext()
        store.filterToSender(peer, in: other)
        if clears { store.clearSenderFilter() }
        else {
            await client.setContext(.direct(peerUserID: peer), for: room)
            store.filterToSender(peer, in: room)
            await store.refreshSenderPresentationContext()
        }
        await client.finishContext(.group(title: "Old group"))
        await old.value
        #expect(store.senderPresentationKey == (clears ? nil : .init(userID: peer, context: .room(room))))
    }

    @Test("索引 ready 自动重查，也接收订阅前已完成的初值", arguments: [false, true])
    func indexCompletionRefreshesCurrentQuery(completesBeforeObservation: Bool) async throws {
        let expected = hit("indexed result")
        let client = IndexStateSearchClient(hit: expected)
        let store = ConversationSearchStore(searcher: client)
        store.query = "indexed"
        await store.search()
        #expect(store.state == .indexing)
        if completesBeforeObservation { await client.makeReady() }
        let observer = Task { await store.observeIndexState() }
        await client.waitForSubscription()
        if !completesBeforeObservation { await client.makeReady() }
        await client.finishUpdates()
        await observer.value
        #expect(store.state == .loaded)
        #expect(store.hits.map(\.messageID) == [expected.messageID])
    }

    @Test("只按成员筛选会查询，并在索引就绪后自动刷新")
    func senderOnlySearchRefreshesWhenIndexBecomesReady() async throws {
        let expected = hit("member message")
        let client = IndexStateSearchClient(hit: expected)
        let store = ConversationSearchStore(searcher: client, scope: .room(expected.roomID))
        store.filterToSender(expected.senderUserID)
        await store.search()
        #expect(store.state == .indexing)
        let observer = Task { await store.observeIndexState() }
        await client.waitForSubscription()
        await client.makeReady()
        await client.finishUpdates()
        await observer.value
        #expect(store.state == .loaded)
        #expect(store.hits == [expected])
        let request = try #require(await client.lastRequest)
        #expect(request.query.isEmpty && request.contentFilter == .all)
        #expect(request.senderUserID == expected.senderUserID)
        #expect(request.scope == .room(expected.roomID))
        store.clearSenderFilter()
        await store.search()
        #expect(store.state == .idle && store.hits.isEmpty)
    }

    @Test("重复游标停止分页，不发布该页，也不再发相同请求")
    func stalledCursorStopsPagination() async throws {
        let first = hit("first"), inconsistent = hit("inconsistent page")
        let client = SearchPageBarrier(first: first)
        let store = ConversationSearchStore(searcher: client)
        store.query = "query"
        await store.search()
        let loading = Task { await store.loadMore() }
        await client.waitForPage()
        let original = MessageSearchCursor(storage: .global(createdAt: first.createdAt, messageID: first.messageID), context: testSearchContext("query"), watermark: 1)
        await client.finishPage(.init(hits: [inconsistent], nextCursor: original))
        await loading.value
        #expect(store.state == .loaded)
        #expect(store.paginationFailure == .invalidContinuation)
        #expect(!store.canLoadMore && !store.isLoadingMore)
        #expect(store.hits == [first])
        await store.loadMore()
        #expect(await client.pageCalls == 1)
    }

    @Test("取消分页不提交迟到结果，并释放本页以允许再次加载")
    func cancelledPageCanBeRetried() async throws {
        let first = hit("first"), second = hit("second")
        let client = SearchPageBarrier(first: first)
        let store = ConversationSearchStore(searcher: client)
        store.query = "query"
        await store.search()
        let cancelled = Task { await store.loadMore() }
        await client.waitForPage()
        cancelled.cancel()
        await client.finishPage(.init(hits: [second], nextCursor: nil))
        await cancelled.value
        #expect(store.hits == [first])
        #expect(store.state == .loaded && store.canLoadMore && !store.isLoadingMore)
        let retry = Task { await store.loadMore() }
        await client.waitForPage()
        await client.finishPage(.init(hits: [second], nextCursor: nil))
        await retry.value
        #expect(store.hits == [first, second])
        #expect(await client.pageCalls == 2)
    }

    @Test("分页失败释放运行状态，重新搜索后可以继续", arguments: [false, true])
    func failedPageCanRestart(indexRebuilding: Bool) async throws {
        let first = hit("first")
        let client = SearchPageBarrier(first: first)
        let store = ConversationSearchStore(searcher: client)
        store.query = "query"
        await store.search()
        let loading = Task { await store.loadMore() }
        await client.waitForPage()
        await client.failPage(indexRebuilding ? MessageSearchError.indexUnavailable(.building) : MessageSearchError.cursorDoesNotMatchScope)
        await loading.value
        #expect(store.state == (indexRebuilding ? .indexing : .loaded))
        #expect(store.paginationFailure == (indexRebuilding ? nil : .invalidContinuation))
        #expect(!store.isLoadingMore && !store.canLoadMore)
        #expect(store.hits == [first])
        await store.search()
        #expect(store.state == .loaded && store.canLoadMore)
        let retry = Task { await store.loadMore() }
        await client.waitForPage()
        await client.finishPage(.init(hits: [], nextCursor: nil))
        await retry.value
        #expect(!store.isLoadingMore && !store.canLoadMore)
    }

    @Test("临时分页失败保留已显示结果，直接重试原游标")
    func transientPageFailureKeepsContent() async {
        let first = hit("first"), second = hit("second")
        let client = SearchPageBarrier(first: first)
        let store = ConversationSearchStore(searcher: client)
        store.query = "query"
        await store.search()
        let loading = Task { await store.loadMore() }
        await client.waitForPage()
        await client.failPage(URLError(.timedOut))
        await loading.value
        #expect(store.state == .loaded && store.hits == [first])
        #expect(store.canLoadMore && !store.isLoadingMore)
        #expect(store.paginationFailure == .unavailable)
        let retry = Task { await store.loadMore() }
        await client.waitForPage()
        await client.finishPage(.init(hits: [second], nextCursor: nil))
        await retry.value
        #expect(store.hits == [first, second])
        #expect(store.paginationFailure == nil && !store.canLoadMore)
        #expect(await client.pageCalls == 2)
    }

    @Test("旧查询的索引进度迟到不能改变新查询", arguments: [false, true])
    func lateProgressCannotChangeNewQuery(fromPagination: Bool) async throws {
        let first = hit("first"), old = hit("old")
        let client = SearchPageBarrier(first: first)
        let store = ConversationSearchStore(searcher: client)
        store.query = "old query"
        if fromPagination { await store.search() }
        await client.pauseNextProgress()
        let oldWork = Task {
            if fromPagination { await store.loadMore() } else { await store.search() }
        }
        if fromPagination {
            await client.waitForPage()
            await client.finishPage(.init(hits: [old], nextCursor: nil))
        }
        await client.waitForProgress()
        #expect(store.hits == (fromPagination ? [first] : []))
        store.query = "new query"
        await store.search()
        #expect(store.state == .loaded && !store.isLoadingMore)
        await client.finishProgress(.init(state: .ready, pendingJobCount: 10))
        await oldWork.value
        #expect(store.hits == [first])
        #expect(store.state == .loaded && store.canLoadMore && !store.isCatchingUp)
    }

    @Test("筛选变化后旧页不能进入新搜索", arguments: [false, true])
    func stalePageCannotChangeNewFilter(sender: Bool) async throws {
        let first = hit("first")
        let client = SearchPageBarrier(first: first)
        let store = ConversationSearchStore(searcher: client)
        store.query = "query"
        await store.search()
        let loading = Task { await store.loadMore() }
        await client.waitForPage()
        if sender { store.filterToSender(.init(uuid: UUID())) } else { store.contentFilter = .image }
        await store.search()
        await client.finishPage(.init(hits: [hit("stale filter")], nextCursor: nil))
        await loading.value
        #expect(store.hits == [first])
        #expect(store.state == .loaded && store.canLoadMore && !store.isLoadingMore)
    }

    @Test("按会话聚合匹配消息保持最新命中顺序并在翻页时正确合并")
    func roomGroupsAggregateAndMergeAcrossPages() async throws {
        let roomA = RoomID(uuid: UUID())
        let roomB = RoomID(uuid: UUID())
        let sender = UserID(uuid: UUID())
        let now = Date()
        let hitA1 = MessageSearchHit(messageID: .init(uuid: UUID()), roomID: roomA, roomSequence: 5, senderUserID: sender, text: "报销单已提交", createdAt: now)
        let hitB1 = MessageSearchHit(messageID: .init(uuid: UUID()), roomID: roomB, roomSequence: 3, senderUserID: sender, text: "报销审批通过", createdAt: now.addingTimeInterval(-60))
        let hitA2 = MessageSearchHit(messageID: .init(uuid: UUID()), roomID: roomA, roomSequence: 2, senderUserID: sender, text: "第一次报销", createdAt: now.addingTimeInterval(-120))

        let client = SearchPageBarrier(first: hitA1)
        let store = ConversationSearchStore(searcher: client, pageLimit: 100)
        store.query = "报销"
        await store.search()
        #expect(store.roomGroups.count == 1)
        #expect(store.roomGroups[0].roomID == roomA)
        #expect(store.roomGroups[0].count == 1)
        #expect(store.roomGroups[0].latestHit == hitA1)

        let loading = Task { await store.loadMore() }
        await client.waitForPage()
        await client.finishPage(.init(hits: [hitB1, hitA2], nextCursor: nil))
        await loading.value

        #expect(store.roomGroups.map(\.roomID) == [roomA, roomB])
        #expect(store.roomGroups[0].hits == [hitA1, hitA2])
        #expect(store.roomGroups[0].count == 2)
        #expect(store.roomGroups[1].hits == [hitB1])
        #expect(store.roomGroups[1].count == 1)
    }

    @Test("已加载相同条件时重进页面与重启索引监听不会清空重查")
    func reappearingLoadedSearchDoesNotFlickerOrRefetch() async throws {
        let expected = hit("stable result")
        let client = IndexStateSearchClient(hit: expected)
        await client.makeReady()
        let store = ConversationSearchStore(searcher: client)
        store.query = "stable"
        await store.searchIfNeeded(debounce: false)
        #expect(store.state == .loaded)
        #expect(store.hits == [expected])
        #expect(store.hasLoadedCurrentCriteria)

        await store.searchIfNeeded(debounce: false)
        let observer = Task { await store.observeIndexState() }
        await client.waitForSubscription()
        await client.finishUpdates()
        await observer.value

        #expect(store.state == .loaded)
        #expect(store.hits == [expected])
    }

    private func hit(_ text: String) -> MessageSearchHit {
        .init(messageID: .init(uuid: UUID()), roomID: .init(uuid: UUID()), roomSequence: 1,
              senderUserID: .init(uuid: UUID()), text: text, createdAt: Date())
    }
}

private actor SearchPageBarrier: ConversationMessageSearching, ConversationMessageSearchProgressReading {
    private let first: MessageSearchHit
    private let emptyFirstPage: Bool
    private var continuation: CheckedContinuation<MessageSearchPage, any Error>?
    private var started: CheckedContinuation<Void, Never>?
    private(set) var pageCalls = 0
    private var contexts: [RoomID: ClientConversationLookupContext] = [:]
    private var shouldPauseContext = false
    private var contextContinuation: CheckedContinuation<ClientConversationLookupContext?, Never>?
    private var contextWaiter: CheckedContinuation<Void, Never>?
    private var shouldPauseProgress = false
    private var progressContinuation: CheckedContinuation<MessageSearchIndexProgress, Never>?
    private var progressWaiter: CheckedContinuation<Void, Never>?
    init(first: MessageSearchHit, emptyFirstPage: Bool = false) {
        self.first = first
        self.emptyFirstPage = emptyFirstPage
    }
    func searchMessages(_ request: MessageSearchRequest) async throws -> MessageSearchPage {
        guard request.cursor != nil else {
            let cursor = MessageSearchCursor(storage: .global(createdAt: first.createdAt, messageID: first.messageID), context: testSearchContext(request.query), watermark: 1)
            return .init(hits: emptyFirstPage ? [] : [first], nextCursor: cursor)
        }
        pageCalls += 1
        return try await withCheckedThrowingContinuation {
            continuation = $0
            started?.resume()
            started = nil
        }
    }
    func waitForPage() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { started = $0 }
    }
    func finishPage(_ page: MessageSearchPage) {
        continuation?.resume(returning: page)
        continuation = nil
    }
    func failPage(_ error: any Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }
    func pauseNextProgress() { shouldPauseProgress = true }
    func messageSearchIndexProgress() async throws -> MessageSearchIndexProgress {
        guard shouldPauseProgress else { return .init(state: .ready, pendingJobCount: 0) }
        shouldPauseProgress = false
        return await withCheckedContinuation {
            progressContinuation = $0
            progressWaiter?.resume()
            progressWaiter = nil
        }
    }
    func waitForProgress() async {
        guard progressContinuation == nil else { return }
        await withCheckedContinuation { progressWaiter = $0 }
    }
    func finishProgress(_ progress: MessageSearchIndexProgress) {
        progressContinuation?.resume(returning: progress)
        progressContinuation = nil
    }
    func messageSearchIndexUpdates() async -> AsyncThrowingStream<MessageSearchIndexSnapshot, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func setContext(_ context: ClientConversationLookupContext, for roomID: RoomID) { contexts[roomID] = context }
    func searchConversationContext(roomID: RoomID) async -> ClientConversationLookupContext? {
        guard shouldPauseContext else { return contexts[roomID] }
        shouldPauseContext = false
        return await withCheckedContinuation {
            contextContinuation = $0; contextWaiter?.resume(); contextWaiter = nil
        }
    }
    func pauseNextContext() { shouldPauseContext = true }
    func waitForContext() async {
        guard contextContinuation == nil else { return }
        await withCheckedContinuation { contextWaiter = $0 }
    }
    func finishContext(_ value: ClientConversationLookupContext?) {
        contextContinuation?.resume(returning: value); contextContinuation = nil
    }
}

private actor IndexStateSearchClient: ConversationMessageSearching, ConversationMessageSearchProgressReading {
    private let hit: MessageSearchHit
    private var ready = false
    private var continuation: AsyncThrowingStream<MessageSearchIndexSnapshot, any Error>.Continuation?
    private var subscriptionWaiter: CheckedContinuation<Void, Never>?
    private(set) var lastRequest: MessageSearchRequest?
    init(hit: MessageSearchHit) { self.hit = hit }
    func searchMessages(_ request: MessageSearchRequest) async throws -> MessageSearchPage {
        lastRequest = request
        guard ready else { throw MessageSearchError.indexUnavailable(.building) }
        return .init(hits: [hit], nextCursor: nil)
    }
    func messageSearchIndexProgress() async throws -> MessageSearchIndexProgress {
        .init(state: ready ? .ready : .building, pendingJobCount: 0)
    }
    func messageSearchIndexUpdates() async -> AsyncThrowingStream<MessageSearchIndexSnapshot, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) {
            continuation = $0
            $0.yield(.init(state: ready ? .ready : .building, generation: 1, indexVersion: 1))
            subscriptionWaiter?.resume()
            subscriptionWaiter = nil
        }
    }
    func waitForSubscription() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { subscriptionWaiter = $0 }
    }
    func makeReady() {
        ready = true
        continuation?.yield(.init(state: .ready, generation: 1, indexVersion: 1))
    }
    func finishUpdates() { continuation?.finish() }
}

private func testSearchContext(_ query: String) -> MessageSearchCursor.Context {
    .init(storageIncarnation: nil, instance: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, generation: 1,
          scope: .allMessages, content: .all, sender: nil, tokens: query)
}
