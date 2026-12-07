import Foundation
import Testing
@testable import RankedSortedMap
@testable import RankedSortedMapSwiftUI

struct RankedSnapshotRowsTests {
    private struct Item: Equatable, Sendable {
        let id: String
        var score: Int
        var text: String
    }

    private struct SortKey: Comparable, Sendable {
        let score: Int
        let id: String
        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.id < rhs.id
        }
    }

    @Test("RankedSnapshotRows 在冻结态下按 membershipVersion O(1) 复用顺序并在增删时收敛")
    func frozenRowsReuseAndReconciliation() {
        var index = RankedIndex<String, SortKey, Item>()
        index.replaceAll([
            Item(id: "a", score: 30, text: "A"),
            Item(id: "b", score: 20, text: "B"),
            Item(id: "c", score: 10, text: "C"),
        ], id: \.id, sortKey: { SortKey(score: $0.score, id: $0.id) })

        let direct = RankedSnapshotRows.direct(index.collection())
        #expect(direct.map(\.id) == ["a", "b", "c"])

        // c 跃升首位：membershipVersion 不变，冻结态复用 ["a", "b", "c"] 并更新 c 内容
        index.applyDelta(
            requestedIDs: ["c"],
            fetched: [Item(id: "c", score: 100, text: "C-top")],
            id: \.id,
            sortKey: { SortKey(score: $0.score, id: $0.id) }
        )
        let frozen1 = RankedSnapshotRows.freezing(previous: direct, next: index.collection())
        guard case let .frozen(ids1, _, _) = frozen1.storage else {
            Issue.record("Expected .frozen storage")
            return
        }
        #expect(ids1 == ["a", "b", "c"])
        #expect(frozen1[2].text == "C-top")

        // 删除 b 并新增 d：membershipVersion 变化，b 移除、d 追加到末尾
        index.applyDelta(
            requestedIDs: ["b", "d"],
            fetched: [Item(id: "d", score: 200, text: "D-new")],
            id: \.id,
            sortKey: { SortKey(score: $0.score, id: $0.id) }
        )
        let frozen2 = RankedSnapshotRows.freezing(previous: frozen1, next: index.collection())
        #expect(frozen2.map(\.id) == ["a", "c", "d"])
    }

    @MainActor
    @Test("RankedSnapshotPresentation 支持按帧合并、滚动冻结与恢复最新排序")
    func presentationFrameCoalescingAndFreezeResume() async throws {
        var index = RankedIndex<String, SortKey, Item>()
        index.replaceAll([
            Item(id: "a", score: 20, text: "A"),
            Item(id: "b", score: 10, text: "B"),
        ], id: \.id, sortKey: { SortKey(score: $0.score, id: $0.id) })

        let frames = RankedFrameDriver(automatic: false)
        let presentation = RankedSnapshotPresentation<Int, String, Item>(frames: frames)
        let task = Task { await presentation.run() }
        defer { task.cancel() }

        presentation.submit(.init(key: 1, collection: index.collection()))
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        #expect(presentation.snapshot.rows.map(\.id) == ["a", "b"])

        // 离开顶部冻结排序
        presentation.setOrderFrozen(true)
        index.applyDelta(
            requestedIDs: ["b"],
            fetched: [Item(id: "b", score: 50, text: "B-promoted")],
            id: \.id,
            sortKey: { SortKey(score: $0.score, id: $0.id) }
        )
        presentation.submit(.init(key: 2, collection: index.collection()))
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        #expect(presentation.snapshot.key == 2)
        #expect(presentation.snapshot.rows.map(\.id) == ["a", "b"])
        #expect(presentation.snapshot.rows[1].text == "B-promoted")

        // 回到顶部恢复最新排序
        presentation.setOrderFrozen(false)
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        #expect(presentation.snapshot.rows.map(\.id) == ["b", "a"])

        // 过滤态返回 .materialized
        presentation.submit(.init(key: 3, collection: index.collection(), filter: { $0.text.contains("promoted") }))
        try await waitUntil { frames.hasPendingFrame }
        frames.commitFrame()
        guard case .materialized = presentation.snapshot.rows.storage else {
            Issue.record("Expected .materialized storage for filtered input")
            return
        }
        #expect(presentation.snapshot.rows.map(\.id) == ["b"])
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for condition")
    }
}
