/// 满足 `RandomAccessCollection` 的 `O(1)` 契约的通用零拷贝快照行集合。
///
/// - `.direct`：非过滤、未冻结的热路径，直接零拷贝引用 `RankedCollection`；
/// - `.frozen`：滚动冻结态，成员集合未增删（`membershipVersion` 不变）时 `O(1)` 复用 `frozenIDs` 并替换最新 `elements`；
/// - `.materialized`：搜索过滤或外部物化结果的数组形态。
public struct RankedSnapshotRows<ID: Hashable, Element>: RandomAccessCollection {
    public typealias Index = Int

    public enum Storage {
        case direct(RankedCollection<ID, Element>)
        case frozen(frozenIDs: [ID], elements: [ID: Element], membershipVersion: UInt64)
        case materialized([Element])
    }

    public let storage: Storage

    public static var empty: Self {
        Self(storage: .materialized([]))
    }

    public init(storage: Storage) {
        self.storage = storage
    }

    public init(_ elements: [Element]) {
        self.storage = .materialized(elements)
    }

    public static func direct(_ collection: RankedCollection<ID, Element>) -> Self {
        Self(storage: .direct(collection))
    }

    /// 基于上一次快照顺序构造冻结视图：
    /// - 当成员集合未增删（`membershipVersion` 与数量一致）时，`O(1)` 直接复用冻结顺序并替换最新实体字典；
    /// - 当成员发生增删时，保留原有存活成员的顺序并把新增成员追加到末尾。
    public static func freezing(
        previous: Self,
        next: RankedCollection<ID, Element>
    ) -> Self {
        switch previous.storage {
        case let .direct(prevCollection):
            if prevCollection.membershipVersion == next.membershipVersion,
               prevCollection.count == next.count {
                return Self(storage: .frozen(
                    frozenIDs: prevCollection.orderedIDs,
                    elements: next.elements,
                    membershipVersion: next.membershipVersion
                ))
            }
            let reconciled = reconcileFrozenIDs(previousIDs: prevCollection.orderedIDs, next: next)
            return Self(storage: .frozen(
                frozenIDs: reconciled,
                elements: next.elements,
                membershipVersion: next.membershipVersion
            ))

        case let .frozen(prevFrozenIDs, _, prevVersion):
            if prevVersion == next.membershipVersion,
               prevFrozenIDs.count == next.count {
                return Self(storage: .frozen(
                    frozenIDs: prevFrozenIDs,
                    elements: next.elements,
                    membershipVersion: next.membershipVersion
                ))
            }
            let reconciled = reconcileFrozenIDs(previousIDs: prevFrozenIDs, next: next)
            return Self(storage: .frozen(
                frozenIDs: reconciled,
                elements: next.elements,
                membershipVersion: next.membershipVersion
            ))

        case .materialized:
            return Self(storage: .direct(next))
        }
    }

    public var startIndex: Int { 0 }

    public var endIndex: Int {
        switch storage {
        case let .direct(collection): collection.count
        case let .frozen(frozenIDs, _, _): frozenIDs.count
        case let .materialized(elements): elements.count
        }
    }

    public subscript(position: Int) -> Element {
        switch storage {
        case let .direct(collection):
            return collection[position]
        case let .frozen(frozenIDs, elements, _):
            return elements[frozenIDs[position]]!
        case let .materialized(elements):
            return elements[position]
        }
    }

    private static func reconcileFrozenIDs(
        previousIDs: [ID],
        next: RankedCollection<ID, Element>
    ) -> [ID] {
        var kept: [ID] = []
        kept.reserveCapacity(next.count)
        var seen = Set<ID>(minimumCapacity: next.count)
        for id in previousIDs where next.elements[id] != nil {
            if seen.insert(id).inserted {
                kept.append(id)
            }
        }
        if kept.count < next.count {
            for id in next.orderedIDs where seen.insert(id).inserted {
                kept.append(id)
            }
        }
        return kept
    }
}

extension RankedSnapshotRows: Equatable where Element: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case let (.direct(l), .direct(r)):
            return l == r
        case let (.frozen(lf, le, _), .frozen(rf, re, _)):
            if lf == rf && le == re { return true }
            return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy(==)
        case let (.materialized(l), .materialized(r)):
            return l == r
        default:
            return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy(==)
        }
    }
}

extension RankedSnapshotRows.Storage: Sendable where ID: Sendable, Element: Sendable {}
extension RankedSnapshotRows: Sendable where ID: Sendable, Element: Sendable {}
