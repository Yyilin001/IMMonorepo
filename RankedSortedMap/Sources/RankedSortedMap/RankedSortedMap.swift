/// 基于数组池（Arena）的顺序统计 Treap（Order Statistic Treap）。
///
/// 零第三方与平台依赖，所有树节点连续存放在 `ContiguousArray` 中，用 `Int32` 下标代替
/// 对象引用，避免每节点一次堆分配与 ARC 计数开销，同时天然满足值语义与 `Sendable`。
///
/// - 期望复杂度：
///   - `insert` / `removeValue` / `value(forKey:)` / `rank(of:)` / `element(at:)`: `O(log n)`
///   - `slice(offset:limit:)` / `prefix(_:)`: `O(log n + k)`
///   - `rebuild(fromSorted:)`: 已有序输入 `O(n)`（单调栈构建笛卡尔树）
public struct RankedSortedMap<Key: Comparable, Value> {
    private static var none: Int32 { -1 }

    fileprivate struct Entry {
        var key: Key
        var value: Value
    }

    fileprivate struct Node {
        var entry: Entry?
        var priority: UInt64
        var left: Int32
        var right: Int32
        var size: Int32
    }

    private struct SplitMix64: Sendable {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private var nodes: ContiguousArray<Node> = []
    private var freeList: [Int32] = []
    private var root: Int32 = -1
    private var prng: SplitMix64

    public init(seed: UInt64 = 0x9E37_79B9_7F4A_7C15) {
        self.prng = SplitMix64(seed: seed)
    }

    public var count: Int {
        Int(subtreeSize(of: root))
    }

    public var isEmpty: Bool {
        root == Self.none
    }

    /// 预分配节点容量。
    public mutating func reserveCapacity(_ minimumCapacity: Int) {
        nodes.reserveCapacity(minimumCapacity)
    }

    /// 清空全部元素。
    public mutating func removeAll(keepingCapacity: Bool = false) {
        nodes.removeAll(keepingCapacity: keepingCapacity)
        freeList.removeAll(keepingCapacity: keepingCapacity)
        root = Self.none
    }

    /// 以有序序列在 `O(n)` 时间内重建整棵 Treap（单调栈构建笛卡尔树）。
    ///
    /// 若输入并非严格递增，则自动无缝回退到逐条插入，保证树不变式绝不被破坏。
    public mutating func rebuild<S: Sequence>(fromSorted elements: S) where S.Element == (Key, Value) {
        removeAll(keepingCapacity: true)
        var stack: [Int32] = []
        var previousKey: Key?
        var fellBackToInsert = false

        for (key, value) in elements {
            if fellBackToInsert {
                _ = insert(value, forKey: key)
                continue
            }
            if let previousKey, !(previousKey < key) {
                while let popped = stack.popLast() {
                    pull(popped)
                    if stack.isEmpty {
                        root = popped
                    }
                }
                fellBackToInsert = true
                _ = insert(value, forKey: key)
                continue
            }
            previousKey = key

            let index = allocateNode(key: key, value: value)
            let priority = nodes[Int(index)].priority
            var lastPopped = Self.none
            while let top = stack.last, nodes[Int(top)].priority < priority {
                lastPopped = stack.removeLast()
                pull(lastPopped)
            }
            nodes[Int(index)].left = lastPopped
            if let parent = stack.last {
                nodes[Int(parent)].right = index
            }
            stack.append(index)
        }

        if !fellBackToInsert {
            while let popped = stack.popLast() {
                pull(popped)
                if stack.isEmpty {
                    root = popped
                }
            }
        }
    }

    /// 插入或更新指定键的值；若键已存在则原地替换并返回旧值。
    @discardableResult
    public mutating func insert(_ value: Value, forKey key: Key) -> Value? {
        let (less, greaterOrEqual) = split(root, lessThan: key)
        let (equal, greater) = split(greaterOrEqual, lessThanOrEqual: key)
        if equal != Self.none {
            let old = nodes[Int(equal)].entry!.value
            nodes[Int(equal)].entry = Entry(key: key, value: value)
            root = merge(merge(less, equal), greater)
            return old
        }
        let created = allocateNode(key: key, value: value)
        root = merge(merge(less, created), greater)
        return nil
    }

    /// 删除指定键并返回其旧值；键不存在时返回 `nil`。
    @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        let (less, greaterOrEqual) = split(root, lessThan: key)
        let (equal, greater) = split(greaterOrEqual, lessThanOrEqual: key)
        guard equal != Self.none else {
            root = merge(less, greater)
            return nil
        }
        let removed = nodes[Int(equal)].entry!.value
        freeNode(equal)
        root = merge(less, greater)
        if root == Self.none {
            nodes.removeAll(keepingCapacity: true)
            freeList.removeAll(keepingCapacity: true)
        }
        return removed
    }

