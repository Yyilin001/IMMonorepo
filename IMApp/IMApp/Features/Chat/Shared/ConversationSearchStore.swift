import Foundation
import IMClientKit
import IMCore
import Observation

/// 按会话聚合的消息搜索命中组（按组内最新命中时间倒序）。
struct MessageSearchRoomGroup: Identifiable, Equatable, Sendable {
    let roomID: RoomID
    let hits: [MessageSearchHit]

    var id: RoomID { roomID }
    var latestHit: MessageSearchHit { hits[0] }
    var count: Int { hits.count }
}

/// 消息搜索状态存储。
///
/// 它独立于会话列表渲染地持有防抖搜索状态；代次栅栏确保较慢的陈旧结果
/// 无法在主线程上覆盖更新的查询或筛选选择。
@MainActor
@Observable
final class ConversationSearchStore {
    /// 搜索状态。
    enum State: Equatable {
        case idle
        case indexing
        case loading
        case loaded
        case failed
    }

    enum PaginationFailure: Equatable { case unavailable, invalidContinuation }
    private(set) var paginationFailure: PaginationFailure?

    private let searcher: any ConversationMessageSearching
    private let progressReader: (any ConversationMessageSearchProgressReading)?
    private let scope: MessageSearchScope
    private let actorUserID: UserID?
    private let pageLimit: Int
    var currentActorUserID: UserID? { actorUserID }
    private(set) var senderContextGeneration: UInt64 = 0
    private var senderFilterRoomID: RoomID?
    private var generation = 0
    private var paginationOperation: UUID?
    var isLoadingMore: Bool { paginationOperation != nil }
    private var loadedRequest: MessageSearchRequest?
    private var cursor: MessageSearchCursor?

    private var hasSearchCriteria: Bool {
        if case .sender = scope { return true }
        return !query.isEmpty || contentFilter != .all || senderFilter != nil
    }

    var query = ""
    var contentFilter: MessageSearchContentFilter = .all
    private(set) var senderFilter: UserID?
    private(set) var senderPresentationKey: ProfileViewLookupKey?
    private(set) var hits: [MessageSearchHit] = []
    private(set) var roomGroups: [MessageSearchRoomGroup] = []
    private(set) var roomContexts: [RoomID: ClientConversationLookupContext] = [:]
    private(set) var state: State = .idle
    private(set) var canLoadMore = false
    private(set) var isCatchingUp = false

    // 本地过滤可能耗尽这一批候选，仍有游标或需要重试时应保留分页入口。
    var hasNoResults: Bool {
        state == .loaded && hits.isEmpty && !canLoadMore && paginationFailure == nil
    }

    init(
        searcher: any ConversationMessageSearching,
        scope: MessageSearchScope = .allMessages,
        actorUserID: UserID? = nil,
        pageLimit: Int = 50
    ) {
        self.searcher = searcher
        progressReader = searcher as? any ConversationMessageSearchProgressReading
        self.scope = scope
        self.actorUserID = actorUserID
        self.pageLimit = min(100, max(1, pageLimit))
    }

    var hasLoadedCurrentCriteria: Bool {
        guard state == .loaded, let loadedRequest else { return false }
        return query == loadedRequest.query
            && contentFilter == loadedRequest.contentFilter
            && senderFilter == loadedRequest.senderUserID
    }

    func searchIfNeeded(debounce: Bool = true) async {
        guard !hasLoadedCurrentCriteria else { return }
        await search(debounce: debounce)
    }

    func search(debounce: Bool = true) async {
        generation &+= 1
        let requestGeneration = generation
        paginationOperation = nil
        paginationFailure = nil
        loadedRequest = nil
        cursor = nil
        canLoadMore = false
        hits = []
        roomGroups = []
        isCatchingUp = false
        guard hasSearchCriteria else {
            state = .idle
            canLoadMore = false
            return
        }
        state = .loading
        let request = MessageSearchRequest(query: query, scope: scope, contentFilter: contentFilter, senderUserID: senderFilter, limit: pageLimit, previewHighlights: true)
        do {
            if debounce {
                try await Task.sleep(for: .milliseconds(200))
                try Task.checkCancellation()
            }
            let page = try await searcher.searchMessages(request)
            try Task.checkCancellation()
            guard isCurrent(request, generation: requestGeneration) else { return }
            var catchingUp = false
            if let progressReader {
                let progress = try? await progressReader.messageSearchIndexProgress()
                try Task.checkCancellation()
                guard isCurrent(request, generation: requestGeneration) else { return }
                catchingUp = progress?.isCatchingUp ?? false
            }
            var seen = Set<MessageID>()
            hits = page.hits.filter { seen.insert($0.messageID).inserted }
            roomGroups = Self.groupHitsByRoom(hits)
            cursor = page.nextCursor
            canLoadMore = page.nextCursor != nil
            isCatchingUp = catchingUp
            loadedRequest = request
            state = .loaded
            // 自动跨过首个空批次，后续由用户控制，避免稀疏筛选一次扫完整个索引。
            if hits.isEmpty && canLoadMore {
                await loadMore()
            }
        } catch is CancellationError {
            return
        } catch MessageSearchError.indexUnavailable(.building) {
            guard isCurrent(request, generation: requestGeneration) else { return }
            canLoadMore = false
            state = .indexing
        } catch {
            guard isCurrent(request, generation: requestGeneration) else { return }
            canLoadMore = false
            state = .failed
        }
    }

