/// 严格满足 `RandomAccessCollection` 的 `O(1)` 契约的不可变有序集合。
///
/// 底层由有序 `orderedIDs` 数组与 `elements` 实体字典组成：
/// - `subscript(position:)`、`index(_:offsetBy:)`、`distance(from:to:)` 均为严格 `O(1)`；
/// - 仅内容变化时可复用旧 `orderedIDs` 缓冲区，零重排开销；
/// - 配合 `RankedIndex.collection(limit:)` 可在 `O(log n + k)` 内生成有界窗口视图。
public struct RankedCollection<ID: Hashable, Element>: RandomAccessCollection {
    public typealias Index = Int

    public let orderedIDs: [ID]
    public let elements: [ID: Element]
    public let totalCount: Int
    /// 仅在成员集合发生增删时递增；排序或内容变化时保持不变，便于上层冻结态 `O(1)` 复用顺序。
    public let membershipVersion: UInt64

    public static var empty: Self {
        Self(orderedIDs: [], elements: [:], totalCount: 0, membershipVersion: 0)
    }

    public init(
        orderedIDs: [ID],
        elements: [ID: Element],
        totalCount: Int? = nil,
        membershipVersion: UInt64 = 0
    ) {
        self.orderedIDs = orderedIDs
        self.elements = elements
        self.totalCount = totalCount ?? orderedIDs.count
        self.membershipVersion = membershipVersion
    }

    public init<S: Sequence>(_ items: S, id: (Element) -> ID, membershipVersion: UInt64 = 0) where S.Element == Element {
        var ids: [ID] = []
        var map: [ID: Element] = [:]
        for item in items {
            let itemID = id(item)
            if map.updateValue(item, forKey: itemID) == nil {
                ids.append(itemID)
            }
        }
        self.orderedIDs = ids
        self.elements = map
        self.totalCount = ids.count
        self.membershipVersion = membershipVersion
    }

    public var startIndex: Int { 0 }
    public var endIndex: Int { orderedIDs.count }

    /// 当前窗口之外是否还有更多元素。
    public var hasMore: Bool { orderedIDs.count < totalCount }

    public subscript(position: Int) -> Element {
        elements[orderedIDs[position]]!
    }

    /// 按 ID 以 `O(1)` 读取实体。
    public func element(for id: ID) -> Element? {
        elements[id]
    }
}

extension RankedCollection: Equatable where Element: Equatable {}
extension RankedCollection: Sendable where ID: Sendable, Element: Sendable {}

/// 通用的 `Dictionary + RankedSortedMap`（Arena Treap）内存有序索引。
///
/// - 实体查询：`Dictionary` 提供平均 `O(1)` 访问；
/// - 排序与排名：`RankedSortedMap` 提供期望 `O(log n)` 更新、`rank(of:)`、`element(at:)` 与 `O(log n + k)` 窗口切片；
/// - 内容与排序分离：仅内容变化时不触碰 Treap 与有序 ID 缓存；少量排序变更按 `oldRank`/`newRank` 原地维护缓存。
public struct RankedIndex<ID: Hashable, SortKey: Comparable, Element: Equatable> {
    public struct Delta: Equatable {
        public var insertedIDs: [ID] = []
        public var removedIDs: [ID] = []
        public var reorderedIDs: [ID] = []
        public var contentUpdatedIDs: [ID] = []

        public init(
            insertedIDs: [ID] = [],
            removedIDs: [ID] = [],
            reorderedIDs: [ID] = [],
            contentUpdatedIDs: [ID] = []
        ) {
            self.insertedIDs = insertedIDs
            self.removedIDs = removedIDs
            self.reorderedIDs = reorderedIDs
            self.contentUpdatedIDs = contentUpdatedIDs
        }

        public var didChangeOrder: Bool {
            !insertedIDs.isEmpty || !removedIDs.isEmpty || !reorderedIDs.isEmpty
        }

        public var didChange: Bool {
            didChangeOrder || !contentUpdatedIDs.isEmpty
        }
    }

    public private(set) var elements: [ID: Element] = [:]
    private var order: RankedSortedMap<SortKey, ID>
    private var cachedOrderedIDs: [ID] = []
    private var orderedIDsDirty = false
    public private(set) var membershipVersion: UInt64 = 0

    public init(seed: UInt64 = 0x9E37_79B9_7F4A_7C15) {
        self.order = RankedSortedMap(seed: seed)
    }

    public var count: Int { elements.count }
    public var isEmpty: Bool { elements.isEmpty }

    public func element(for id: ID) -> Element? {
        elements[id]
    }

    public func contains(_ id: ID) -> Bool {
        elements[id] != nil
    }

    /// 查询指定实体在当前有序索引中的 0-based 排名，期望 `O(log n)`。
    public func rank(of id: ID, sortKey: (Element) -> SortKey) -> Int? {
        guard let item = elements[id] else { return nil }
        return order.rank(of: sortKey(item))
    }

    /// 按 0-based 排名读取实体，期望 `O(log n)`。
    public func element(at index: Int) -> Element? {
        guard let id = order.value(at: index) else { return nil }
        return elements[id]
    }

    /// 读取前 `maxLength` 个有序实体，复杂度 `O(log n + k)`。
    public func prefix(_ maxLength: Int) -> [Element] {
        order.prefix(maxLength).compactMap { elements[$0.value] }
    }

    /// 读取 `[offset, offset + limit)` 窗口内的有序实体，复杂度 `O(log n + k)`。
    public func slice(offset: Int, limit: Int) -> [Element] {
        order.slice(offset: offset, limit: limit).compactMap { elements[$0.value] }
    }

    /// 按排序顺序返回全部实体，`O(n)`。
    public func orderedElements() -> [Element] {
        order.orderedValues().compactMap { elements[$0] }
    }

