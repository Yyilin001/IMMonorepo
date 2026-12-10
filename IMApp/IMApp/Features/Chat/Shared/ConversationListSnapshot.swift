import Foundation
import IMClientKit
import IMCore
import Observation
import RankedSortedMap
@_exported import RankedSortedMapSwiftUI

typealias ConversationFrameDriver = RankedFrameDriver

/// 从 Test1105Project 的值快照与按帧提交方案适配；底层排序行与冻结收敛复用 `RankedSortedMap`。
struct ConversationListSnapshot: Equatable, Sendable {
    enum Row: Equatable, Identifiable, Sendable {
        case conversation(ConversationListItem)
        case pending(DirectRoomPending, status: String)

        var id: String {
            switch self {
            case .conversation(let item): item.id
            case .pending(let request, _): "local/\(request.work.id.uuidString)"
            }
        }
    }

    struct Key: Equatable, Sendable {
        let revision: UInt64
        let archived: Bool
        let query: String
        let localDisplayRevision: UInt64

        init(revision: UInt64, archived: Bool, query: String, localDisplayRevision: UInt64 = 0) {
            self.revision = revision
            self.archived = archived
            self.query = query
            self.localDisplayRevision = localDisplayRevision
        }

        func sameList(as other: Key?) -> Bool {
            archived == other?.archived && query == other?.query
        }
    }

    struct Input: Sendable {
        let key: Key
        let conversations: ConversationListCollection
        let pending: [DirectRoomPending]
        let localDisplay: LocalProfileDisplaySnapshot?

        init(
            key: Key,
            collection: ConversationListCollection,
            pending: [DirectRoomPending],
            localDisplay: LocalProfileDisplaySnapshot? = nil
        ) {
            self.key = key
            self.conversations = collection
            self.pending = pending
            self.localDisplay = localDisplay
        }

        init(
            key: Key,
            conversations: [ConversationListItem],
            pending: [DirectRoomPending],
            localDisplay: LocalProfileDisplaySnapshot? = nil
        ) {
            self.key = key
            self.conversations = ConversationListCollection(conversations)
            self.pending = pending
            self.localDisplay = localDisplay
        }
    }

    /// 满足 `RandomAccessCollection` 的 `O(1)` 契约的快照行集合，直接复用 `RankedSnapshotRows`。
    struct Rows: RandomAccessCollection, ExpressibleByArrayLiteral, Equatable, Sendable {
        typealias Element = Row
        typealias Index = Int

        enum Storage: Sendable {
            case ranked(
                pending: [Row],
                rows: RankedSnapshotRows<String, ConversationListItem>,
                orderRevision: UInt64
            )
            case materialized([Row])
        }

        let storage: Storage

        static let empty = Self(storage: .materialized([]))

        init(storage: Storage) {
            self.storage = storage
        }

        init(_ rows: [Row]) {
            self.storage = .materialized(rows)
        }

        init(arrayLiteral elements: Row...) {
            self.storage = .materialized(elements)
        }

        var startIndex: Int { 0 }

        var endIndex: Int {
            switch storage {
            case let .ranked(pending, rows, _): pending.count + rows.count
            case let .materialized(rows): rows.count
            }
        }

        subscript(position: Int) -> Row {
            switch storage {
            case let .ranked(pending, rows, _):
                if position < pending.count { return pending[position] }
                return .conversation(rows[position - pending.count])
            case let .materialized(rows):
                return rows[position]
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs.storage, rhs.storage) {
            case let (.ranked(lp, lr, _), .ranked(rp, rr, _)):
                return lp == rp && lr == rr
            case let (.materialized(l), .materialized(r)):
                return l == r
            default:
                return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy(==)
            }
        }

        static func == (lhs: Self, rhs: [Row]) -> Bool {
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy(==)
        }

        static func == (lhs: [Row], rhs: Self) -> Bool {
            rhs == lhs
        }
    }

    let key: Key?
    let hasUnfilteredRows: Bool
    let rows: Rows
    static let empty = Self(key: nil, hasUnfilteredRows: false, rows: .empty)
}

