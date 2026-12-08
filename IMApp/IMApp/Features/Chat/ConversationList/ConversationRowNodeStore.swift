import Foundation
import Observation

/// 单行会话的可观察节点。
///
/// 仅在当前行对应的数据真正发生变化时触发 SwiftUI 重绘，
/// 避免滚动冻结或纯内容更新时连带重算外层 `ScrollView` / `LazyVStack` / `ForEach`。
@MainActor
@Observable
final class ConversationRowNode {
    let id: String
    private(set) var item: ConversationListItem

    init(item: ConversationListItem) {
        self.id = item.id
        self.item = item
    }

    func update(ifChanged next: ConversationListItem) {
        if item != next {
            item = next
        }
    }
}

/// 基于弱引用表的按需单行 `@Observable` 节点池。
///
/// - 行视图持有自身 `ConversationRowNode` 的强引用，节点池只保存弱引用；
/// - SwiftUI 回收离屏行视图时，节点由 ARC 自动释放，并在同步时自动清理死条目，
///   彻底杜绝大列表长距离滚动下的节点泄漏，也无需依赖脆弱的 `onAppear` / `onDisappear` 手动引用计数。
@MainActor
final class ConversationRowNodeStore {
    private struct WeakBox {
        weak var value: ConversationRowNode?
    }

    private var boxes: [String: WeakBox] = [:]

    /// 当前仍被视图强引用存活的节点数量。
    var liveCount: Int {
        boxes.values.reduce(into: 0) { count, box in
            if box.value != nil { count += 1 }
        }
    }

    /// 获取或按需创建指定房间的可观察节点。
    func node(for roomID: String, initial: () -> ConversationListItem?) -> ConversationRowNode? {
        if let existing = boxes[roomID]?.value {
            return existing
        }
        guard let item = initial() else { return nil }
        let created = ConversationRowNode(item: item)
        boxes[roomID] = WeakBox(value: created)
        return created
    }

    /// 仅向当前存活的 `@Observable` 行节点推送最新实体（`O(v)`），顺带清理已释放的弱引用槽位。
    func syncMountedNodes(from lookup: (String) -> ConversationListItem?) {
        var deadIDs: [String] = []
        for (roomID, box) in boxes {
            guard let node = box.value else {
                deadIDs.append(roomID)
                continue
            }
            if let latest = lookup(roomID) {
                node.update(ifChanged: latest)
            }
        }
        for id in deadIDs {
            boxes.removeValue(forKey: id)
        }
    }

    /// 主动清理已释放的弱引用条目。
    func prune() {
        boxes = boxes.filter { $0.value.value != nil }
    }

    func removeAll() {
        boxes.removeAll(keepingCapacity: false)
    }
}
