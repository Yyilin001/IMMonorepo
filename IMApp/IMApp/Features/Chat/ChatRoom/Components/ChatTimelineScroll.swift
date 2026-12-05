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
    private let header: Header
    private let row: (MessageTimelineRow) -> Row
    private let composer: Composer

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
                if model.rows.isEmpty {
                    ConversationEmptyState(title: "暂无消息", symbol: "bubble", description: "发送第一条消息，开始会话。")
                        .label
                        .frame(maxWidth: .infinity)
                        .padding(24)
                } else {
                    header
                }
                ForEach(model.rows) { item in
                    row(item)
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(key: ChatFrames.self,
                                    value: [item.id: .init(rect: proxy.frame(in: .named(space)),
                                                           contentY: proxy.frame(in: .named(contentSpace)).minY,
                                                           revision: model.revision)])
                            }
                        }
                }
            }
            .scrollTargetLayout()
            .coordinateSpace(name: contentSpace)
        }
        .floatingComposerScrollEdge()
        .coordinateSpace(name: space)
        .defaultScrollAnchor(focusedMessageID == nil && !historical ? .bottom : .top, for: .initialOffset)
        .defaultScrollAnchor(model.rows.isEmpty ? .center : (focusedMessageID == nil && !historical ? .bottom : .top), for: .alignment)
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
            } else if userScrolled, canLoadOlder, geometry.contentOffset.y + geometry.contentInsets.top <= 120 {
                historyRequest &+= 1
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
        .onDisappear {
            historyRequest = 0
            focusRequest = nil
            offsetRequest = nil
            viewport.correction = nil
            _ = viewport.history.take()
        }
    }

    private func display(_ next: [MessageTimelineRow]) {
        let wasEmpty = model.rows.isEmpty
        let (rows, prepending) = viewport.history.stage(next, previousFirst: model.rows.first?.id,
            deferPrefix: viewport.phase != .idle && focusedMessageID == nil && !followsOwnSend)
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