actor ConversationListSnapshotBuilder {
    func build(_ input: ConversationListSnapshot.Input,
               preserving previous: ConversationListSnapshot? = nil) throws -> ConversationListSnapshot {
        let query = input.key.query.trimmingCharacters(in: .whitespacesAndNewlines)
        var pendingRows: [ConversationListSnapshot.Row] = []
        if !input.key.archived && !input.pending.isEmpty {
            pendingRows = ConversationListStore.pendingDirectRequests(input.pending, conversations: input.conversations).map {
                .pending($0, status: ConversationListStore.directConversationRequestStatus($0))
            }
        }

        // 快路径：非搜索且集合已保证匹配当前归档视图，直接委托给 RankedSnapshotRows。
        if query.isEmpty, input.conversations.archivedFilter == input.key.archived {
            let hasRows = !pendingRows.isEmpty || !input.conversations.isEmpty
            let rankedRows: RankedSnapshotRows<String, ConversationListItem>
            if let previous, input.key.sameList(as: previous.key),
               case let .ranked(_, previousRanked, _) = previous.rows.storage {
                rankedRows = .freezing(previous: previousRanked, next: input.conversations.backing)
            } else {
                rankedRows = .direct(input.conversations.backing)
            }
            try Task.checkCancellation()
            return .init(
                key: input.key,
                hasUnfilteredRows: hasRows,
                rows: .init(storage: .ranked(
                    pending: pendingRows,
                    rows: rankedRows,
                    orderRevision: input.conversations.orderRevision
                ))
            )
        }

        var hasRows = !pendingRows.isEmpty
        var rows: [ConversationListSnapshot.Row]
        if query.isEmpty {
            rows = pendingRows
        } else {
            rows = pendingRows.filter { row in
                guard case let .pending(request, status) = row else { return false }
                return (request.publicIdentity?.displayName.localizedStandardContains(query) == true)
                    || status.localizedStandardContains(query)
            }
        }
        for (index, item) in input.conversations.enumerated() {
            if index.isMultiple(of: 100) { try Task.checkCancellation() }
            guard item.isArchived == input.key.archived else { continue }
            hasRows = true
            // 私聊不索引未授权的原始投影标题，仅通过当前账号已授权且可即时撤权的 LocalProfileDisplaySnapshot 匹配昵称/备注。
            if query.isEmpty
                || item.preview.localizedStandardContains(query)
                || Self.matchesConversationTitle(item, query: query, localDisplay: input.localDisplay) {
                rows.append(.conversation(item))
            }
        }
        // 只继承行顺序。摘要、未读数、权限和筛选结果始终取本次读取。
        if let previous, input.key.sameList(as: previous.key) {
            var remaining = Dictionary<String, Int>(minimumCapacity: rows.count)
            for index in rows.indices { remaining[rows[index].id] = index }
            var stable: [ConversationListSnapshot.Row] = []
            stable.reserveCapacity(rows.count)
            for old in previous.rows {
                if let index = remaining.removeValue(forKey: old.id) { stable.append(rows[index]) }
            }
            if !remaining.isEmpty {
                for row in rows where remaining[row.id] != nil { stable.append(row) }
            }
            rows = stable
        }
        try Task.checkCancellation()
        return .init(key: input.key, hasUnfilteredRows: hasRows, rows: .init(rows))
    }

    private static func matchesConversationTitle(
        _ item: ConversationListItem,
        query: String,
        localDisplay: LocalProfileDisplaySnapshot?
    ) -> Bool {
        switch ConversationLabel(item: item) {
        case .group(let title):
            return title.localizedStandardContains(query)
        case .profile(let key):
            guard let resolved = localDisplay?.value(for: key) else { return false }
            if resolved.name.localizedStandardContains(query) { return true }
            if resolved.identity.displayName.localizedStandardContains(query) { return true }
            return false
        case .unavailable:
            return false
        }
    }
}

