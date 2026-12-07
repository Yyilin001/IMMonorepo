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

/// 按需托管当前已挂载/可见行的 `@Observable` 节点池。
///
/// - 不会为 50,000 条会话预分配 50,000 个对象，常驻数量与屏幕可见行数同量级（约 15～30 个）；
/// - 收到新快照时仅遍历已挂载节点做 `O(1)` 字典查找与精确更新，屏幕外消息产生零 UI 刷新。
@MainActor
final class ConversationRowNodeStore {
    private var nodes: [String: ConversationRowNode] = [:]
    private var mountCounts: [String: Int] = [:]

    var mountedCount: Int { nodes.count }

    /// 获取或按需创建指定房间的可观察节点。
    func node(for roomID: String, initial: () -> ConversationListItem?) -> ConversationRowNode? {
        if let existing = nodes[roomID] {
            return existing
        }
        guard let item = initial() else { return nil }
        let created = ConversationRowNode(item: item)
        nodes[roomID] = created
        return created
    }

    func mount(_ roomID: String) {
        mountCounts[roomID, default: 0] += 1
    }

    func unmount(_ roomID: String) {
        let remaining = (mountCounts[roomID] ?? 1) - 1
        if remaining <= 0 {
            mountCounts.removeValue(forKey: roomID)
            nodes.removeValue(forKey: roomID)
        } else {
            mountCounts[roomID] = remaining
        }
    }

    /// 仅对当前已挂载的行节点同步最新实体，`O(v)`（`v` 为可见行数）。
    func syncMountedNodes(from lookup: (String) -> ConversationListItem?) {
        for (roomID, node) in nodes {
            if let latest = lookup(roomID) {
                node.update(ifChanged: latest)
            }
        }
    }

    func removeAll() {
        nodes.removeAll(keepingCapacity: false)
        mountCounts.removeAll(keepingCapacity: false)
    }
}
