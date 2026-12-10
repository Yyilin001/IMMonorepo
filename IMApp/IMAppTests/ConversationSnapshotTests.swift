import IMCore
@testable import IMClientKit
@testable import IMClientRuntime
import Foundation
import Testing
@testable import IMApp

@MainActor
struct ConversationSnapshotTests {
    @Test("后台搜索保留排序并且不索引私聊身份")
    func searchPreservesOrderAndIdentityBoundary() async throws {
        let builder = ConversationListSnapshotBuilder()
        let rows = [item("first", title: "needle", kind: .group),
                    item("private", title: "needle", kind: .direct(accountKind: .regular)), item("preview", preview: "needle")]
        let snapshot = try await builder.build(.init(key: .init(revision: 1, archived: false, query: " needle "), conversations: rows, pending: []))
        #expect(snapshot.rows.map(\.id) == ["first", "preview"])
        let all = try await builder.build(.init(key: .init(revision: 1, archived: false, query: "  "), conversations: rows, pending: []))
        #expect(all.rows.map(\.id) == rows.map(\.id))
    }

    @Test("会话列表支持按已授权私聊联系人昵称与备注搜索，且撤权后立即不可命中")
    func searchMatchesAuthorizedDirectDisplayNameAndRemarkAndHonorsRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "dm-search-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let account = UserID(uuid: UUID())
        let peer = UserID(uuid: UUID())
        let directRoom = RoomID(uuid: UUID())
        let store = try GRDBLocalSyncStore(
            databaseURL: root.appending(path: "store.sqlite"),
            installationBinding: .init(value: UUID()),
            userID: account
        )
        let peerIdentity = try PublicIdentity(
            userID: peer,
            handle: .init("zhang_san"),
            displayName: "张三丰",
            accountKind: .regular
        )
        try await store.cacheDirectRoomIdentity(
            roomID: directRoom,
            publicIdentity: peerIdentity,
            roomCreatedAt: Date(timeIntervalSince1970: 100)
        )
        let key = ProfileViewLookupKey(userID: peer, context: .directConversation)
        let directItem = ConversationListItem(
            id: directRoom.rawValue,
            title: "未授权投影标题不应参与匹配",
            preview: "普通聊天正文",
            lastActivity: .now,
            isOutgoing: false,
            kind: .direct(accountKind: .regular),
            presentationKey: key
        )
        let builder = ConversationListSnapshotBuilder()

        // 1. 仅凭已授权本地可读私聊目录即可按联系人昵称搜出私聊
        let initialDisplay = try await store.cachedLocalProfileDisplay(accountID: account)
        let byNickname = try await builder.build(.init(
            key: .init(revision: 1, archived: false, query: "三丰"),
            conversations: [directItem],
            pending: [],
            localDisplay: initialDisplay
        ))
        #expect(byNickname.rows.map(\.id) == [directRoom.rawValue])

        // 未授权原始 item.title 绝不会被搜出
        let byRawTitle = try await builder.build(.init(
            key: .init(revision: 2, archived: false, query: "未授权投影标题"),
            conversations: [directItem],
            pending: [],
            localDisplay: initialDisplay
        ))
        #expect(byRawTitle.rows.isEmpty)