/// 供 `ConversationSnapshotList` 绑定的轻量列表结构快照。
///
/// 仅在行 ID 顺序、成员增删、pending 项或空态发生变化时更新；
/// 纯内容变更或滚动冻结态收到已有会话的新消息时保持不变，外层 `LazyVStack` / `ForEach` 零重算。
struct ConversationListStructure: Equatable, Sendable {
    let isArchived: Bool
    let hasUnfilteredRows: Bool
    let hasLoaded: Bool
    let pendingRows: [ConversationListSnapshot.Row]
    let conversationIDs: [String]
    let structureRevision: UInt64

    static let empty = Self(
        isArchived: false,
        hasUnfilteredRows: false,
        hasLoaded: false,
        pendingRows: [],
        conversationIDs: [],
        structureRevision: 0
    )

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.structureRevision == rhs.structureRevision
            && lhs.isArchived == rhs.isArchived
            && lhs.hasUnfilteredRows == rhs.hasUnfilteredRows
            && lhs.hasLoaded == rhs.hasLoaded
    }
}

@MainActor
@Observable
final class ConversationSnapshotPresentation {
    private enum StructureSignature: Equatable {
        case direct(archived: Bool, hasUnfiltered: Bool, pending: [ConversationListSnapshot.Row], orderRevision: UInt64, count: Int)
        case frozen(archived: Bool, hasUnfiltered: Bool, pending: [ConversationListSnapshot.Row], membershipVersion: UInt64, count: Int)
        case materialized(archived: Bool, hasUnfiltered: Bool, pending: [ConversationListSnapshot.Row], ids: [String])
    }

    private(set) var snapshot = ConversationListSnapshot.empty
    private(set) var displayedStructure = ConversationListStructure.empty
    private(set) var isOrderFrozen = false
    @ObservationIgnored let rowNodes = ConversationRowNodeStore()
    @ObservationIgnored private var latestRoomsByID: [String: ConversationListItem] = [:]
    @ObservationIgnored private var lastStructureSignature: StructureSignature?
    @ObservationIgnored private var structureRevision: UInt64 = 0
    @ObservationIgnored private var orderGeneration: UInt64 = 0
    @ObservationIgnored private let builder = ConversationListSnapshotBuilder()
    @ObservationIgnored private let frames: ConversationFrameDriver
    @ObservationIgnored private var latestInput: ConversationListSnapshot.Input?
    @ObservationIgnored private var input: AsyncStream<ConversationListSnapshot.Input>.Continuation?
    @ObservationIgnored private var pending: ConversationListSnapshot?
    @ObservationIgnored private var session: UUID?
    @ObservationIgnored private(set) var stagedCount = 0

    init(frames: ConversationFrameDriver = .init()) { self.frames = frames }

    /// 按房间 ID 以 `O(1)` 读取最新已提交的会话实体，供按需创建 `ConversationRowNode` 使用。
    func currentItem(for roomID: String) -> ConversationListItem? {
        latestRoomsByID[roomID]
    }

    func submit(_ next: ConversationListSnapshot.Input) {
        if !next.key.sameList(as: latestInput?.key) {
            isOrderFrozen = false
            invalidateOrder()
        }
        latestInput = next
        input?.yield(next)
    }

    /// 手指松开后继续保持顺序，只有回到顶部才重新采用最新排序。
    func setOrderFrozen(_ frozen: Bool) {
        guard frozen != isOrderFrozen else { return }
        isOrderFrozen = frozen
        invalidateOrder()
        if let latestInput { input?.yield(latestInput) }
    }

    private func invalidateOrder() {
        orderGeneration &+= 1
        pending = nil
    }

    /// 页面拥有一个长生命周期消费者。高频输入只替换待处理项，不反复取消构建或饿死显示帧。
    func run() async {
        let token = UUID()
        session = token
        let channel = AsyncStream<ConversationListSnapshot.Input>.makeStream(bufferingPolicy: .bufferingNewest(1))
        input?.finish()
        input = channel.continuation
        if let latestInput { channel.continuation.yield(latestInput) }
        defer {
            channel.continuation.finish()
            if session == token {
                input = nil
                pending = nil
                session = nil
                frames.stop()
            }
        }
        for await next in channel.stream {
            do {
                guard next.key.sameList(as: latestInput?.key) else { continue }
                let generation = orderGeneration
                // 同帧内连续新增的会话也要保持先后顺序。切换模式时从屏幕当前顺序开始。
                let previous = isOrderFrozen ? (pending ?? snapshot) : nil
                let ready = try await builder.build(next, preserving: previous)
                try Task.checkCancellation()
                guard session == token else { return }
                guard generation == orderGeneration, next.key == latestInput?.key else { continue }
                pending = ready
                stagedCount &+= 1
                frames.requestFrame { [weak self] in self?.commitFrame() }
            } catch is CancellationError { return }
            catch { assertionFailure("快照构建出现非取消错误：\(error)"); return }
        }
    }

