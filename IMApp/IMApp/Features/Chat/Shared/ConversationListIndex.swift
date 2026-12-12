import Foundation
import IMClientKit
import RankedSortedMap

/// 会话列表全序排序键，与 SQLite `ORDER BY is_pinned DESC, last_activity DESC, room_id ASC` 保持严格一致。
struct ConversationSortKey: Comparable, Hashable, Sendable {
    let isPinned: Bool
    let lastActivity: Date
    let roomID: String

    init(_ item: ConversationListItem) {
        self.isPinned = item.isPinned
        self.lastActivity = item.lastActivity
        self.roomID = item.id
    }

    init(isPinned: Bool, lastActivity: Date, roomID: String) {
        self.isPinned = isPinned
        self.lastActivity = lastActivity
        self.roomID = roomID
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.isPinned != rhs.isPinned {
            return lhs.isPinned && !rhs.isPinned
        }
        if lhs.lastActivity != rhs.lastActivity {
            return lhs.lastActivity > rhs.lastActivity
        }
        return lhs.roomID < rhs.roomID
    }
}

/// 严格满足 `RandomAccessCollection` 的 `O(1)` 契约的不可变会话集合。
///
/// 底层委托给 `RankedSortedMap` 包的 `RankedCollection`，并附带业务归档过滤标记 `archivedFilter`。
struct ConversationListCollection: RandomAccessCollection, Equatable, Sendable {
    typealias Element = ConversationListItem
    typealias Index = Int

    let backing: RankedCollection<String, ConversationListItem>
    /// 若已知集合内所有会话都属于同一归档状态，则标记该过滤值，供快照热路径跳过全量校验。
    let archivedFilter: Bool?
    /// 仅在排序顺序或成员集合发生变化时递增；纯内容变更（未读数、预览等）保持不变。
    let orderRevision: UInt64

    static let empty = Self(backing: .empty, archivedFilter: nil, orderRevision: 0)

    init(
        backing: RankedCollection<String, ConversationListItem>,
        archivedFilter: Bool? = nil,
        orderRevision: UInt64 = 0
    ) {
        self.backing = backing
        self.archivedFilter = archivedFilter
        self.orderRevision = orderRevision
    }

    init(_ items: [ConversationListItem], archivedFilter: Bool? = nil, membershipVersion: UInt64 = 0) {
        self.backing = RankedCollection(items, id: \.id, membershipVersion: membershipVersion)
        self.archivedFilter = archivedFilter
        self.orderRevision = 0
    }

    var orderedIDs: [String] { backing.orderedIDs }
    var rooms: [String: ConversationListItem] { backing.elements }
    var totalCount: Int { backing.totalCount }
    var membershipVersion: UInt64 { backing.membershipVersion }
    var hasMore: Bool { backing.hasMore }

    var startIndex: Int { backing.startIndex }
    var endIndex: Int { backing.endIndex }

    subscript(position: Int) -> ConversationListItem {
        backing[position]
    }

    /// 按房间 ID `O(1)` 读取实体。
    func item(for roomID: String) -> ConversationListItem? {
        backing.element(for: roomID)
    }

    /// 在不改变排序的前提下原地替换单个会话项（用于本地即时清零未读等 O(1) 刷新）。
    func replacingItem(_ updated: ConversationListItem) -> ConversationListCollection {
        guard backing.element(for: updated.id) != nil else { return self }
        var elements = backing.elements
        elements[updated.id] = updated
        return ConversationListCollection(
            backing: RankedCollection(
                orderedIDs: backing.orderedIDs,
                elements: elements,
                totalCount: backing.totalCount,
                membershipVersion: backing.membershipVersion
            ),
            archivedFilter: archivedFilter,
            orderRevision: orderRevision
        )
    }
}

/// 会话列表内存索引：对 `RankedIndex<String, ConversationSortKey, ConversationListItem>` 的轻量业务封装。
struct ConversationListIndex: Sendable {
    struct Delta: Equatable, Sendable {
        var insertedRoomIDs: [String] = []
        var removedRoomIDs: [String] = []
        var reorderedRoomIDs: [String] = []
        var contentUpdatedRoomIDs: [String] = []

        init(_ delta: RankedIndex<String, ConversationSortKey, ConversationListItem>.Delta) {
            self.insertedRoomIDs = delta.insertedIDs
            self.removedRoomIDs = delta.removedIDs
            self.reorderedRoomIDs = delta.reorderedIDs
            self.contentUpdatedRoomIDs = delta.contentUpdatedIDs
        }

