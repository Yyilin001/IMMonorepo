import Foundation
import Testing
@testable import RankedSortedMap

struct RankedSortedMapTests {
    @Test("基础插入、覆盖、删除、排名与按位访问")
    func basicOperationsAndOrderStatistics() {
        var map = RankedSortedMap<Int, String>(seed: 42)
        #expect(map.isEmpty)
        #expect(map.count == 0)
        #expect(map.rank(of: 10) == nil)
        #expect(map.element(at: 0) == nil)

        #expect(map.insert("thirty", forKey: 30) == nil)
        #expect(map.insert("ten", forKey: 10) == nil)
        #expect(map.insert("twenty", forKey: 20) == nil)
        #expect(map.insert("forty", forKey: 40) == nil)
        #expect(map.count == 4)
        #expect(map.verifyInvariants())

        #expect(map.orderedValues() == ["ten", "twenty", "thirty", "forty"])
        #expect(map.rank(of: 10) == 0)
        #expect(map.rank(of: 20) == 1)
        #expect(map.rank(of: 30) == 2)
        #expect(map.rank(of: 40) == 3)
        #expect(map.rank(of: 25) == nil)

        #expect(map.value(at: 0) == "ten")
        #expect(map.value(at: 2) == "thirty")
        #expect(map.value(at: 4) == nil)
        #expect(map.value(at: -1) == nil)

        // 覆盖已有键不改变数量与排名
        #expect(map.insert("TWENTY", forKey: 20) == "twenty")
        #expect(map.count == 4)
        #expect(map.value(forKey: 20) == "TWENTY")
        #expect(map.rank(of: 20) == 1)
        #expect(map.verifyInvariants())

        // 窗口切片
        #expect(map.prefix(2).map(\.value) == ["ten", "TWENTY"])
        #expect(map.slice(offset: 1, limit: 2).map(\.value) == ["TWENTY", "thirty"])
        #expect(map.slice(offset: 3, limit: 10).map(\.value) == ["forty"])
        #expect(map.slice(offset: 4, limit: 2).isEmpty)

        // 删除后排名与按位查询自动收敛
        #expect(map.removeValue(forKey: 20) == "TWENTY")
        #expect(map.removeValue(forKey: 999) == nil)
        #expect(map.count == 3)
        #expect(map.rank(of: 30) == 1)
        #expect(map.value(at: 1) == "thirty")
        #expect(map.verifyInvariants())

        map.removeAll()
        #expect(map.isEmpty)
        #expect(map.verifyInvariants())
    }

    @Test("有序序列 O(n) 笛卡尔树构建与乱序自动回退")
    func rebuildFromSortedAndUnsortedFallback() {
        var map = RankedSortedMap<Int, Int>(seed: 7)
        let sorted = (0..<500).map { ($0 * 2, $0) }
        map.rebuild(fromSorted: sorted)
        #expect(map.count == 500)
        #expect(map.verifyInvariants())
        #expect(map.rank(of: 0) == 0)
        #expect(map.rank(of: 500) == 250)
        #expect(map.value(at: 499) == 499)

        let unsorted = [(10, 1), (20, 2), (5, 3), (20, 4), (15, 5)]
        map.rebuild(fromSorted: unsorted)
        #expect(map.count == 4)
        #expect(map.verifyInvariants())
        #expect(map.orderedElements().map(\.key) == [5, 10, 15, 20])
        #expect(map.value(forKey: 20) == 4)
    }

    @Test("随机操作压力测试与有序数组参照完全一致")
    func randomizedFuzzMatchesSortedArrayReference() {
        var map = RankedSortedMap<Int, String>(seed: 12345)
        var reference: [Int: String] = [:]

        var state: UInt64 = 0xCAFE_BABE_1234_5678
        func nextRandom() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }

