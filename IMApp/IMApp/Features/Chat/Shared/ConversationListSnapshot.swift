import Foundation
import IMClientKit
import Observation
import QuartzCore

/// 从 Test1105Project 的值快照与按帧提交方案适配；不复制模拟数据源。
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

        init(revision: UInt64, archived: Bool, query: String) {
            self.revision = revision
            self.archived = archived
            self.query = query
        }

        func sameList(as other: Key?) -> Bool {
            archived == other?.archived && query == other?.query
        }
    }

    struct Input: Sendable {
        let key: Key
        let conversations: ConversationListCollection
        let pending: [DirectRoomPending]

        init(key: Key, collection: ConversationListCollection, pending: [DirectRoomPending]) {
            self.key = key
            self.conversations = collection
            self.pending = pending
        }

        init(key: Key, conversations: [ConversationListItem], pending: [DirectRoomPending]) {
            self.key = key
            self.conversations = ConversationListCollection(conversations)
            self.pending = pending
        }
    }

    /// 满足 `RandomAccessCollection` 的 `O(1)` 契约的快照行集合。
    ///
    /// - `.direct`：非搜索、未冻结且归档已对齐的热路径，零遍历、零 `[Row]` 拷贝；
    /// - `.frozen`：滚动冻结态，成员集合未增删时 `O(1)` 复用 `frozenIDs` 并替换为最新 `rooms`；
    /// - `.materialized`：搜索过滤或混合输入时的物化数组。
    struct Rows: RandomAccessCollection, ExpressibleByArrayLiteral, Equatable, Sendable {
        typealias Element = Row
        typealias Index = Int

        enum Storage: Sendable {
            case direct(pending: [Row], collection: ConversationListCollection)
            case frozen(pending: [Row], frozenIDs: [String], rooms: [String: ConversationListItem], membershipVersion: UInt64, contentRevision: UInt64)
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
            case let .direct(pending, collection): pending.count + collection.count
            case let .frozen(pending, frozenIDs, _, _, _): pending.count + frozenIDs.count
            case let .materialized(rows): rows.count
            }
        }

        subscript(position: Int) -> Row {
            switch storage {
            case let .direct(pending, collection):
                if position < pending.count { return pending[position] }
                return .conversation(collection[position - pending.count])
            case let .frozen(pending, frozenIDs, rooms, _, _):
                if position < pending.count { return pending[position] }
                return .conversation(rooms[frozenIDs[position - pending.count]]!)
            case let .materialized(rows):
                return rows[position]
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs.storage, rhs.storage) {
            case let (.direct(lp, lc), .direct(rp, rc)):
                return lp == rp && lc == rc
            case let (.frozen(lp, lf, lr, lm, lrev), .frozen(rp, rf, rr, rm, rrev)):
                if lrev != 0 && rrev != 0 {
                    return lp == rp && lm == rm && lrev == rrev && lf.count == rf.count
                }
                if lp == rp && lf == rf && lr == rr { return true }
                return elementsEqual(lhs, rhs)
            case let (.materialized(l), .materialized(r)):
                return l == r
            default:
                return elementsEqual(lhs, rhs)
            }
        }

        static func == (lhs: Self, rhs: [Row]) -> Bool {
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy(==)
        }

        static func == (lhs: [Row], rhs: Self) -> Bool {
            rhs == lhs
        }

        private static func elementsEqual(_ lhs: Self, _ rhs: Self) -> Bool {
            lhs.count == rhs.count && zip(lhs, rhs).allSatisfy(==)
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

        // 快路径：非搜索且集合已保证匹配当前归档视图，跳过全量遍历与 [Row] 拷贝。
        if query.isEmpty, input.conversations.archivedFilter == input.key.archived {
            let hasRows = !pendingRows.isEmpty || !input.conversations.isEmpty

            // 1. 正常未冻结：O(1) 零拷贝直通
            guard let previous, input.key.sameList(as: previous.key) else {
                try Task.checkCancellation()
                return .init(
                    key: input.key,
                    hasUnfilteredRows: hasRows,
                    rows: .init(storage: .direct(pending: pendingRows, collection: input.conversations))
                )
            }

            // 2. 滚动冻结态：若成员集合版本未变，O(1) 直接复用冻结顺序并替换为最新 rooms
            switch previous.rows.storage {
            case let .direct(_, prevCollection):
                if prevCollection.membershipVersion == input.conversations.membershipVersion,
                   prevCollection.count == input.conversations.count {
                    try Task.checkCancellation()
                    return .init(
                        key: input.key,
                        hasUnfilteredRows: hasRows,
                        rows: .init(storage: .frozen(
                            pending: pendingRows,
                            frozenIDs: prevCollection.orderedIDs,
                            rooms: input.conversations.rooms,
                            membershipVersion: input.conversations.membershipVersion,
                            contentRevision: input.conversations.contentRevision
                        ))
                    )
                }
                let frozenIDs = try reconcileFrozenIDs(previousIDs: prevCollection.orderedIDs, next: input.conversations)
                return .init(
                    key: input.key,
                    hasUnfilteredRows: hasRows,
                    rows: .init(storage: .frozen(
                        pending: pendingRows,
                        frozenIDs: frozenIDs,
                        rooms: input.conversations.rooms,
                        membershipVersion: input.conversations.membershipVersion,
                        contentRevision: input.conversations.contentRevision
                    ))
                )
            case let .frozen(_, prevFrozenIDs, _, prevVersion, _):
                if prevVersion == input.conversations.membershipVersion,
                   prevFrozenIDs.count == input.conversations.count {
                    try Task.checkCancellation()
                    return .init(
                        key: input.key,
                        hasUnfilteredRows: hasRows,
                        rows: .init(storage: .frozen(
                            pending: pendingRows,
                            frozenIDs: prevFrozenIDs,
                            rooms: input.conversations.rooms,
                            membershipVersion: input.conversations.membershipVersion,
                            contentRevision: input.conversations.contentRevision
                        ))
                    )
                }
                let frozenIDs = try reconcileFrozenIDs(previousIDs: prevFrozenIDs, next: input.conversations)
                return .init(
                    key: input.key,
                    hasUnfilteredRows: hasRows,
                    rows: .init(storage: .frozen(
                        pending: pendingRows,
                        frozenIDs: frozenIDs,
                        rooms: input.conversations.rooms,
                        membershipVersion: input.conversations.membershipVersion,
                        contentRevision: input.conversations.contentRevision
                    ))
                )
            case .materialized:
                break
            }
        }

        var rows = pendingRows
        var hasRows = !rows.isEmpty
        for (index, item) in input.conversations.enumerated() {
            if index.isMultiple(of: 100) { try Task.checkCancellation() }
            guard item.isArchived == input.key.archived else { continue }
            hasRows = true
            // 私聊身份仍由可失效的身份展示管线持有，不复制进搜索索引。
            if query.isEmpty || item.preview.localizedStandardContains(query)
                || (item.kind == .group && item.title.localizedStandardContains(query)) {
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

    private func reconcileFrozenIDs(
        previousIDs: [String],
        next: ConversationListCollection
    ) throws -> [String] {
        var kept: [String] = []
        kept.reserveCapacity(next.count)
        var seen = Set<String>(minimumCapacity: next.count)
        for (index, id) in previousIDs.enumerated() {
            if index.isMultiple(of: 200) { try Task.checkCancellation() }
            if next.rooms[id] != nil, seen.insert(id).inserted {
                kept.append(id)
            }
        }
        if kept.count < next.count {
            for (index, id) in next.orderedIDs.enumerated() {
                if index.isMultiple(of: 200) { try Task.checkCancellation() }
                if seen.insert(id).inserted {
                    kept.append(id)
                }
            }
        }
        try Task.checkCancellation()
        return kept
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
                guard generation == orderGeneration else { continue }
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
        case let .direct(p, collection):
            latestRoomsByID = collection.rooms
            pendingRows = p
            conversationIDs = collection.orderedIDs
            if collection.orderRevision != 0 {
                signature = .direct(
                    archived: archived,
                    hasUnfiltered: hasUnfiltered,
                    pending: p,
                    orderRevision: collection.orderRevision,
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

        case let .frozen(p, frozenIDs, rooms, membershipVersion, _):
            latestRoomsByID = rooms
            pendingRows = p
            conversationIDs = frozenIDs
            signature = .frozen(
                archived: archived,
                hasUnfiltered: hasUnfiltered,
                pending: p,
                membershipVersion: membershipVersion,
                count: frozenIDs.count
            )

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

        // 1. 仅向当前屏幕已挂载的 @Observable 行节点推送最新内容（O(v)，屏幕外零刷新）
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

/// 只提交已完成快照，回调不计算快照。同一页面生命周期内复用链接，空闲时暂停。
@MainActor
final class ConversationFrameDriver: NSObject {
    private var link: CADisplayLink?
    private var onFrame: (@MainActor () -> Void)?
    private let automatic: Bool

    init(automatic: Bool = true) { self.automatic = automatic }
    var hasPendingFrame: Bool { onFrame != nil }

    func requestFrame(_ action: @escaping @MainActor () -> Void) {
        onFrame = action
        if automatic, link == nil {
            let next = CADisplayLink(target: self, selector: #selector(frame))
            next.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            next.add(to: .main, forMode: .common)
            link = next
        }
        link?.isPaused = false
    }

    @objc private func frame(_ link: CADisplayLink) { commitFrame() }

    func commitFrame() {
        let action = onFrame
        onFrame = nil
        link?.isPaused = true
        action?()
    }

    func stop() { link?.invalidate(); link = nil; onFrame = nil }
}