    private func commitFrame() {
        guard let pending else { return }
        self.pending = nil
        snapshot = pending

        let archived = pending.key?.archived ?? false
        let hasUnfiltered = pending.hasUnfilteredRows
        let pendingRows: [ConversationListSnapshot.Row]
        let conversationIDs: [String]
        let signature: StructureSignature

        switch pending.rows.storage {
        case let .ranked(p, rankedRows, orderRevision):
            pendingRows = p
            switch rankedRows.storage {
            case let .direct(collection):
                latestRoomsByID = collection.elements
                conversationIDs = collection.orderedIDs
                if orderRevision != 0 {
                    signature = .direct(
                        archived: archived,
                        hasUnfiltered: hasUnfiltered,
                        pending: p,
                        orderRevision: orderRevision,
                        count: collection.count
                    )
                } else {
                    signature = .materialized(
                        archived: archived,
                        hasUnfiltered: hasUnfiltered,
                        pending: p,
                        ids: collection.orderedIDs
                    )
                }

            case let .frozen(frozenIDs, elements, membershipVersion):
                latestRoomsByID = elements
                conversationIDs = frozenIDs
                signature = .frozen(
                    archived: archived,
                    hasUnfiltered: hasUnfiltered,
                    pending: p,
                    membershipVersion: membershipVersion,
                    count: frozenIDs.count
                )

            case let .materialized(items):
                var ids: [String] = []
                var rooms: [String: ConversationListItem] = [:]
                ids.reserveCapacity(items.count)
                rooms.reserveCapacity(items.count)
                for item in items {
                    ids.append(item.id)
                    rooms[item.id] = item
                }
                latestRoomsByID = rooms
                conversationIDs = ids
                signature = .materialized(
                    archived: archived,
                    hasUnfiltered: hasUnfiltered,
                    pending: p,
                    ids: ids
                )
            }

        case let .materialized(rows):
            var p: [ConversationListSnapshot.Row] = []
            var ids: [String] = []
            var rooms: [String: ConversationListItem] = [:]
            ids.reserveCapacity(rows.count)
            rooms.reserveCapacity(rows.count)
            for row in rows {
                switch row {
                case .pending:
                    p.append(row)
                case .conversation(let item):
                    ids.append(item.id)
                    rooms[item.id] = item
                }
            }
            latestRoomsByID = rooms
            pendingRows = p
            conversationIDs = ids
            signature = .materialized(
                archived: archived,
                hasUnfiltered: hasUnfiltered,
                pending: p,
                ids: ids
            )
        }

        // 1. 仅向当前存活的 @Observable 行节点推送最新内容（O(v)，并自动清理已释放的弱引用）
        rowNodes.syncMountedNodes { [latestRoomsByID] roomID in
            latestRoomsByID[roomID]
        }

        // 2. 仅当列表结构（顺序/增删/空态/pending）真正变化时才更新 displayedStructure
        if signature != lastStructureSignature {
            lastStructureSignature = signature
            structureRevision &+= 1
            displayedStructure = ConversationListStructure(
                isArchived: archived,
                hasUnfilteredRows: hasUnfiltered,
                hasLoaded: pending.key != nil,
                pendingRows: pendingRows,
                conversationIDs: conversationIDs,
                structureRevision: structureRevision
            )
        }

        // 空列表可能直接移除滚动视图，此时不会再收到回到顶部的几何变化。
        if pending.rows.isEmpty && isOrderFrozen { setOrderFrozen(false) }
    }
}