        // 2. 写入包含联系人备注名的授权展示记录后，按备注名和原昵称均可搜出
        let journal = try await store.localProfileDisplayJournal(accountID: account)
        let profileRev = try #require(ProfileRevision(rawValue: 2))
        let visibilityRev = try #require(ProfileRevision(rawValue: 1))
        let view = try ProfileView(
            userID: peer,
            publicIdentity: peerIdentity,
            avatar: nil,
            state: .active,
            revision: profileRev,
            visibilityRevision: visibilityRev
        )
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let lease = try PresentationAccessLease(
            actorUserID: account,
            deviceID: .init(uuid: UUID()),
            key: key,
            profileRevision: profileRev,
            visibilityRevision: visibilityRev,
            contextRevision: 1,
            observedAt: now,
            validUntil: now.addingTimeInterval(300)
        )
        let alias = try ContactAlias(
            ownerUserID: account,
            targetUserID: peer,
            remarkName: "老张同学",
            revision: try #require(.init(rawValue: 1))
        )
        let presentation = try AuthorizedProfilePresentation(
            view: view,
            lease: lease,
            contactAlias: alias
        )
        if let displayRecord = LocalProfileDisplay(presentation) {
            _ = try journal.save(displayRecord)
        }
        let remarkDisplay = try await store.cachedLocalProfileDisplay(accountID: account)
        let byRemark = try await builder.build(.init(
            key: .init(revision: 3, archived: false, query: "老张"),
            conversations: [directItem],
            pending: [],
            localDisplay: remarkDisplay
        ))
        #expect(byRemark.rows.map(\.id) == [directRoom.rawValue])

        let stillByNickname = try await builder.build(.init(
            key: .init(revision: 4, archived: false, query: "张三丰"),
            conversations: [directItem],
            pending: [],
            localDisplay: remarkDisplay
        ))
        #expect(stillByNickname.rows.map(\.id) == [directRoom.rawValue])

        // 3. 身份撤权后立即从搜索结果中隔离
        try journal.deny(key, globally: true)
        let revokedDisplay = try await store.cachedLocalProfileDisplay(accountID: account)
        let afterRevocation = try await builder.build(.init(
            key: .init(revision: 5, archived: false, query: "老张"),
            conversations: [directItem],
            pending: [],
            localDisplay: revokedDisplay
        ))
        #expect(afterRevocation.rows.isEmpty)

