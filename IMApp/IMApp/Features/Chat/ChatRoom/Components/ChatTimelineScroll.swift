import SwiftUI

/// Preserve an actual row's position even when prepending also evicts the window's tail.
/// For an aligned target, row.minY = anchor.y * (viewport.height - row.height).
struct ChatReadingAnchor {
    let id: String
    let alignment: UnitPoint
    let top: CGFloat

    static func capture(frames: [String: CGRect], height: CGFloat, retained: Set<String>) -> Self? {
        guard height > 0 else { return nil }
        let visible = frames.filter { retained.contains($0.key) && $0.value.maxY > 0 && $0.value.minY < height }
        let ordered = visible.sorted { $0.value.minY < $1.value.minY }
        for (id, frame) in ordered {
            let space = height - frame.height
            if abs(space) < 0.5 {
                if abs(frame.minY) < 1 { return .init(id: id, alignment: .top, top: frame.minY) }
            } else {
                let fraction = frame.minY / space
                if (0...1).contains(fraction) { return .init(id: id, alignment: .init(x: 0.5, y: fraction), top: frame.minY) }
            }
        }
        return ordered.first.map { .init(id: $0.key, alignment: .top, top: $0.value.minY) }
    }
}

/// Only the prefix is deferred while the user controls the scroll. A later projection
/// replaces the buffered window, including edits, withdrawals and pending acknowledgements.
struct ChatHistoryBuffer {
    private var held: [MessageTimelineRow]?

    mutating func stage(_ rows: [MessageTimelineRow], previousFirst: String?, deferPrefix: Bool)
        -> (rows: [MessageTimelineRow], prepending: Bool) {
        let count = previousFirst.flatMap { id in rows.firstIndex { $0.id == id } } ?? 0
        if deferPrefix && count > 0 {
            held = rows
            return (Array(rows.dropFirst(count)), false)
        }
        held = nil
        return (rows, count > 0)
    }

    mutating func deferWindow(_ rows: [MessageTimelineRow]) {
        held = rows
    }

    mutating func take() -> [MessageTimelineRow]? {
        defer { held = nil }
        return held
    }
}

private struct ChatRowFrame: Equatable {
    let rect: CGRect
    let contentY: CGFloat
    let revision: Int
}