    /// 生成供 UI 使用的真 `O(1)` `RankedCollection`。
    ///
    /// - 当 `limit` 小于总数时，直接通过 Treap `prefix(limit)` 在 `O(log n + k)` 内生成窗口集合；
    /// - 当仅内容变更未触发重排时，直接复用 `cachedOrderedIDs`，零重排开销。
    public mutating func collection(limit: Int? = nil) -> RankedCollection<ID, Element> {
        if let limit, limit < elements.count {
            let clamped = max(0, limit)
            let ids = orderedIDsDirty
                ? order.prefix(clamped).map(\.value)
                : Array(cachedOrderedIDs.prefix(clamped))
            return RankedCollection(
                orderedIDs: ids,
                elements: elements,
                totalCount: elements.count,
                membershipVersion: membershipVersion
            )
        }
        if orderedIDsDirty {
            cachedOrderedIDs = order.orderedValues()
            orderedIDsDirty = false
        }
        return RankedCollection(
            orderedIDs: cachedOrderedIDs,
            elements: elements,
            totalCount: elements.count,
            membershipVersion: membershipVersion
        )
    }

    public mutating func removeAll(keepingCapacity: Bool = false) {
        if !elements.isEmpty {
            membershipVersion &+= 1
        }
        elements.removeAll(keepingCapacity: keepingCapacity)
        order.removeAll(keepingCapacity: keepingCapacity)
        cachedOrderedIDs.removeAll(keepingCapacity: keepingCapacity)
        orderedIDsDirty = false
    }

    /// 全量替换索引内容；当输入已按 `sortKey` 有序时走 `O(n)` 笛卡尔树构建。
    public mutating func replaceAll(
        _ items: [Element],
        id: (Element) -> ID,
        sortKey: (Element) -> SortKey
    ) {
        membershipVersion &+= 1
        elements.removeAll(keepingCapacity: true)
        elements.reserveCapacity(items.count)
        var deduplicated: [(SortKey, ID)] = []
        deduplicated.reserveCapacity(items.count)
        var isAlreadySorted = true
        var previousKey: SortKey?
        for item in items {
            let itemID = id(item)
            if elements.updateValue(item, forKey: itemID) == nil {
                let key = sortKey(item)
                if let previousKey, !(previousKey < key) {
                    isAlreadySorted = false
                }
                previousKey = key
                deduplicated.append((key, itemID))
            }
        }
        if deduplicated.count != elements.count {
            deduplicated = elements.map { (sortKey($0.value), $0.key) }.sorted { $0.0 < $1.0 }
            isAlreadySorted = true
        }
        order.rebuild(fromSorted: deduplicated)
        cachedOrderedIDs = isAlreadySorted ? deduplicated.map(\.1) : order.orderedValues()
        orderedIDsDirty = false
    }

    /// 应用一批受影响 ID 的增量结果。
    ///
    /// - 仅内容变化时只更新 `elements`，不操作 Treap 与 `cachedOrderedIDs`；
    /// - 少量排序变更（≤ 4 个）且缓存干净时按 `oldRank`/`newRank` 原地调整 `cachedOrderedIDs`；
    /// - 请求范围内未返回的 ID 从索引中移除。
    @discardableResult
    public mutating func applyDelta(
        requestedIDs: Set<ID>,
        fetched: [Element],
        id: (Element) -> ID,
        sortKey: (Element) -> SortKey
    ) -> Delta {
        var delta = Delta()
        var fetchedByID: [ID: Element] = [:]
        fetchedByID.reserveCapacity(fetched.count)
        for item in fetched {
            fetchedByID[id(item)] = item
        }

        let maintainCacheInPlace = !orderedIDsDirty && requestedIDs.count <= 4 && fetched.count <= 4

        for targetID in requestedIDs where fetchedByID[targetID] == nil {
            if let removed = elements.removeValue(forKey: targetID) {
                let oldKey = sortKey(removed)
                if maintainCacheInPlace, let oldRank = order.rank(of: oldKey) {
                    cachedOrderedIDs.remove(at: oldRank)
                }
                order.removeValue(forKey: oldKey)
                delta.removedIDs.append(targetID)
            }
        }

        for item in fetched {
            let itemID = id(item)
            let newKey = sortKey(item)
            if let old = elements[itemID] {
                if old == item { continue }
                elements[itemID] = item
                let oldKey = sortKey(old)
                if oldKey == newKey {
                    delta.contentUpdatedIDs.append(itemID)
                } else {
                    if maintainCacheInPlace, let oldRank = order.rank(of: oldKey) {
                        cachedOrderedIDs.remove(at: oldRank)
                    }
                    order.removeValue(forKey: oldKey)
                    order.insert(itemID, forKey: newKey)
                    if maintainCacheInPlace, let newRank = order.rank(of: newKey) {
                        cachedOrderedIDs.insert(itemID, at: newRank)
                    }
                    delta.reorderedIDs.append(itemID)
                }
            } else {
                elements[itemID] = item
                order.insert(itemID, forKey: newKey)
                if maintainCacheInPlace, let newRank = order.rank(of: newKey) {
                    cachedOrderedIDs.insert(itemID, at: newRank)
                }
                delta.insertedIDs.append(itemID)
            }
        }

        if !delta.insertedIDs.isEmpty || !delta.removedIDs.isEmpty {
            membershipVersion &+= 1
        }
        if delta.didChangeOrder && !maintainCacheInPlace {
            orderedIDsDirty = true
        }
        return delta
    }
}

extension RankedIndex.Delta: Sendable where ID: Sendable {}
extension RankedIndex: Sendable where ID: Sendable, SortKey: Sendable, Element: Sendable {}