        var didChangeOrder: Bool {
            !insertedRoomIDs.isEmpty || !removedRoomIDs.isEmpty || !reorderedRoomIDs.isEmpty
        }

        var didChange: Bool {
            didChangeOrder || !contentUpdatedRoomIDs.isEmpty
        }
    }

    private var index = RankedIndex<String, ConversationSortKey, ConversationListItem>()
    private var orderRevision: UInt64 = 0

    var rooms: [String: ConversationListItem] { index.elements }
    var membershipVersion: UInt64 { index.membershipVersion }
    var count: Int { index.count }
    var isEmpty: Bool { index.isEmpty }

    func item(for roomID: String) -> ConversationListItem? {
        index.element(for: roomID)
    }

    func contains(_ roomID: String) -> Bool {
        index.contains(roomID)
    }

    func rank(of roomID: String) -> Int? {
        index.rank(of: roomID, sortKey: ConversationSortKey.init)
    }

    func item(at position: Int) -> ConversationListItem? {
        index.element(at: position)
    }

    func prefix(_ maxLength: Int) -> [ConversationListItem] {
        index.prefix(maxLength)
    }

    func slice(offset: Int, limit: Int) -> [ConversationListItem] {
        index.slice(offset: offset, limit: limit)
    }

    func orderedItems() -> [ConversationListItem] {
        index.orderedElements()
    }

    mutating func collection(limit: Int? = nil, archivedFilter: Bool? = nil) -> ConversationListCollection {
        ConversationListCollection(
            backing: index.collection(limit: limit),
            archivedFilter: archivedFilter,
            orderRevision: limit == nil ? orderRevision : 0
        )
    }

    mutating func removeAll(keepingCapacity: Bool = false) {
        orderRevision &+= 1
        index.removeAll(keepingCapacity: keepingCapacity)
    }

    mutating func replaceAll(_ items: [ConversationListItem]) {
        orderRevision &+= 1
        index.replaceAll(items, id: \.id, sortKey: ConversationSortKey.init)
    }

    @discardableResult
    mutating func applyDelta(
        requestedRoomIDs: Set<String>,
        fetched: [ConversationListItem]
    ) -> Delta {
        let delta = Delta(index.applyDelta(
            requestedIDs: requestedRoomIDs,
            fetched: fetched,
            id: \.id,
            sortKey: ConversationSortKey.init
        ))
        if delta.didChangeOrder {
            orderRevision &+= 1
        }
        return delta
    }
}

/// 后台会话列表索引 Actor：将 Treap 更新、笛卡尔树重建与有序 ID 物化全部移出主线程，
/// 仅向 `@MainActor` 发布不可变的 `ConversationListCollection` 快照。
actor ConversationListIndexActor {
    private var index = ConversationListIndex()
    private var archivedFilter: Bool?

    func removeAll(keepingCapacity: Bool = false) {
        index.removeAll(keepingCapacity: keepingCapacity)
        archivedFilter = nil
    }

    func replaceAll(
        _ items: [ConversationListItem],
        expectedArchived: Bool
    ) -> ConversationListCollection {
        index.replaceAll(items)
        archivedFilter = items.allSatisfy { $0.isArchived == expectedArchived } ? expectedArchived : nil
        return index.collection(archivedFilter: archivedFilter)
    }

    func applyDelta(
        requestedRoomIDs: Set<String>,
        fetched: [ConversationListItem],
        expectedArchived: Bool
    ) -> (delta: ConversationListIndex.Delta, collection: ConversationListCollection?) {
        let delta = index.applyDelta(requestedRoomIDs: requestedRoomIDs, fetched: fetched)
        if archivedFilter == expectedArchived && !fetched.allSatisfy({ $0.isArchived == expectedArchived }) {
            archivedFilter = nil
        }
        guard delta.didChange else { return (delta, nil) }
        return (delta, index.collection(archivedFilter: archivedFilter))
    }

    func updateExistingItem(_ item: ConversationListItem) {
        guard index.contains(item.id) else { return }
        _ = index.applyDelta(requestedRoomIDs: [item.id], fetched: [item])
    }

    func rank(of roomID: String) -> Int? {
        index.rank(of: roomID)
    }
}