    /// 按键查询值，期望 `O(log n)`。
    public func value(forKey key: Key) -> Value? {
        var current = root
        while current != Self.none {
            let entry = nodes[Int(current)].entry!
            if key < entry.key {
                current = nodes[Int(current)].left
            } else if entry.key < key {
                current = nodes[Int(current)].right
            } else {
                return entry.value
            }
        }
        return nil
    }

    /// 获取键在有序集合中的 0-based 排名；键不存在时返回 `nil`。期望 `O(log n)`。
    public func rank(of key: Key) -> Int? {
        var current = root
        var accumulated = 0
        while current != Self.none {
            let node = nodes[Int(current)]
            let entry = node.entry!
            if key < entry.key {
                current = node.left
            } else if entry.key < key {
                accumulated += Int(subtreeSize(of: node.left)) + 1
                current = node.right
            } else {
                return accumulated + Int(subtreeSize(of: node.left))
            }
        }
        return nil
    }

    /// 获取第 `index`（0-based）个键值对；越界返回 `nil`。期望 `O(log n)`。
    public func element(at index: Int) -> (key: Key, value: Value)? {
        guard index >= 0, index < count else { return nil }
        var current = root
        var remaining = index
        while current != Self.none {
            let node = nodes[Int(current)]
            let leftCount = Int(subtreeSize(of: node.left))
            if remaining < leftCount {
                current = node.left
            } else if remaining == leftCount {
                let entry = node.entry!
                return (entry.key, entry.value)
            } else {
                remaining -= leftCount + 1
                current = node.right
            }
        }
        return nil
    }

    /// 获取第 `index`（0-based）个值；越界返回 `nil`。期望 `O(log n)`。
    public func value(at index: Int) -> Value? {
        element(at: index)?.value
    }

    /// 获取前 `maxLength` 个有序键值对，复杂度 `O(log n + k)`。
    public func prefix(_ maxLength: Int) -> [(key: Key, value: Value)] {
        slice(offset: 0, limit: maxLength)
    }

    /// 获取从 `offset` 开始、最多 `limit` 个有序键值对，复杂度 `O(log n + k)`。
    public func slice(offset: Int, limit: Int) -> [(key: Key, value: Value)] {
        guard limit > 0, offset < count else { return [] }
        let start = max(0, offset)
        let targetCount = min(limit, count - start)
        var result: [(key: Key, value: Value)] = []
        result.reserveCapacity(targetCount)
        collectSlice(node: root, remainingSkip: start, limit: targetCount, into: &result)
        return result
    }

    /// 按键升序返回全部值，`O(n)`。
    public func orderedValues() -> [Value] {
        var result: [Value] = []
        result.reserveCapacity(count)
        inOrderValues(root, into: &result)
        return result
    }

    /// 按键升序返回全部键值对，`O(n)`。
    public func orderedElements() -> [(key: Key, value: Value)] {
        var result: [(key: Key, value: Value)] = []
        result.reserveCapacity(count)
        inOrderElements(root, into: &result)
        return result
    }

    // MARK: - Internal Treap Primitives

    private func subtreeSize(of index: Int32) -> Int32 {
        index == Self.none ? 0 : nodes[Int(index)].size
    }

    private mutating func pull(_ index: Int32) {
        let left = nodes[Int(index)].left
        let right = nodes[Int(index)].right
        nodes[Int(index)].size = 1 + subtreeSize(of: left) + subtreeSize(of: right)
    }

    private mutating func allocateNode(key: Key, value: Value) -> Int32 {
        let priority = prng.next()
        let node = Node(
            entry: Entry(key: key, value: value),
            priority: priority,
            left: Self.none,
            right: Self.none,
            size: 1
        )
        if let reused = freeList.popLast() {
            nodes[Int(reused)] = node
            return reused
        }
        let index = Int32(nodes.count)
        nodes.append(node)
        return index
    }

    private mutating func freeNode(_ index: Int32) {
        nodes[Int(index)].entry = nil
        nodes[Int(index)].left = Self.none
        nodes[Int(index)].right = Self.none
        nodes[Int(index)].size = 0
        freeList.append(index)
    }

