import Foundation
import IMClientKit
import IMCore
import Testing
@testable import IMApp

@MainActor
struct ConversationListIndexTests {
    @Test("ConversationSortKey 与 SQLite 排序规则完全一致")
    func sortKeyMatchesDatabaseOrdering() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let earlier = now.addingTimeInterval(-60)

        var index = ConversationListIndex()
        let items = [
            makeItem(id: "u-old", lastActivity: earlier, isPinned: false),
            makeItem(id: "u-new-b", lastActivity: now, isPinned: false),
            makeItem(id: "p-old", lastActivity: earlier, isPinned: true),
            makeItem(id: "u-new-a", lastActivity: now, isPinned: false),
            makeItem(id: "p-new", lastActivity: now, isPinned: true),
        ]
        index.replaceAll(items)
        #expect(index.orderedItems().map(\.id) == ["p-new", "p-old", "u-new-a", "u-new-b", "u-old"])
        #expect(index.rank(of: "p-new") == 0)
        #expect(index.rank(of: "u-new-a") == 2)
        #expect(index.item(at: 4)?.id == "u-old")
    }

    @Test("仅内容变化时不触碰排序结构，排序键变化时精确重排，缺失房间自动移除")
    func incrementalDeltaSeparatesContentFromOrdering() {
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)

        var index = ConversationListIndex()
        index.replaceAll([
            makeItem(id: "room-1", preview: "old", lastActivity: t2, unreadCount: 0),
            makeItem(id: "room-2", preview: "older", lastActivity: t1, unreadCount: 0),
        ])

        // 1. 仅未读数与预览变化，排序键不变
        let contentOnly = makeItem(id: "room-2", preview: "updated preview", lastActivity: t1, unreadCount: 5)
        let delta1 = index.applyDelta(requestedRoomIDs: ["room-2"], fetched: [contentOnly])
        #expect(!delta1.didChangeOrder)
        #expect(delta1.didChange)
        #expect(delta1.contentUpdatedRoomIDs == ["room-2"])
        #expect(index.rank(of: "room-2") == 1)
        #expect(index.item(for: "room-2")?.unreadCount == 5)

        // 2. 相同内容重复投递，判定为无变更
        let deltaNoop = index.applyDelta(requestedRoomIDs: ["room-2"], fetched: [contentOnly])
        #expect(!deltaNoop.didChange)

        // 3. 新消息推进 lastActivity，room-2 跃升到首位
        let promoted = makeItem(id: "room-2", preview: "new msg", lastActivity: t3, unreadCount: 6)
        let delta2 = index.applyDelta(requestedRoomIDs: ["room-2"], fetched: [promoted])
        #expect(delta2.didChangeOrder)
        #expect(delta2.reorderedRoomIDs == ["room-2"])
        #expect(index.rank(of: "room-2") == 0)
        #expect(index.rank(of: "room-1") == 1)
        #expect(index.orderedItems().map(\.id) == ["room-2", "room-1"])

        // 4. room-1 归档或删除（请求包含 room-1，但当前视图未返回）
        let delta3 = index.applyDelta(requestedRoomIDs: ["room-1"], fetched: [])
        #expect(delta3.didChangeOrder)
        #expect(delta3.removedRoomIDs == ["room-1"])
        #expect(index.item(for: "room-1") == nil)
        #expect(index.count == 1)
    }

    @Test("ConversationListStore 收到带 roomIDs 的变更请求时走增量读取而不全量重扫")
    func storeUsesIncrementalRefreshWhenRoomIDsProvided() async {
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)

        let source = IncrementalConversationDataSourceSpy(initial: [
            makeItem(id: "r1", preview: "hello", lastActivity: t2, unreadCount: 0),
            makeItem(id: "r2", preview: "world", lastActivity: t1, unreadCount: 0),
        ])
        let store = ConversationListStore(environment: .init(
            userID: "user-1",
            projections: .init(dataSource: source)
        ))

        await store.refresh()
        #expect(await source.fullReadCount == 1)
        #expect(await source.incrementalReads.isEmpty)
        #expect(store.items.map(\.id) == ["r1", "r2"])
        #expect(await store.rank(of: "r1") == 0)
        #expect(store.item(for: "r2")?.preview == "world")

        // r2 收到新消息，触发带 roomIDs 的增量刷新
        let promoted = makeItem(id: "r2", preview: "latest", lastActivity: t3, unreadCount: 3)
        await source.upsert(promoted)
        let revisionBefore = store.listRevision
        await store.refresh(request: .init(generation: 2, requiresImmediateRefresh: false, scopes: .conversations, roomIDs: ["r2"]))

        #expect(await source.fullReadCount == 1)
        #expect(await source.incrementalReads == [["r2"]])
        #expect(store.listRevision == revisionBefore + 1)
        #expect(store.items.map(\.id) == ["r2", "r1"])
        #expect(await store.rank(of: "r2") == 0)
        #expect(store.item(at: 0)?.unreadCount == 3)

        // 无实质变化的增量通知不应递增 listRevision
        let revisionAfterPromote = store.listRevision
        await store.refresh(request: .init(generation: 3, requiresImmediateRefresh: false, scopes: .conversations, roomIDs: ["r2"]))
        #expect(store.listRevision == revisionAfterPromote)
    }

    @Test("系统角标按账号投影刷新，切到隐藏会话时仍更新，未知进度不写零")
    func badgeObservationIgnoresListFilterAndWaitsForAccountSnapshot() async throws {
        let source = IncrementalConversationDataSourceSpy(initial: [])
        let notifier = ProjectionChangeNotifier()
        let store = ConversationListStore(environment: .init(
            userID: "user-1", projections: .init(dataSource: source),
            runtime: .init(projectionChangeNotifier: notifier)
        ))
        var values: [Int] = []
        let task = Task { await store.observeUnreadBadge { values.append($0) } }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await source.badgeReads == 0 { try #require(ContinuousClock.now < deadline); await Task.yield() }
        await store.toggleArchivedConversations()
        #expect(store.isShowingArchived && values.isEmpty)
        for next in [2, 500, 0] {
            await source.setBadge(next)
            await notifier.publish(.init(scopes: .conversations, requiresImmediateRefresh: true, roomIDs: ["main-list-room"]))
            while values.last != next { try #require(ContinuousClock.now < deadline); await Task.yield() }
            #expect(store.unmutedUnreadBadgeCount == next)
        }
        #expect(values == [2, 500, 0])
        task.cancel()
        await task.value
    }

    @Test("ConversationListCollection 满足 RandomAccessCollection，支持窗口切片与内容更新复用顺序")
    func collectionRandomAccessAndWindowing() async throws {
        var index = ConversationListIndex()
        let base = Date(timeIntervalSince1970: 10_000)
        let seed = (0..<500).map { i in
            makeItem(id: String(format: "room-%04d", i), lastActivity: base.addingTimeInterval(Double(500 - i)))
        }
        index.replaceAll(seed)

        // 1. 窗口切片只暴露前 50 条，hasMore 为 true，且 RandomAccessCollection 索引与下标严格准确
        let window50 = index.collection(limit: 50)
        #expect(window50.count == 50)
        #expect(window50.totalCount == 500)
        #expect(window50.hasMore)
        #expect(window50.startIndex == 0)
        #expect(window50.endIndex == 50)
        #expect(window50.index(window50.startIndex, offsetBy: 25) == 25)
        #expect(window50.distance(from: 10, to: 40) == 30)
        #expect(window50[0].id == "room-0000")
        #expect(window50[49].id == "room-0049")
        #expect(window50.item(for: "room-0499")?.id == "room-0499")

        // 2. 仅内容更新（未读数变化）不触发重排，orderedIDs 保持一致
        let fullBefore = index.collection()
        #expect(!fullBefore.hasMore)
        let updatedRoom = makeItem(id: "room-0010", preview: "changed", lastActivity: base.addingTimeInterval(490), unreadCount: 9)
        let contentDelta = index.applyDelta(requestedRoomIDs: ["room-0010"], fetched: [updatedRoom])
        #expect(!contentDelta.didChangeOrder)
        let fullAfter = index.collection()
        #expect(fullAfter.orderedIDs == fullBefore.orderedIDs)
        #expect(fullAfter[10].unreadCount == 9)

        // 3. 尾部房间跃升到首位后，有界窗口立即在 O(log n + k) 内反映新首位，且无需全量遍历
        let promoted = makeItem(id: "room-0499", preview: "top!", lastActivity: base.addingTimeInterval(1_000), unreadCount: 1)
        let orderDelta = index.applyDelta(requestedRoomIDs: ["room-0499"], fetched: [promoted])
        #expect(orderDelta.didChangeOrder)
        let refreshedWindow = index.collection(limit: 20)
        #expect(refreshedWindow.count == 20)
        #expect(refreshedWindow.hasMore)
        #expect(refreshedWindow[0].id == "room-0499")
        #expect(refreshedWindow[1].id == "room-0000")

        // 4. SnapshotBuilder 正常全量与搜索构建
        let builder = ConversationListSnapshotBuilder()
        let fullSnapshot = try await builder.build(.init(
            key: .init(revision: 1, archived: false, query: ""),
            collection: index.collection(archivedFilter: false),
            pending: []
        ))
        #expect(fullSnapshot.rows.count == 500)
        #expect(fullSnapshot.rows.first?.id == "room-0499")

        let searchSnapshot = try await builder.build(.init(
            key: .init(revision: 1, archived: false, query: "top!"),
            collection: index.collection(archivedFilter: false),
            pending: []
        ))
        #expect(searchSnapshot.rows.map(\.id) == ["room-0499"])
    }

    @Test("SnapshotBuilder 热路径走零拷贝 .direct，冻结态按 membershipVersion O(1) 复用顺序并在增删时收敛")
    func snapshotBuilderDirectAndFrozenZeroCopyPaths() async throws {
        var index = ConversationListIndex()
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)
        let t4 = Date(timeIntervalSince1970: 4_000)

        index.replaceAll([
            makeItem(id: "r1", preview: "first", lastActivity: t3),
            makeItem(id: "r2", preview: "second", lastActivity: t2),
            makeItem(id: "r3", preview: "third", lastActivity: t1),
        ])
        let initialVersion = index.membershipVersion

        let builder = ConversationListSnapshotBuilder()
        let initialCollection = index.collection(archivedFilter: false)
        let direct = try await builder.build(.init(
            key: .init(revision: 1, archived: false, query: ""),
            collection: initialCollection,
            pending: []
        ))
        guard case let .ranked(_, rankedDirect, _) = direct.rows.storage,
              case .direct = rankedDirect.storage else {
            Issue.record("Expected zero-copy .ranked(.direct) storage on unarchived hot path")
            return
        }
        #expect(direct.rows.map(\.id) == ["r1", "r2", "r3"])

        // 1. 已有会话 r3 收到新消息跃升到首位：membershipVersion 不变，单条重排原地维护 orderedIDs
        let promotedR3 = makeItem(id: "r3", preview: "urgent", lastActivity: t4, unreadCount: 2)
        index.applyDelta(requestedRoomIDs: ["r3"], fetched: [promotedR3])
        #expect(index.membershipVersion == initialVersion)
        let promotedCollection = index.collection(archivedFilter: false)
        #expect(promotedCollection.orderedIDs == ["r3", "r1", "r2"])

        // 冻结态下：顺序保持 r1, r2, r3 不变，但 r3 内容与未读数实时更新
        let frozenReorder = try await builder.build(.init(
            key: .init(revision: 2, archived: false, query: ""),
            collection: promotedCollection,
            pending: []
        ), preserving: direct)
        guard case let .ranked(_, rankedFrozen, _) = frozenReorder.rows.storage,
              case let .frozen(frozenIDs, _, version) = rankedFrozen.storage else {
            Issue.record("Expected .ranked(.frozen) storage when preserving order")
            return
        }
        #expect(version == initialVersion)
        #expect(frozenIDs == ["r1", "r2", "r3"])
        #expect(frozenReorder.rows.map(\.id) == ["r1", "r2", "r3"])
        if case .conversation(let item) = frozenReorder.rows[2] {
            #expect(item.preview == "urgent" && item.unreadCount == 2)
        } else {
            Issue.record("Expected conversation row at index 2")
        }

        // 2. 冻结态下发生删减（移除 r2）与新增（插入 r4）：membershipVersion 递增，r2 立即移除，r4 追加到末尾
        let addedR4 = makeItem(id: "r4", preview: "brand new", lastActivity: t4.addingTimeInterval(10))
        index.applyDelta(requestedRoomIDs: ["r2", "r4"], fetched: [addedR4])
        #expect(index.membershipVersion != initialVersion)
        let mutatedCollection = index.collection(archivedFilter: false)
        #expect(mutatedCollection.orderedIDs == ["r4", "r3", "r1"])

        let frozenMutated = try await builder.build(.init(
            key: .init(revision: 3, archived: false, query: ""),
            collection: mutatedCollection,
            pending: []
        ), preserving: frozenReorder)
        guard case let .ranked(_, rankedMutated, _) = frozenMutated.rows.storage,
              case .frozen = rankedMutated.storage else {
            Issue.record("Expected .ranked(.frozen) storage after add/remove reconciliation")
            return
        }
        #expect(frozenMutated.rows.map(\.id) == ["r1", "r3", "r4"])

        // 3. 搜索态回退到 .materialized
        let searched = try await builder.build(.init(
            key: .init(revision: 3, archived: false, query: "urgent"),
            collection: mutatedCollection,
            pending: []
        ))
        guard case .materialized = searched.rows.storage else {
            Issue.record("Expected .materialized storage for search queries")
            return
        }
        #expect(searched.rows.map(\.id) == ["r3"])
    }

    @Test("冻结态或仅内容更新时不刷新 displayedStructure，只更新已挂载的 @Observable 行节点")
    func rowNodesUpdateWithoutInvalidatingListStructure() async throws {
        var index = ConversationListIndex()
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)
        index.replaceAll([
            makeItem(id: "r1", preview: "first", lastActivity: t2, unreadCount: 0),
            makeItem(id: "r2", preview: "second", lastActivity: t1, unreadCount: 0),
        ])

        let frames = ConversationFrameDriver(automatic: false)
        let presentation = ConversationSnapshotPresentation(frames: frames)
        let consumer = Task { await presentation.run() }
        defer { consumer.cancel() }

        func waitForFrame() async throws {
            for _ in 0..<200 {
                if frames.hasPendingFrame { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            Issue.record("Timed out waiting for pending frame")
        }

        // 1. 首次提交
        presentation.submit(.init(
            key: .init(revision: 1, archived: false, query: ""),
            collection: index.collection(archivedFilter: false),
            pending: []
        ))
        try await waitForFrame()
        frames.commitFrame()
        #expect(presentation.displayedStructure.conversationIDs == ["r1", "r2"])
        let revAfterInitial = presentation.displayedStructure.structureRevision

        // 仅挂载 r2（模拟 r2 在屏内、r1 在屏外）
        var nodeR2 = presentation.rowNodes.node(for: "r2") { presentation.currentItem(for: "r2") }
        #expect(nodeR2 != nil)
        #expect(presentation.rowNodes.liveCount == 1)

        // 2. 非冻结态下的仅内容更新（未读数/预览变，orderRevision 不变）→ displayedStructure 零刷新，仅 nodeR2 更新
        let contentUpdatedR2 = makeItem(id: "r2", preview: "content only", lastActivity: t1, unreadCount: 4)
        index.applyDelta(requestedRoomIDs: ["r2"], fetched: [contentUpdatedR2])
        presentation.submit(.init(
            key: .init(revision: 2, archived: false, query: ""),
            collection: index.collection(archivedFilter: false),
            pending: []
        ))
        try await waitForFrame()
        frames.commitFrame()
        #expect(presentation.displayedStructure.structureRevision == revAfterInitial)
        #expect(nodeR2?.item.preview == "content only" && nodeR2?.item.unreadCount == 4)

        // 3. 进入滚动冻结态
        presentation.setOrderFrozen(true)
        try await waitForFrame()
        frames.commitFrame()
        let revAfterFreeze = presentation.displayedStructure.structureRevision

        // 冻结态下 r2 收到新消息在后台跃升首位：displayedStructure 零刷新，nodeR2 实时更新
        let promotedR2 = makeItem(id: "r2", preview: "promoted while frozen", lastActivity: t3, unreadCount: 9)
        index.applyDelta(requestedRoomIDs: ["r2"], fetched: [promotedR2])
        presentation.submit(.init(
            key: .init(revision: 3, archived: false, query: ""),
            collection: index.collection(archivedFilter: false),
            pending: []
        ))
        try await waitForFrame()
        frames.commitFrame()
        #expect(presentation.displayedStructure.structureRevision == revAfterFreeze)
        #expect(presentation.displayedStructure.conversationIDs == ["r1", "r2"])
        #expect(nodeR2?.item.preview == "promoted while frozen" && nodeR2?.item.unreadCount == 9)

        // 4. 离屏视图释放后，弱引用节点自动回收
        nodeR2 = nil
        presentation.rowNodes.prune()
        #expect(presentation.rowNodes.liveCount == 0)
    }

    @Test("选中与打开活跃会话时立即本地清零未读，分栏收新消息不反弹且统一同步角标")
    func activeConversationClearsUnreadLocallyAndSuppressesSplitViewBounce() async throws {
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)
        let t4 = Date(timeIntervalSince1970: 4_000)
        let source = IncrementalConversationDataSourceSpy(initial: [
            makeItem(id: "r1", preview: "unread in r1", lastActivity: t2, unreadCount: 3),
            makeItem(id: "r2", preview: "unread in r2", lastActivity: t1, unreadCount: 2)
        ])
        await source.setBadge(5)
        let notifier = ProjectionChangeNotifier()
        let store = ConversationListStore(environment: .init(
            userID: "user-1",
            projections: .init(dataSource: source),
            runtime: .init(projectionChangeNotifier: notifier)
        ))
        await store.refresh()
        var reportedBadges: [Int] = []
        let badgeTask = Task { await store.observeUnreadBadge { reportedBadges.append($0) } }
        defer { badgeTask.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while store.unmutedUnreadBadgeCount != 5 {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }

        // 1. 点击选中 r1：同步立即清零 r1 未读，并扣减未免打扰总角标（5 -> 2）
        store.markConversationSelectedLocally(roomID: "r1")
        #expect(store.item(for: "r1")?.unreadCount == 0)
        #expect(store.item(for: "r2")?.unreadCount == 2)
        #expect(store.unmutedUnreadBadgeCount == 2)

        // 2. 分栏详情页接管 r1 后，即使 r1 收到新消息（服务端/SQLite 尚未写完已读），仍保持 0 不反弹
        let token = UUID()
        store.markActiveConversationVisible(roomID: "r1", token: token)
        await source.upsert(makeItem(id: "r1", preview: "new live message", lastActivity: t3, unreadCount: 4))
        await source.setBadge(6)
        await store.refresh(request: .init(generation: 2, requiresImmediateRefresh: true, scopes: .conversations, roomIDs: ["r1"]))
        #expect(store.item(for: "r1")?.preview == "new live message")
        #expect(store.item(for: "r1")?.unreadCount == 0)
        #expect(store.unmutedUnreadBadgeCount == 2)
        let badgeReadsBefore = await source.badgeReads
        await notifier.publish(.init(scopes: .conversations, requiresImmediateRefresh: true, roomIDs: ["r1"]))
        while await source.badgeReads == badgeReadsBefore {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(store.unmutedUnreadBadgeCount == 2)

        // 3. 切走详情页并完成已读同步后，其他新消息恢复正常递增
        store.markActiveConversationDisappeared(token: token)
        await source.upsert(makeItem(id: "r1", preview: "after leave", lastActivity: t4, unreadCount: 1))
        await source.setBadge(3)
        await store.refresh(request: .init(generation: 3, requiresImmediateRefresh: true, scopes: .conversations, roomIDs: ["r1"]))
        #expect(store.item(for: "r1")?.unreadCount == 1)
        await notifier.publish(.init(scopes: .conversations, requiresImmediateRefresh: true, roomIDs: ["r1"]))
        while store.unmutedUnreadBadgeCount != 3 {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
        badgeTask.cancel()
        await badgeTask.value
    }

    private func makeItem(
        id: String,
        preview: String = "msg",
        lastActivity: Date,
        isPinned: Bool = false,
        isArchived: Bool = false,
        unreadCount: UInt64? = nil
    ) -> ConversationListItem {
        ConversationListItem(
            id: id,
            title: "Room \(id)",
            preview: preview,
            lastActivity: lastActivity,
            isOutgoing: false,
            kind: .group,
            isPinned: isPinned,
            isArchived: isArchived,
            unreadCount: unreadCount
        )
    }
}

private actor IncrementalConversationDataSourceSpy: ConversationDataSource, IncrementalConversationReading, AccountUnreadBadgeReading {
    private var badge: Int?
    private(set) var badgeReads = 0
    func setBadge(_ value: Int?) { badge = value }
    func accountUnreadBadgeCount(for userID: String) async throws -> Int? {
        #expect(userID == "user-1")
        badgeReads += 1
        return badge
    }

    private var rooms: [String: ConversationListItem]
    private(set) var fullReadCount = 0
    private(set) var incrementalReads: [Set<String>] = []

    init(initial: [ConversationListItem]) {
        self.rooms = Dictionary(uniqueKeysWithValues: initial.map { ($0.id, $0) })
    }

    func upsert(_ item: ConversationListItem) {
        rooms[item.id] = item
    }

    func allConversationSummaries(for userID: String, isArchived: Bool) async throws -> [ConversationListItem] {
        fullReadCount += 1
        return rooms.values
            .filter { $0.isArchived == isArchived }
            .sorted { ConversationSortKey($0) < ConversationSortKey($1) }
    }

    func conversationSummaries(for userID: String, roomIDs: Set<String>, isArchived: Bool) async throws -> [ConversationListItem] {
        incrementalReads.append(roomIDs)
        return roomIDs.compactMap { rooms[$0] }
            .filter { $0.isArchived == isArchived }
            .sorted { ConversationSortKey($0) < ConversationSortKey($1) }
    }

    func conversationSummaryPage(
        for userID: String,
        isArchived: Bool,
        before cursor: ClientConversationListCursor?,
        limit: Int
    ) async throws -> ConversationListPage {
        .init(items: try await allConversationSummaries(for: userID, isArchived: isArchived), nextCursor: nil)
    }

    func timelinePage(
        in roomID: String,
        for userID: String,
        before cursor: ConversationTimelineCursor?,
        limit: Int
    ) async throws -> ConversationTimelinePage {
        .init(items: [], olderCursor: nil)
    }

    func timelineWindow(
        in roomID: String,
        for userID: String,
        around messageID: String,
        before: Int,
        after: Int
    ) async throws -> ConversationTimelineLocation {
        .unavailable
    }
}