private struct ChatFrames: PreferenceKey {
    static let defaultValue: [String: ChatRowFrame] = [:]
    static func reduce(value: inout [String: ChatRowFrame], nextValue: () -> [String: ChatRowFrame]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private enum ChatScrollTarget {
    case preserve(ChatReadingAnchor)
    case center(String)

    var id: String {
        switch self {
        case .preserve(let anchor): anchor.id
        case .center(let id): id
        }
    }

    func top(height: CGFloat, rowHeight: CGFloat) -> CGFloat {
        switch self {
        case .preserve(let anchor): anchor.top
        case .center: (height - rowHeight) / 2
        }
    }
}

@MainActor private final class ChatViewport {
    var frames: [String: ChatRowFrame] = [:]
    var correction: (target: ChatScrollTarget, revision: Int)?
    var phase: ScrollPhase = .idle
    var height: CGFloat = 0
    var history = ChatHistoryBuffer()
}

/// iOS 18 native scroll position. Only visible/lazily prefetched message views are mounted.
/// In particular, measuring an older page never creates hidden avatars, downloads or read receipts.
struct ChatTimelineScroll<Header: View, Row: View, Composer: View>: View {
    let snapshot: MessageTimelinePresentation.Snapshot
    let historical: Bool
    @Binding var focusedMessageID: String?
    @Binding var followsOwnSend: Bool
    let latestRequest: Int
    let canLoadOlder: Bool
    let loadOlder: @MainActor () async -> Void
    let canLoadNewer: Bool
    let loadNewer: @MainActor () async -> Void
    private let header: Header
    private let row: (MessageTimelineRow) -> Row
    private let composer: Composer

    private struct ScrollPrefetchEdges: Equatable {
        let nearTop: Bool
        let nearBottom: Bool
    }

    @State private var hasInitialWindow = false
    @State private var model = MessageTimelinePresentation()
    @State private var viewport = ChatViewport()
    @State private var followsTail = true
    @State private var position = ScrollPosition()
    private struct OffsetRequest: Equatable {
        let revision: Int
        let offset: CGFloat
    }
    private struct FocusRequest: Equatable {
        let revision: Int
        let rowID: String
    }
    @State private var focusRequest: FocusRequest?
    @State private var offsetRequest: OffsetRequest?
    @State private var historyRequest = 0
    @State private var newerHistoryRequest = 0
    @Namespace private var contentSpace
    @Namespace private var space

    init(
        snapshot: MessageTimelinePresentation.Snapshot,
        historical: Bool,
        focusedMessageID: Binding<String?>,
        followsOwnSend: Binding<Bool>,
        latestRequest: Int,
        canLoadOlder: Bool,
        loadOlder: @escaping @MainActor () async -> Void,
        canLoadNewer: Bool = false,
        loadNewer: @escaping @MainActor () async -> Void = {},
        @ViewBuilder header: () -> Header,
        @ViewBuilder row: @escaping (MessageTimelineRow) -> Row,
        @ViewBuilder composer: () -> Composer
    ) {
        self.snapshot = snapshot
        self.historical = historical
        _focusedMessageID = focusedMessageID
        _followsOwnSend = followsOwnSend
        self.latestRequest = latestRequest
        self.canLoadOlder = canLoadOlder
        self.loadOlder = loadOlder
        self.canLoadNewer = canLoadNewer
        self.loadNewer = loadNewer
        self.header = header()
        self.row = row
        self.composer = composer()
    }

    var body: some View {
        Group {
            if hasInitialWindow { timeline }
            else { Color.clear }
        }
        .onChange(of: snapshot, initial: true) { _, next in
            defer { hasInitialWindow = true }
            guard let rows = model.prepare(next.timeline, pending: next.pending) else { _ = viewport.history.take(); return }
            display(rows)
        }
        .onChange(of: focusedMessageID) { _, id in
            if id != nil { focusIfAvailable() }
        }
        .onChange(of: latestRequest) { _, _ in
            _ = viewport.history.take()
            followLatest()
        }
        if model.hasInvalidSnapshot {
            Text("消息列表暂时无法更新，请刷新重试。").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var timeline: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if model.rowIDs.isEmpty {
                    ConversationEmptyState(title: "暂无消息", symbol: "bubble", description: "发送第一条消息，开始会话。")
                        .label
                        .frame(maxWidth: .infinity)
                        .padding(24)
                } else {
                    header
                }
                ForEach(model.rowIDs, id: \.self) { rowID in
                    ChatObservedTimelineRow(
                        rowID: rowID,
                        model: model,
                        space: space,
                        contentSpace: contentSpace,
                        row: row
                    )
                }
            }
            .scrollTargetLayout()
            .coordinateSpace(name: contentSpace)
        }
        .floatingComposerScrollEdge()
        .coordinateSpace(name: space)
        .defaultScrollAnchor(focusedMessageID == nil && !historical ? .bottom : .top, for: .initialOffset)
        .defaultScrollAnchor(model.rowIDs.isEmpty ? .center : (focusedMessageID == nil && !historical ? .bottom : .top), for: .alignment)
        .defaultScrollAnchor(followsTail && focusedMessageID == nil && !historical ? .bottom : nil,
                             for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .scrollPosition($position)
        .accessibilityIdentifier("im.message.list")
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .onPreferenceChange(ChatFrames.self, perform: updatedFrames)
        // Resizing belongs to the native scroll anchor. Issuing scroll commands here
        // competes with the keyboard, particularly during interactive dismissal.
        .onScrollGeometryChange(for: CGFloat.self) { $0.visibleRect.height } action: { _, height in
            viewport.height = height
        }
        // 滚动中提前触发数据预取（距顶/距底 ≤ 1.5 屏）：
        // 仅启动后台 SQLite / 网络补洞，不触碰视图树；前插提交仍严格留在 phase == .idle。
        .onScrollGeometryChange(for: ScrollPrefetchEdges.self) { geometry in
            let height = geometry.visibleRect.height
            guard height > 0, geometry.contentSize.height > height else {
                return ScrollPrefetchEdges(nearTop: false, nearBottom: false)
            }
            let threshold = max(600, height * 1.5)
            let distanceFromTop = geometry.contentOffset.y + geometry.contentInsets.top
            let distanceFromBottom = geometry.chatPointsFromBottom
            return ScrollPrefetchEdges(
                nearTop: distanceFromTop <= threshold,
                nearBottom: distanceFromBottom <= threshold
            )
        } action: { old, edges in
            if edges.nearTop && !old.nearTop && canLoadOlder {
                historyRequest &+= 1
            }
            if edges.nearBottom && !old.nearBottom && canLoadNewer {
                newerHistoryRequest &+= 1
            }
        }
        .onScrollPhaseChange { old, new, context in
            viewport.phase = new
            if new == .interacting {
                viewport.correction = nil
                followsTail = false
                focusRequest = nil
                offsetRequest = nil
                focusedMessageID = nil
                followsOwnSend = false
            }
            guard new == .idle else { return }
            let geometry = context.geometry
            let userScrolled = old == .interacting || old == .decelerating
            if userScrolled {
                let gap = geometry.chatPointsFromBottom
                followsTail = gap <= 20 && !historical
            }
            if let held = viewport.history.take() {
                display(held)
            } else if userScrolled, canLoadOlder,
                      geometry.contentOffset.y + geometry.contentInsets.top <= max(600, geometry.visibleRect.height * 1.5) {
                historyRequest &+= 1
            } else if userScrolled, canLoadNewer,
                      geometry.chatPointsFromBottom <= max(600, geometry.visibleRect.height * 1.5) {
                newerHistoryRequest &+= 1
            }
        }
        .task(id: focusRequest) {
            guard let focusRequest, focusedMessageID != nil, focusRequest.revision == model.revision else { return }
            position.scrollTo(id: focusRequest.rowID, anchor: .center)
        }
        .task(id: offsetRequest) {
            guard let request = offsetRequest, viewport.correction?.revision == request.revision,
                  request.revision == model.revision, viewport.phase == .idle else { return }
            position.scrollTo(y: request.offset)
        }
        .task(id: historyRequest) {
            if historyRequest > 0 { await loadOlder() }
        }
        .task(id: newerHistoryRequest) {
            if newerHistoryRequest > 0 { await loadNewer() }
        }
        .onDisappear {
            historyRequest = 0
            newerHistoryRequest = 0
            focusRequest = nil
            offsetRequest = nil
            viewport.correction = nil
            _ = viewport.history.take()
        }
    }

    private func display(_ next: [MessageTimelineRow]) {
        let wasEmpty = model.rows.isEmpty
        let deferLeadingMutation = viewport.phase != .idle && focusedMessageID == nil && !followsOwnSend
        // 向下自动加载触发 800 条上限裁剪头部时，滚动中同样暂存到 .idle 提交，避免打断惯性。
        if deferLeadingMutation,
           let previousFirst = model.rows.first?.id,
           !next.isEmpty,
           !next.contains(where: { $0.id == previousFirst }) {
            viewport.history.deferWindow(next)
            return
        }
        let (rows, prepending) = viewport.history.stage(next, previousFirst: model.rows.first?.id,
            deferPrefix: deferLeadingMutation)
        let tailChanged = model.rows.last?.id != rows.last?.id
        let leadingChanged = model.rows.first?.id != rows.first?.id
        let preserve = prepending || (leadingChanged && !followsTail && viewport.phase == .idle)
        let anchor = preserve ? ChatReadingAnchor.capture(frames: viewport.frames.mapValues(\.rect), height: viewport.height,
                                                            retained: Set(rows.map(\.id))) : nil

        var transaction = Transaction(animation: nil)
        if anchor != nil { transaction.scrollContentOffsetAdjustmentBehavior = .disabled }
        withTransaction(transaction) {
            model.publish(rows)
            if let target = viewport.correction?.target {
                viewport.correction = rows.contains { $0.id == target.id } ? (target, model.revision) : nil
            }
            if focusedMessageID != nil { focusIfAvailable() }
            else if followsOwnSend && !historical {
                followsOwnSend = false
                followLatest()
            } else if let anchor {
                followsTail = false
                viewport.correction = (.preserve(anchor), model.revision)
                position.scrollTo(id: anchor.id, anchor: anchor.alignment)
            } else if !historical && !wasEmpty && tailChanged && followsTail && viewport.phase == .idle {
                followLatest()
            }
        }
    }

    private func updatedFrames(_ frames: [String: ChatRowFrame]) {
        viewport.frames = frames
        guard let (target, revision) = viewport.correction, viewport.phase == .idle, viewport.height > 0,
              let frame = frames[target.id], frame.revision == revision else { return }
        let top = target.top(height: viewport.height, rowHeight: frame.rect.height)

        // Both readings come from the same layout pass. This also covers a clipped row
        // taller than the viewport and changes to the height of the pagination header.
        if abs(frame.rect.minY - top) > 0.5 {
            offsetRequest = .init(revision: revision, offset: max(0, frame.contentY - top))
        } else {
            viewport.correction = nil
        }
    }

    private func focusIfAvailable() {
        viewport.correction = nil
        followsTail = false
        guard let focusedMessageID, let target = model.rows.first(where: {
            if case .committed(.message(let message, _)) = $0 { return message.id == focusedMessageID }
            return false
        }) else { return }
        viewport.correction = (.center(target.id), model.revision)
        focusRequest = .init(revision: model.revision, rowID: target.id)
    }

    private func followLatest() {
        viewport.correction = nil
        followsTail = true
        if let tail = model.rows.last { position.scrollTo(id: tail.id, anchor: .bottom) }
    }
}

/// 仅观察单个 `MessageRowNode` 的行包装器，确保单条消息内容更新不触发整个 `ForEach` 重算。
private struct ChatObservedTimelineRow<Row: View>: View {
    let rowID: String
    let model: MessageTimelinePresentation
    let space: Namespace.ID
    let contentSpace: Namespace.ID
    let row: (MessageTimelineRow) -> Row

    var body: some View {
        if let node = model.rowNode(for: rowID) {
            ChatObservedTimelineRowContent(
                node: node,
                revision: model.revision,
                space: space,
                contentSpace: contentSpace,
                row: row
            )
        }
    }
}

private struct ChatObservedTimelineRowContent<Row: View>: View {
    let node: MessageRowNode
    let revision: Int
    let space: Namespace.ID
    let contentSpace: Namespace.ID
    let row: (MessageTimelineRow) -> Row

    var body: some View {
        let item = node.row
        row(item)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: ChatFrames.self,
                        value: [item.id: .init(
                            rect: proxy.frame(in: .named(space)),
                            contentY: proxy.frame(in: .named(contentSpace)).minY,
                            revision: revision
                        )]
                    )
                }
            }
    }
}