    /// 拆分为 `(< key, >= key)` 两棵子树。
    private mutating func split(_ index: Int32, lessThan key: Key) -> (Int32, Int32) {
        guard index != Self.none else { return (Self.none, Self.none) }
        let nodeKey = nodes[Int(index)].entry!.key
        if nodeKey < key {
            let right = nodes[Int(index)].right
            let (rl, rr) = split(right, lessThan: key)
            nodes[Int(index)].right = rl
            pull(index)
            return (index, rr)
        } else {
            let left = nodes[Int(index)].left
            let (ll, lr) = split(left, lessThan: key)
            nodes[Int(index)].left = lr
            pull(index)
            return (ll, index)
        }
    }

    /// 拆分为 `(<= key, > key)` 两棵子树。
    private mutating func split(_ index: Int32, lessThanOrEqual key: Key) -> (Int32, Int32) {
        guard index != Self.none else { return (Self.none, Self.none) }
        let nodeKey = nodes[Int(index)].entry!.key
        if !(key < nodeKey) {
            let right = nodes[Int(index)].right
            let (rl, rr) = split(right, lessThanOrEqual: key)
            nodes[Int(index)].right = rl
            pull(index)
            return (index, rr)
        } else {
            let left = nodes[Int(index)].left
            let (ll, lr) = split(left, lessThanOrEqual: key)
            nodes[Int(index)].left = lr
            pull(index)
            return (ll, index)
        }
    }

    private mutating func merge(_ left: Int32, _ right: Int32) -> Int32 {
        if left == Self.none { return right }
        if right == Self.none { return left }
        if nodes[Int(left)].priority >= nodes[Int(right)].priority {
            let mergedRight = merge(nodes[Int(left)].right, right)
            nodes[Int(left)].right = mergedRight
            pull(left)
            return left
        } else {
            let mergedLeft = merge(left, nodes[Int(right)].left)
            nodes[Int(right)].left = mergedLeft
            pull(right)
            return right
        }
    }

    private func inOrderValues(_ index: Int32, into result: inout [Value]) {
        guard index != Self.none else { return }
        let node = nodes[Int(index)]
        inOrderValues(node.left, into: &result)
        result.append(node.entry!.value)
        inOrderValues(node.right, into: &result)
    }

    private func inOrderElements(_ index: Int32, into result: inout [(key: Key, value: Value)]) {
        guard index != Self.none else { return }
        let node = nodes[Int(index)]
        inOrderElements(node.left, into: &result)
        let entry = node.entry!
        result.append((entry.key, entry.value))
        inOrderElements(node.right, into: &result)
    }

    private func collectSlice(
        node index: Int32,
        remainingSkip: Int,
        limit: Int,
        into result: inout [(key: Key, value: Value)]
    ) {
        guard index != Self.none, result.count < limit else { return }
        let node = nodes[Int(index)]
        let leftCount = Int(subtreeSize(of: node.left))
        if remainingSkip < leftCount {
            collectSlice(node: node.left, remainingSkip: remainingSkip, limit: limit, into: &result)
        }
        guard result.count < limit else { return }
        if remainingSkip <= leftCount {
            let entry = node.entry!
            result.append((entry.key, entry.value))
        }
        guard result.count < limit else { return }
        let nextSkip = max(0, remainingSkip - leftCount - 1)
        collectSlice(node: node.right, remainingSkip: nextSkip, limit: limit, into: &result)
    }

    /// 验证 BST 有序性、最大堆优先级与子树大小不变式，主要用于测试与诊断。
    public func verifyInvariants() -> Bool {
        func check(_ index: Int32, minKey: Key?, maxKey: Key?) -> (valid: Bool, size: Int32) {
            guard index != Self.none else { return (true, 0) }
            let node = nodes[Int(index)]
            guard let entry = node.entry else { return (false, 0) }
            if let minKey, !(minKey < entry.key) { return (false, 0) }
            if let maxKey, !(entry.key < maxKey) { return (false, 0) }
            if node.left != Self.none, nodes[Int(node.left)].priority > node.priority { return (false, 0) }
            if node.right != Self.none, nodes[Int(node.right)].priority > node.priority { return (false, 0) }
            let left = check(node.left, minKey: minKey, maxKey: entry.key)
            guard left.valid else { return (false, 0) }
            let right = check(node.right, minKey: entry.key, maxKey: maxKey)
            guard right.valid else { return (false, 0) }
            let expectedSize = 1 + left.size + right.size
            return (node.size == expectedSize, expectedSize)
        }
        let result = check(root, minKey: nil, maxKey: nil)
        return result.valid && Int(result.size) == count
    }
}

extension RankedSortedMap: Sendable where Key: Sendable, Value: Sendable {}
extension RankedSortedMap.Entry: Sendable where Key: Sendable, Value: Sendable {}
extension RankedSortedMap.Node: Sendable where Key: Sendable, Value: Sendable {}