        for step in 0..<2_000 {
            let key = Int(nextRandom() % 300)
            let op = nextRandom() % 10
            if op < 6 {
                let value = "v\(step)"
                let oldMap = map.insert(value, forKey: key)
                let oldRef = reference.updateValue(value, forKey: key)
                #expect(oldMap == oldRef)
            } else {
                let oldMap = map.removeValue(forKey: key)
                let oldRef = reference.removeValue(forKey: key)
                #expect(oldMap == oldRef)
            }

            if step.isMultiple(of: 50) {
                #expect(map.verifyInvariants())
                let sortedKeys = reference.keys.sorted()
                #expect(map.count == sortedKeys.count)
                #expect(map.orderedElements().map(\.key) == sortedKeys)
                if !sortedKeys.isEmpty {
                    let probeIndex = Int(nextRandom() % UInt64(sortedKeys.count))
                    let probeKey = sortedKeys[probeIndex]
                    #expect(map.rank(of: probeKey) == probeIndex)
                    #expect(map.element(at: probeIndex)?.key == probeKey)
                    let sliceOffset = min(probeIndex, max(0, sortedKeys.count - 1))
                    let sliceLimit = 10
                    let expectedSlice = Array(sortedKeys[sliceOffset..<min(sortedKeys.count, sliceOffset + sliceLimit)])
                    #expect(map.slice(offset: sliceOffset, limit: sliceLimit).map(\.key) == expectedSlice)
                }
            }
        }
        #expect(map.verifyInvariants())
    }

    @Test("RankedIndex 与 RankedCollection 支持内容/排序解耦、membershipVersion 与窗口切片")
    func rankedIndexAndCollectionBehavior() {
        struct Record: Equatable, Sendable {
            let id: String
            var score: Int
            var label: String
        }
        struct Key: Comparable, Sendable {
            let score: Int
            let id: String
            static func < (lhs: Self, rhs: Self) -> Bool {
                lhs.score != rhs.score ? lhs.score > rhs.score : lhs.id < rhs.id
            }
        }

        var index = RankedIndex<String, Key, Record>()
        index.replaceAll([
            Record(id: "a", score: 10, label: "A"),
            Record(id: "b", score: 30, label: "B"),
            Record(id: "c", score: 20, label: "C"),
        ], id: \.id, sortKey: { Key(score: $0.score, id: $0.id) })

        let version0 = index.membershipVersion
        let initial = index.collection()
        #expect(initial.map(\.id) == ["b", "c", "a"])
        #expect(!initial.hasMore)

        let window2 = index.collection(limit: 2)
        #expect(window2.count == 2)
        #expect(window2.totalCount == 3)
        #expect(window2.hasMore)
        #expect(window2[0].id == "b" && window2[1].id == "c")

        // 仅内容变更：membershipVersion 不变，顺序不变
        let contentDelta = index.applyDelta(
            requestedIDs: ["a"],
            fetched: [Record(id: "a", score: 10, label: "A2")],
            id: \.id,
            sortKey: { Key(score: $0.score, id: $0.id) }
        )
        #expect(!contentDelta.didChangeOrder)
        #expect(contentDelta.contentUpdatedIDs == ["a"])
        #expect(index.membershipVersion == version0)
        #expect(index.collection().orderedIDs == ["b", "c", "a"])
        #expect(index.element(for: "a")?.label == "A2")

        // 排序变更：membershipVersion 不变，原地更新顺序
        let reorderDelta = index.applyDelta(
            requestedIDs: ["a"],
            fetched: [Record(id: "a", score: 50, label: "A3")],
            id: \.id,
            sortKey: { Key(score: $0.score, id: $0.id) }
        )
        #expect(reorderDelta.didChangeOrder)
        #expect(reorderDelta.reorderedIDs == ["a"])
        #expect(index.membershipVersion == version0)
        #expect(index.collection().orderedIDs == ["a", "b", "c"])
        #expect(index.rank(of: "a", sortKey: { Key(score: $0.score, id: $0.id) }) == 0)

        // 增删成员：membershipVersion 递增
        let mutateDelta = index.applyDelta(
            requestedIDs: ["c", "d"],
            fetched: [Record(id: "d", score: 40, label: "D")],
            id: \.id,
            sortKey: { Key(score: $0.score, id: $0.id) }
        )
        #expect(mutateDelta.removedIDs == ["c"])
        #expect(mutateDelta.insertedIDs == ["d"])
        #expect(index.membershipVersion != version0)
        #expect(index.collection().orderedIDs == ["a", "d", "b"])
    }

    @Test("Arena Treap 与有序数组在多规模全场景下的性能对比")
    func benchmarkArenaTreapVsSortedArray() {
        struct BenchKey: Comparable {
            let isPinned: Bool
            let timestamp: Int64
            let id: Int64
            static func < (lhs: Self, rhs: Self) -> Bool {
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
                if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
                return lhs.id < rhs.id
            }
        }

        func binarySearch(_ key: BenchKey, in arr: [(BenchKey, Int64)]) -> Int {
            var lo = 0, hi = arr.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if arr[mid].0 < key { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        func formatMs(_ duration: Duration) -> String {
            let ms = Double(duration.components.seconds) * 1_000
                + Double(duration.components.attoseconds) / 1e15
            return String(format: "%.2fms", ms)
        }

        #if DEBUG
        let scales = [100, 1_000, 10_000]
        let ops = 100
        #else
        let scales = [100, 1_000, 10_000, 50_000, 100_000]
        let ops = 500
        #endif

        let clock = ContinuousClock()
        for count in scales {
            let initial: [(BenchKey, Int64)] = (0..<Int64(count)).map { i in
                (BenchKey(isPinned: false, timestamp: Int64(count) - i, id: i), i)
            }
            let baseKeys = Dictionary(uniqueKeysWithValues: initial.map { ($0.1, $0.0) })

            var treap = RankedSortedMap<BenchKey, Int64>(seed: 99)
            let treapBuild = clock.measure { treap.rebuild(fromSorted: initial) }
            var treapKeys = baseKeys

            var array = initial
            var arrayKeys = baseKeys

            let treapGrow = clock.measure {
                for step in 0..<Int64(ops) {
                    let newID = Int64(count) + step
                    let key = BenchKey(isPinned: false, timestamp: Int64(count) + step + 1, id: newID)
                    treapKeys[newID] = key
                    _ = treap.insert(newID, forKey: key)
                }
            }
            let arrayGrow = clock.measure {
                for step in 0..<Int64(ops) {
                    let newID = Int64(count) + step
                    let key = BenchKey(isPinned: false, timestamp: Int64(count) + step + 1, id: newID)
                    arrayKeys[newID] = key
                    let idx = binarySearch(key, in: array)
                    array.insert((key, newID), at: idx)
                }
            }

            let treapPromote = clock.measure {
                for step in 0..<Int64(ops) {
                    let targetID = Int64(count - 1) - (step % Int64(min(count, 100)))
                    if let old = treapKeys[targetID] {
                        _ = treap.removeValue(forKey: old)
                    }
                    let newKey = BenchKey(isPinned: false, timestamp: Int64(count + ops) + step + 1, id: targetID)
                    treapKeys[targetID] = newKey
                    _ = treap.insert(targetID, forKey: newKey)
                    _ = treap.rank(of: newKey)
                }
            }
            let arrayPromote = clock.measure {
                for step in 0..<Int64(ops) {
                    let targetID = Int64(count - 1) - (step % Int64(min(count, 100)))
                    if let old = arrayKeys[targetID] {
                        let oldIdx = binarySearch(old, in: array)
                        if oldIdx < array.count && array[oldIdx].0 == old {
                            array.remove(at: oldIdx)
                        }
                    }
                    let newKey = BenchKey(isPinned: false, timestamp: Int64(count + ops) + step + 1, id: targetID)
                    arrayKeys[targetID] = newKey
                    let newIdx = binarySearch(newKey, in: array)
                    array.insert((newKey, targetID), at: newIdx)
                }
            }

            let pinCount = min(ops / 2, count)
            let treapPin = clock.measure {
                for _ in 0..<2 {
                    for step in 0..<Int64(pinCount) {
                        let targetID = Int64(count / 2) + (step % Int64(max(1, count / 2)))
                        if let old = treapKeys[targetID] {
                            _ = treap.removeValue(forKey: old)
                            let toggled = BenchKey(isPinned: !old.isPinned, timestamp: old.timestamp, id: targetID)
                            treapKeys[targetID] = toggled
                            _ = treap.insert(targetID, forKey: toggled)
                        }
                    }
                }
            }
            let arrayPin = clock.measure {
                for _ in 0..<2 {
                    for step in 0..<Int64(pinCount) {
                        let targetID = Int64(count / 2) + (step % Int64(max(1, count / 2)))
                        if let old = arrayKeys[targetID] {
                            let oldIdx = binarySearch(old, in: array)
                            if oldIdx < array.count && array[oldIdx].0 == old { array.remove(at: oldIdx) }
                            let toggled = BenchKey(isPinned: !old.isPinned, timestamp: old.timestamp, id: targetID)
                            arrayKeys[targetID] = toggled
                            let newIdx = binarySearch(toggled, in: array)
                            array.insert((toggled, targetID), at: newIdx)
                        }
                    }
                }
            }

            let deleteCount = min(ops, count / 2)
            let treapDelete = clock.measure {
                for step in 0..<Int64(deleteCount) {
                    let targetID = Int64(count) + step
                    if let old = treapKeys.removeValue(forKey: targetID) {
                        _ = treap.removeValue(forKey: old)
                    }
                }
            }
            let arrayDelete = clock.measure {
                for step in 0..<Int64(deleteCount) {
                    let targetID = Int64(count) + step
                    if let old = arrayKeys.removeValue(forKey: targetID) {
                        let oldIdx = binarySearch(old, in: array)
                        if oldIdx < array.count && array[oldIdx].0 == old {
                            array.remove(at: oldIdx)
                        }
                    }
                }
            }

            let treapPrefix = clock.measure {
                for _ in 0..<ops {
                    _ = treap.prefix(50)
                }
            }

            #expect(treap.verifyInvariants())
            #expect(treap.count == array.count)
            #expect(treap.orderedValues() == array.map(\.1))
            print(
                "[Scale n=\(count), ops=\(ops)] "
                    + "Build(T)=\(formatMs(treapBuild)) | "
                    + "Grow: T=\(formatMs(treapGrow)) A=\(formatMs(arrayGrow)) | "
                    + "Promote: T=\(formatMs(treapPromote)) A=\(formatMs(arrayPromote)) | "
                    + "Pin/Unpin: T=\(formatMs(treapPin)) A=\(formatMs(arrayPin)) | "
                    + "Delete: T=\(formatMs(treapDelete)) A=\(formatMs(arrayDelete)) | "
                    + "Prefix50(T)=\(formatMs(treapPrefix))"
            )
        }
    }
}