        try await store.close()
    }

    @Test func archiveAndSearchHaveDifferentEmptyStates() async throws {
        let builder = ConversationListSnapshotBuilder()
        let room = item("inbox")
        let hidden = try await builder.build(.init(key: .init(revision: 5, archived: true, query: ""),
                                                  conversations: [room], pending: []))
        #expect(hidden.rows.isEmpty && !hidden.hasUnfilteredRows)
        let filtered = try await builder.build(.init(key: .init(revision: 5, archived: false, query: "missing"),
                                                    conversations: [room], pending: []))
        #expect(filtered.rows.isEmpty && filtered.hasUnfilteredRows)
    }

    @Test("冻结仅影响顺序，内容实时更新，删除立即生效，新会话追加")
    func frozenOrderUsesFreshRows() async throws {
        let builder = ConversationListSnapshotBuilder()
        let initial = try await builder.build(.init(key: .init(revision: 1, archived: false, query: ""),
            conversations: [item("a"), item("removed"), item("b")], pending: []))
        let changed = ConversationListItem(id: "b", title: "改名", preview: "新消息", lastActivity: .now,
                                           isOutgoing: false, kind: .group, isPinned: true, unreadCount: 12)
        let frozen = try await builder.build(.init(key: .init(revision: 2, archived: false, query: ""),
            conversations: [changed, item("new"), item("a")], pending: []), preserving: initial)
        #expect(frozen.rows == [.conversation(item("a")), .conversation(changed), .conversation(item("new"))])
        let filtered = try await builder.build(.init(key: .init(revision: 3, archived: false, query: "text"),
            conversations: [item("new"), changed, item("a")], pending: []), preserving: frozen)
        #expect(filtered.rows.map(\.id) == ["new", "a"])
    }

    @Test("越过顶部阈值时丢弃已暂存的旧排序，返回后无需等待下一条消息")
    func freezeBetweenBuildAndFrame() async throws {
        let frames = ConversationFrameDriver(automatic: false)
        let presentation = ConversationSnapshotPresentation(frames: frames)
        let consumer = Task { await presentation.run() }
        defer { consumer.cancel() }
        presentation.submit(.init(key: .init(revision: 1, archived: false, query: ""),
                                  conversations: [item("a"), item("b")], pending: []))
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        presentation.submit(.init(key: .init(revision: 2, archived: false, query: ""),
                                  conversations: [item("b"), item("a")], pending: []))
        try await waitUntil { frames.hasPendingFrame }
        presentation.setOrderFrozen(true)
        frames.commitFrame()
        #expect(presentation.snapshot.rows.map(\.id) == ["a", "b"])
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        #expect(presentation.snapshot.key?.revision == 2)
        #expect(presentation.snapshot.rows.map(\.id) == ["a", "b"])
        presentation.setOrderFrozen(false)
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        #expect(presentation.snapshot.rows.map(\.id) == ["b", "a"])
        presentation.setOrderFrozen(true)
        presentation.submit(.init(key: .init(revision: 3, archived: true, query: ""), conversations: [], pending: []))
        #expect(!presentation.isOrderFrozen)
    }

    @Test("最后一条会话被移除时自动结束冻结")
    func emptyDirectoryResumesOrder() async throws {
        let frames = ConversationFrameDriver(automatic: false)
        let presentation = ConversationSnapshotPresentation(frames: frames)
        let consumer = Task { await presentation.run() }
        defer { consumer.cancel() }
        presentation.submit(.init(key: .init(revision: 1, archived: false, query: ""),
                                  conversations: [item("a")], pending: []))
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        presentation.setOrderFrozen(true)
        presentation.submit(.init(key: .init(revision: 2, archived: false, query: ""),
                                  conversations: [], pending: []))
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        #expect(presentation.snapshot.rows.isEmpty)
        #expect(!presentation.isOrderFrozen)
    }

    @Test("同帧只提交最新完成快照，连续输入不会阻止显示帧提交")
    func latestSnapshotWins() async throws {
        let frames = ConversationFrameDriver(automatic: false)
        let presentation = ConversationSnapshotPresentation(frames: frames)
        presentation.submit(.init(key: .init(revision: 1, archived: false, query: ""), conversations: [item("old")], pending: []))
        let consumer = Task { await presentation.run() }
        defer { consumer.cancel() }
        try await waitUntil { presentation.stagedCount == 1 }
        let latest = ConversationListSnapshot.Input(key: .init(revision: 2, archived: false, query: ""), conversations: [item("new")], pending: [])
        presentation.submit(latest)
        try await waitUntil { presentation.stagedCount == 2 }
        #expect(presentation.snapshot == .empty)
        #expect(presentation.snapshot.key == nil)
        frames.commitFrame()
        #expect(presentation.snapshot.rows.map(\.id) == ["new"])
        #expect(presentation.snapshot.key == latest.key)
        #expect(!frames.hasPendingFrame)
        consumer.cancel()
        await consumer.value
    }

    @Test("离页取消丢弃暂存快照，重新进入后消费最新输入")
    func cancellationDiscardsPendingSnapshot() async throws {
        let frames = ConversationFrameDriver(automatic: false)
        let presentation = ConversationSnapshotPresentation(frames: frames)
        presentation.submit(.init(key: .init(revision: 1, archived: false, query: ""), conversations: [item("cancelled")], pending: []))
        let consumer = Task { await presentation.run() }
        defer { consumer.cancel() }
        try await waitUntil { frames.hasPendingFrame }
        consumer.cancel()
        await consumer.value
        #expect(!frames.hasPendingFrame)
        frames.commitFrame()
        #expect(presentation.snapshot == .empty)
        presentation.submit(.init(key: .init(revision: 2, archived: false, query: ""), conversations: [item("resumed")], pending: []))
        let resumed = Task { await presentation.run() }
        defer { resumed.cancel() }
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        #expect(presentation.snapshot.rows.map(\.id) == ["resumed"])
        resumed.cancel()
        await resumed.value
    }

    private func item(_ id: String, title: String = "chat", preview: String = "text",
                      kind: ConversationKind = .group) -> ConversationListItem {
        .init(id: id, title: title, preview: preview, lastActivity: .distantPast, isOutgoing: false, kind: kind)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard .now < deadline else { throw WaitError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    private enum WaitError: Error { case timedOut }
}
