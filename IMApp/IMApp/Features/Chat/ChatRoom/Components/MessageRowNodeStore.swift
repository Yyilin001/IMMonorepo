import Foundation
import IMClientKit
import IMCore
import Observation

/// 单条聊天时间线行的独立 `@Observable` 节点。
///
/// 仅被当前可见行视图强引用持有；当单条消息发生编辑、撤回、reaction 或已读回执更新时，
/// 只更新该行的 `row`，外层 `ForEach(model.rowIDs)` 零重算。
@MainActor
@Observable
final class MessageRowNode {
    var row: MessageTimelineRow

    init(row: MessageTimelineRow) {
        self.row = row
    }
}

/// 基于弱引用（`WeakBox`）的单行消息节点池。
///
/// 视图滑出屏幕卸载后由 ARC 自动回收，无需手动清理或 LRU 上限。
@MainActor
final class MessageRowNodeStore {
    private struct WeakBox {
        weak var value: MessageRowNode?
    }

    private var boxes: [String: WeakBox] = [:]

    func node(for id: String, initial: () -> MessageTimelineRow?) -> MessageRowNode? {
        if let existing = boxes[id]?.value {
            return existing
        }
        guard let row = initial() else { return nil }
        let created = MessageRowNode(row: row)
        boxes[id] = WeakBox(value: created)
        return created
    }

    func sync(with rows: [MessageTimelineRow]) {
        guard !boxes.isEmpty else { return }
        var deadIDs: [String] = []
        for item in rows {
            guard let box = boxes[item.id] else { continue }
            guard let node = box.value else {
                deadIDs.append(item.id)
                continue
            }
            if node.row != item {
                node.row = item
            }
        }
        for id in deadIDs {
            if boxes[id]?.value == nil {
                boxes.removeValue(forKey: id)
            }
        }
    }

    /// 供测试验证当前内存中仍存活的强引用节点数。
    var liveNodeCount: Int {
        boxes.values.reduce(into: 0) { count, box in
            if box.value != nil { count += 1 }
        }
    }
}

/// 单个媒体资源的独立 `@Observable` 状态节点。
///
/// 替代直接观察 `ConversationDetailStore` 上的全局字典，确保下载或解码 1 张图片时
/// 仅重绘该媒体槽位，不扩散到屏幕上的其他消息气泡。
@MainActor
@Observable
final class MediaStateNode {
    var needsAuthorization = false
    var transfer: ManagedResourceTransfer?
    var downloadState: ConversationMediaDownloadState
    var previewState: ConversationMediaDownloadState?
    var initialPreview: SendableImage?

    init(
        downloadState: ConversationMediaDownloadState = .notDownloaded,
        previewState: ConversationMediaDownloadState? = nil,
        initialPreview: SendableImage? = nil
    ) {
        self.downloadState = downloadState
        self.previewState = previewState
        self.initialPreview = initialPreview
    }
}

/// 基于弱引用的媒体状态节点池。
@MainActor
final class MediaStateNodeStore {
    private struct WeakBox {
        weak var value: MediaStateNode?
    }

    private var boxes: [MediaID: WeakBox] = [:]

    func node(
        for mediaID: MediaID,
        downloadState: ConversationMediaDownloadState,
        previewState: ConversationMediaDownloadState?,
        initialPreview: SendableImage?
    ) -> MediaStateNode {
        if let existing = boxes[mediaID]?.value {
            return existing
        }
        let created = MediaStateNode(
            downloadState: downloadState,
            previewState: previewState,
            initialPreview: initialPreview
        )
        boxes[mediaID] = WeakBox(value: created)
        return created
    }

    func existing(for mediaID: MediaID) -> MediaStateNode? { boxes[mediaID]?.value }

    func setDownloadState(_ state: ConversationMediaDownloadState, for mediaID: MediaID) {
        guard let node = boxes[mediaID]?.value else {
            if boxes[mediaID] != nil { boxes.removeValue(forKey: mediaID) }
            return
        }
        if node.downloadState != state {
            node.downloadState = state
        }
    }

    func setPreviewState(_ state: ConversationMediaDownloadState?, for mediaID: MediaID) {
        guard let node = boxes[mediaID]?.value else {
            if boxes[mediaID] != nil { boxes.removeValue(forKey: mediaID) }
            return
        }
        if node.previewState != state {
            node.previewState = state
        }
    }

    func setInitialPreview(_ image: SendableImage?, for mediaID: MediaID) {
        guard let node = boxes[mediaID]?.value else {
            if boxes[mediaID] != nil { boxes.removeValue(forKey: mediaID) }
            return
        }
        node.initialPreview = image
    }

    func resetUnavailable(retaining visibleMediaIDs: Set<MediaID>) {
        guard !boxes.isEmpty else { return }
        var toRemove: [MediaID] = []
        for (mediaID, box) in boxes {
            guard let node = box.value else {
                toRemove.append(mediaID)
                continue
            }
            if !visibleMediaIDs.contains(mediaID) {
                node.needsAuthorization = false
                node.transfer = nil
                if node.downloadState != .notDownloaded { node.downloadState = .notDownloaded }
                if node.previewState != nil { node.previewState = nil }
                if node.initialPreview != nil { node.initialPreview = nil }
            }
        }
        for mediaID in toRemove {
            boxes.removeValue(forKey: mediaID)
        }
    }
}

/// 单条消息多选转发勾选状态的独立 `@Observable` 节点。
@MainActor
@Observable
final class ForwardSelectionNode {
    var isSelected: Bool

    init(isSelected: Bool = false) {
        self.isSelected = isSelected
    }
}

/// 基于弱引用的多选转发状态节点池，勾选 1 条消息仅重绘该行。
@MainActor
final class ForwardSelectionNodeStore {
    private struct WeakBox {
        weak var value: ForwardSelectionNode?
    }

    private var boxes: [String: WeakBox] = [:]

    func node(for messageID: String, isSelected: Bool) -> ForwardSelectionNode {
        if let existing = boxes[messageID]?.value {
            return existing
        }
        let created = ForwardSelectionNode(isSelected: isSelected)
        boxes[messageID] = WeakBox(value: created)
        return created
    }

    func setSelected(_ selected: Bool, for messageID: String) {
        guard let node = boxes[messageID]?.value else {
            if boxes[messageID] != nil { boxes.removeValue(forKey: messageID) }
            return
        }
        if node.isSelected != selected {
            node.isSelected = selected
        }
    }

    func clearAll() {
        var deadIDs: [String] = []
        for (id, box) in boxes {
            guard let node = box.value else {
                deadIDs.append(id)
                continue
            }
            if node.isSelected {
                node.isSelected = false
            }
        }
        for id in deadIDs {
            boxes.removeValue(forKey: id)
        }
    }
}