    func loadMore() async {
        guard !Task.isCancelled, let cursor, let loadedRequest, state == .loaded, paginationOperation == nil,
              isCurrent(loadedRequest, generation: generation) else { return }
        let operation = UUID()
        paginationOperation = operation
        paginationFailure = nil
        defer { if paginationOperation == operation { paginationOperation = nil } }
        let requestGeneration = generation
        let request = MessageSearchRequest(query: query, scope: scope, contentFilter: contentFilter, senderUserID: senderFilter, limit: pageLimit, cursor: cursor, previewHighlights: true)
        do {
            let page = try await searcher.searchMessages(request)
            try Task.checkCancellation()
            guard isCurrent(request, generation: requestGeneration) else { return }
            guard page.nextCursor != cursor else {
                // Deduplicating hits cannot make a stalled continuation
                // progress. Stop before committing this inconsistent page.
                self.cursor = nil
                canLoadMore = false
                paginationFailure = .invalidContinuation
                return
            }
            var catchingUp = false
            if let progressReader {
                let progress = try? await progressReader.messageSearchIndexProgress()
                try Task.checkCancellation()
                guard isCurrent(request, generation: requestGeneration) else { return }
                catchingUp = progress?.isCatchingUp ?? false
            }
            var seen = Set(hits.map(\.messageID))
            hits.append(contentsOf: page.hits.filter { seen.insert($0.messageID).inserted })
            roomGroups = Self.groupHitsByRoom(hits)
            self.cursor = page.nextCursor
            canLoadMore = page.nextCursor != nil
            isCatchingUp = catchingUp
        } catch is CancellationError {
            return
        } catch MessageSearchError.indexUnavailable(.building) {
            guard isCurrent(request, generation: requestGeneration) else { return }
            canLoadMore = false
            state = .indexing
        } catch MessageSearchError.indexUnavailable {
            guard !Task.isCancelled, isCurrent(request, generation: requestGeneration) else { return }
            canLoadMore = false
            state = .failed
        } catch MessageSearchError.cursorDoesNotMatchScope {
            guard !Task.isCancelled, isCurrent(request, generation: requestGeneration) else { return }
            self.cursor = nil
            canLoadMore = false
            paginationFailure = .invalidContinuation
        } catch {
            guard !Task.isCancelled, isCurrent(request, generation: requestGeneration) else { return }
            // Keep the confirmed page and its cursor. Retrying pagination must
            // not replace useful local results with a full-screen error.
            paginationFailure = .unavailable
        }
    }

    private func isCurrent(_ request: MessageSearchRequest, generation: Int) -> Bool {
        generation == self.generation && query == request.query && contentFilter == request.contentFilter && senderFilter == request.senderUserID
    }

    /// 观察搜索索引状态。
    ///
    /// 该观察任务由视图持有。初始的已就绪取值很重要：
    /// 索引重建可能在一次失败查询与流注册之间完成，只有先读取当前快照才能避免错判。
    func observeIndexState() async {
        guard let progressReader else { return }
        var previous: MessageSearchIndexSnapshot?
        do {
            for try await snapshot in await progressReader.messageSearchIndexUpdates() {
                guard !Task.isCancelled else { return }
                guard snapshot != previous else { continue }
                previous = snapshot
                guard hasSearchCriteria else { continue }
                switch snapshot.state {
                case .ready:
                    guard !hasLoadedCurrentCriteria else { continue }
                    await search()
                case .building, .failed:
                    generation &+= 1
                    paginationOperation = nil
                    loadedRequest = nil
                    cursor = nil
                    canLoadMore = false
                    state = snapshot.state == .building ? .indexing : .failed
                }
            }
        } catch is CancellationError { return }
        catch { if !Task.isCancelled { state = .failed } }
    }

    func refreshSenderPresentationContext() async {
        guard let userID = senderFilter, let room = senderFilterRoomID else { return }
        let generation = senderContextGeneration
        let context = try? await searcher.searchConversationContext(roomID: room)
        guard !Task.isCancelled, generation == senderContextGeneration,
              senderFilter == userID, senderFilterRoomID == room else { return }
        senderPresentationKey = context?.authorKey(for: userID, in: room, actorUserID: actorUserID)
    }

    func filterToSender(_ userID: UserID, in originRoom: RoomID? = nil) {
        let room: RoomID? = if case .room(let room) = scope { room } else { originRoom }
        guard senderFilter != userID || senderFilterRoomID != room else { return }
        senderContextGeneration &+= 1
        senderFilter = userID
        senderFilterRoomID = room
        senderPresentationKey = nil
    }

    func clearSenderFilter() {
        guard senderFilter != nil else { return }
        senderContextGeneration &+= 1
        senderFilter = nil
        senderFilterRoomID = nil
        senderPresentationKey = nil
    }

    @discardableResult
    func loadConversationContext(for roomID: RoomID) async -> ClientConversationLookupContext? {
        if let cached = roomContexts[roomID] { return cached }
        guard let context = try? await searcher.searchConversationContext(roomID: roomID),
              !Task.isCancelled else { return nil }
        roomContexts[roomID] = context
        return context
    }

    static func groupHitsByRoom(_ hits: [MessageSearchHit]) -> [MessageSearchRoomGroup] {
        var order: [RoomID] = []
        var buckets: [RoomID: [MessageSearchHit]] = [:]
        for hit in hits {
            if buckets[hit.roomID] == nil {
                order.append(hit.roomID)
            }
            buckets[hit.roomID, default: []].append(hit)
        }
        return order.compactMap { roomID in
            guard let roomHits = buckets[roomID], !roomHits.isEmpty else { return nil }
            return MessageSearchRoomGroup(roomID: roomID, hits: roomHits)
        }
    }
}
