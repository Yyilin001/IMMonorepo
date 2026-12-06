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

        func sameList(as other: Key?) -> Bool {
            archived == other?.archived && query == other?.query
        }
    }

    struct Input: Sendable {
        let key: Key
        let conversations: [ConversationListItem]
        let pending: [DirectRoomPending]
    }

    let key: Key?
    let hasUnfilteredRows: Bool
    let rows: [Row]
    static let empty = Self(key: nil, hasUnfilteredRows: false, rows: [])
}

actor ConversationListSnapshotBuilder {
    func build(_ input: ConversationListSnapshot.Input,
               preserving previous: ConversationListSnapshot? = nil) throws -> ConversationListSnapshot {
        let query = input.key.query.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows: [ConversationListSnapshot.Row] = []
        if !input.key.archived && !input.pending.isEmpty {
            rows = ConversationListStore.pendingDirectRequests(input.pending, conversations: input.conversations).map {
                .pending($0, status: ConversationListStore.directConversationRequestStatus($0))
            }
        }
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
        return .init(key: input.key, hasUnfilteredRows: hasRows, rows: rows)
    }
}

@MainActor
@Observable
final class ConversationSnapshotPresentation {
    private(set) var snapshot = ConversationListSnapshot.empty
    private(set) var isOrderFrozen = false
    @ObservationIgnored private var orderGeneration: UInt64 = 0
    @ObservationIgnored private let builder = ConversationListSnapshotBuilder()
    @ObservationIgnored private let frames: ConversationFrameDriver
    @ObservationIgnored private var latestInput: ConversationListSnapshot.Input?
    @ObservationIgnored private var input: AsyncStream<ConversationListSnapshot.Input>.Continuation?
    @ObservationIgnored private var pending: ConversationListSnapshot?
    @ObservationIgnored private var session: UUID?
    @ObservationIgnored private(set) var stagedCount = 0

    init(frames: ConversationFrameDriver = .init()) { self.frames = frames }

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
