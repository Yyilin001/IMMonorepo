import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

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

/// Unified chat timeline container backed by native platform collection/table views:
/// - iOS / iPadOS (iOS 17+): non-inverted `UICollectionView` + `UIHostingConfiguration`
/// - macOS (macOS 15+): non-inverted `NSTableView` + `NSHostingView`
/// Both platforms execute the exact same 5-case `ChatTimelineStructuralUpdate` strategy
/// and reuse the pure SwiftUI `row` view builder.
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

    @State private var hasInitialWindow = false
    @State private var model = MessageTimelinePresentation()
    @State private var historyRequest = 0
    @State private var newerHistoryRequest = 0
    @State private var ownSendScrollRequest = 0
    @State private var composerHeight: CGFloat = 0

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
            if hasInitialWindow {
                if model.rowIDs.isEmpty {
                    ConversationEmptyState(
                        title: "暂无消息",
                        symbol: "bubble",
                        description: "发送第一条消息，开始会话。"
                    )
                    .label
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
                } else {
                    #if os(iOS)
                    NativeChatTimelineView(
                        rowIDs: model.rowIDs,
                        model: model,
                        historical: historical,
                        focusedMessageID: $focusedMessageID,
                        ownSendScrollRequest: ownSendScrollRequest,
                        latestRequest: latestRequest,
                        canLoadOlder: canLoadOlder,
                        canLoadNewer: canLoadNewer,
                        historyRequest: $historyRequest,
                        newerHistoryRequest: $newerHistoryRequest,
                        composerHeight: composerHeight,
                        header: header,
                        row: row
                    )
                    .ignoresSafeArea(.container, edges: .vertical)
                    .accessibilityIdentifier("im.message.list")
                    #else
                    NativeChatTimelineView(
                        rowIDs: model.rowIDs,
                        model: model,
                        historical: historical,
                        focusedMessageID: $focusedMessageID,
                        ownSendScrollRequest: ownSendScrollRequest,
                        latestRequest: latestRequest,
                        canLoadOlder: canLoadOlder,
                        canLoadNewer: canLoadNewer,
                        historyRequest: $historyRequest,
                        newerHistoryRequest: $newerHistoryRequest,
                        composerHeight: composerHeight,
                        header: header,
                        row: row
                    )
                    .ignoresSafeArea(.container, edges: .bottom)
                    .floatingComposerScrollEdge()
                    .accessibilityIdentifier("im.message.list")
                    #endif
                }
            } else {
                Color.clear
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 4) {
                if model.hasInvalidSnapshot {
                    Text("消息列表暂时无法更新，请刷新重试。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }
                composer
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if abs(composerHeight - height) > 0.5 {
                    composerHeight = height
                }
            }
        }
        .onChange(of: snapshot, initial: true) { _, next in
            defer { hasInitialWindow = true }
            guard let rows = model.prepare(next.timeline, pending: next.pending) else { return }
            model.publish(rows)
        }
        .onChange(of: followsOwnSend) { _, shouldFollow in
            if shouldFollow && !historical {
                ownSendScrollRequest &+= 1
                followsOwnSend = false
            }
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
        }
    }
}

/// 仅观察单个 `MessageRowNode` 的行包装器，确保单条消息内容更新不触发列表结构重算。
private struct ChatObservedTimelineCell<Row: View>: View {
    let rowID: String
    let model: MessageTimelinePresentation
    let row: (MessageTimelineRow) -> Row

    var body: some View {
        if let node = model.rowNode(for: rowID) {
            ChatObservedTimelineCellContent(node: node, row: row)
                .id(rowID)
        }
    }
}

private struct ChatObservedTimelineCellContent<Row: View>: View {
    let node: MessageRowNode
    let row: (MessageTimelineRow) -> Row

    var body: some View {
        row(node.row)
    }
}

private func resolvedFocusRowID(for focusedMessageID: String?, in rows: [MessageTimelineRow]) -> String? {
    guard let focusedMessageID else { return nil }
    return rows.first(where: {
        if case .committed(.message(let message, _)) = $0 { return message.id == focusedMessageID }
        return false
    })?.id
}

// MARK: - iOS / iPadOS (UICollectionView + UIHostingConfiguration)

#if canImport(UIKit)

private final class TimelineCollectionView: UICollectionView {
    var onLayoutMetricsChanged: (() -> Void)?
    private var lastBoundsSize: CGSize = .zero
    private var lastContentHeight: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        let boundsChanged = abs(bounds.size.height - lastBoundsSize.height) > 1
            || abs(bounds.size.width - lastBoundsSize.width) > 1
        let contentChanged = abs(contentSize.height - lastContentHeight) > 1
        if boundsChanged || contentChanged {
            lastBoundsSize = bounds.size
            lastContentHeight = contentSize.height
            onLayoutMetricsChanged?()
        }
    }

    override func adjustedContentInsetDidChange() {
        super.adjustedContentInsetDidChange()
        onLayoutMetricsChanged?()
    }
}

private final class TimelineCollectionViewController: UIViewController {
    let collectionView: TimelineCollectionView

    init(collectionView: TimelineCollectionView) {
        self.collectionView = collectionView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        self.view = collectionView
    }
}

private struct NativeChatTimelineView<Header: View, Row: View>: UIViewControllerRepresentable {
    let rowIDs: [String]
    let model: MessageTimelinePresentation
    let historical: Bool
    @Binding var focusedMessageID: String?
    let ownSendScrollRequest: Int
    let latestRequest: Int
    let canLoadOlder: Bool
    let canLoadNewer: Bool
    @Binding var historyRequest: Int
    @Binding var newerHistoryRequest: Int
    let composerHeight: CGFloat
    let header: Header
    let row: (MessageTimelineRow) -> Row

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> TimelineCollectionViewController {
        let layout = Self.makeLayout()
        let collectionView = TimelineCollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .automatic
        if #available(iOS 26.0, *) {
            collectionView.bottomEdgeEffect.isHidden = true
        }
        collectionView.accessibilityIdentifier = "im.message.list"
        collectionView.dataSource = context.coordinator
        collectionView.delegate = context.coordinator
        collectionView.register(UICollectionViewCell.self, forCellWithReuseIdentifier: Coordinator.headerReuseID)
        collectionView.register(UICollectionViewCell.self, forCellWithReuseIdentifier: Coordinator.rowReuseID)

        let controller = TimelineCollectionViewController(collectionView: collectionView)
        context.coordinator.collectionView = collectionView
        collectionView.onLayoutMetricsChanged = { [weak coordinator = context.coordinator] in
            coordinator?.handleLayoutMetricsChanged()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: TimelineCollectionViewController, context: Context) {
        if abs(uiViewController.additionalSafeAreaInsets.bottom - composerHeight) > 0.5 {
            uiViewController.additionalSafeAreaInsets.bottom = composerHeight
        }
        context.coordinator.update(parent: self)
    }

    static func dismantleUIViewController(_ uiViewController: TimelineCollectionViewController, coordinator: Coordinator) {
        let collectionView = uiViewController.collectionView
        collectionView.onLayoutMetricsChanged = nil
        collectionView.dataSource = nil
        collectionView.delegate = nil
        coordinator.collectionView = nil
    }

    private static func makeLayout() -> UICollectionViewCompositionalLayout {
        UICollectionViewCompositionalLayout { _, _ in
            let itemSize = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1.0),
                heightDimension: .estimated(72)
            )
            let item = NSCollectionLayoutItem(layoutSize: itemSize)
            let group = NSCollectionLayoutGroup.vertical(layoutSize: itemSize, subitems: [item])
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = 0
            return section
        }
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        static var headerReuseID: String { "chat.timeline.header" }
        static var rowReuseID: String { "chat.timeline.row" }

        var parent: NativeChatTimelineView
        weak var collectionView: TimelineCollectionView?

        private var displayedRowIDs: [String] = []
        private var hasCompletedInitialScroll = false
        private var followsTail = true
        private var suppressScrollCallbacks = false
        private var lastLatestRequest = 0
        private var lastOwnSendScrollRequest = 0
        private var lastFocusedRowID: String?
        private var didTriggerNearTop = false
        private var didTriggerNearBottom = false

        init(parent: NativeChatTimelineView) {
            self.parent = parent
            self.lastLatestRequest = parent.latestRequest
            self.lastOwnSendScrollRequest = parent.ownSendScrollRequest
            super.init()
        }

        func update(parent: NativeChatTimelineView) {
            self.parent = parent
            guard let collectionView else { return }

            let nextRowIDs = parent.rowIDs
            let structuralUpdate = ChatTimelineStructuralUpdate.classify(
                previous: displayedRowIDs,
                next: nextRowIDs,
                hasCompletedInitialScroll: hasCompletedInitialScroll,
                isHistoricalMode: parent.historical || parent.focusedMessageID != nil
            )

            applyStructuralUpdate(structuralUpdate, nextRowIDs: nextRowIDs, in: collectionView)

            if parent.latestRequest != lastLatestRequest {
                lastLatestRequest = parent.latestRequest
                followsTail = true
                scrollToBottom(in: collectionView, animated: true)
            } else if parent.ownSendScrollRequest != lastOwnSendScrollRequest {
                lastOwnSendScrollRequest = parent.ownSendScrollRequest
                if !parent.historical {
                    followsTail = true
                    scrollToBottom(in: collectionView, animated: true)
                }
            }

            if let targetRowID = resolvedFocusRowID(for: parent.focusedMessageID, in: parent.model.rows),
               targetRowID != lastFocusedRowID,
               let idx = displayedRowIDs.firstIndex(of: targetRowID)
            {
                lastFocusedRowID = targetRowID
                followsTail = false
                scrollToMessage(at: idx, in: collectionView)
            } else if parent.focusedMessageID == nil {
                lastFocusedRowID = nil
            }
        }

        private func scrollToMessage(at itemIndex: Int, in collectionView: UICollectionView) {
            let indexPath = IndexPath(item: itemIndex, section: 1)
            collectionView.layoutIfNeeded()
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
        }

        func handleLayoutMetricsChanged() {
            guard let collectionView, !suppressScrollCallbacks,
                  collectionView.bounds.height > 0, !displayedRowIDs.isEmpty else { return }
            if !hasCompletedInitialScroll {
                hasCompletedInitialScroll = true
                if let targetRowID = resolvedFocusRowID(for: parent.focusedMessageID, in: parent.model.rows),
                   let idx = displayedRowIDs.firstIndex(of: targetRowID)
                {
                    lastFocusedRowID = targetRowID
                    followsTail = false
                    scrollToMessage(at: idx, in: collectionView)
                } else if !parent.historical {
                    scrollToBottom(in: collectionView, animated: false)
                }
            } else if followsTail && !parent.historical && parent.focusedMessageID == nil,
                      !collectionView.isDragging && !collectionView.isDecelerating,
                      distanceFromBottom(in: collectionView) > 1
            {
                scrollToBottom(in: collectionView, animated: false)
            }
        }

        private func applyStructuralUpdate(
            _ update: ChatTimelineStructuralUpdate,
            nextRowIDs: [String],
            in collectionView: UICollectionView
        ) {
            switch update {
            case .contentOnly:
                return

            case .snapToBottom:
                displayedRowIDs = nextRowIDs
                withoutScrollCallbacks {
                    collectionView.reloadData()
                }
                if !displayedRowIDs.isEmpty && collectionView.bounds.height > 0 {
                    hasCompletedInitialScroll = true
                    scrollToBottom(in: collectionView, animated: false)
                }

            case .appendBottom(let oldCount, let newCount):
                let wasNearBottom = distanceFromBottom(in: collectionView) <= 80
                displayedRowIDs = nextRowIDs
                let paths = (oldCount..<newCount).map { IndexPath(item: $0, section: 1) }
                UIView.performWithoutAnimation {
                    collectionView.performBatchUpdates {
                        collectionView.insertItems(at: paths)
                    }
                }
                if (wasNearBottom || followsTail) && !parent.historical {
                    scrollToBottom(in: collectionView, animated: (newCount - oldCount) == 1)
                }

            case .prependTop:
                let oldHeight = collectionView.contentSize.height
                let oldOffsetY = collectionView.contentOffset.y
                displayedRowIDs = nextRowIDs

                CATransaction.begin()
                CATransaction.setDisableActions(true)
                withoutScrollCallbacks {
                    collectionView.reloadData()
                    collectionView.layoutIfNeeded()
                    let deltaHeight = collectionView.contentSize.height - oldHeight
                    if deltaHeight > 0 {
                        collectionView.contentOffset = CGPoint(x: 0, y: oldOffsetY + deltaHeight)
                    }
                }
                CATransaction.commit()

            case .reanchor:
                let visiblePaths = collectionView.indexPathsForVisibleItems
                    .filter { $0.section == 1 }
                    .sorted()
                var anchorID: String?
                var anchorOffsetFromTop: CGFloat = 0
                if let first = visiblePaths.first,
                   first.item < displayedRowIDs.count,
                   let attrs = collectionView.layoutAttributesForItem(at: first)
                {
                    anchorID = displayedRowIDs[first.item]
                    anchorOffsetFromTop = attrs.frame.minY - collectionView.contentOffset.y
                }

                displayedRowIDs = nextRowIDs

                CATransaction.begin()
                CATransaction.setDisableActions(true)
                withoutScrollCallbacks {
                    collectionView.reloadData()
                    collectionView.layoutIfNeeded()
                    if let anchorID,
                       let newIdx = displayedRowIDs.firstIndex(of: anchorID),
                       let attrs = collectionView.layoutAttributesForItem(at: IndexPath(item: newIdx, section: 1))
                    {
                        let targetY = attrs.frame.minY - anchorOffsetFromTop
                        let clampedY = min(
                            max(targetY, -collectionView.adjustedContentInset.top),
                            maxScrollOffsetY(in: collectionView)
                        )
                        collectionView.contentOffset = CGPoint(x: 0, y: clampedY)
                    }
                }
                CATransaction.commit()
            }
        }

        private func withoutScrollCallbacks(_ block: () -> Void) {
            suppressScrollCallbacks = true
            defer { suppressScrollCallbacks = false }
            block()
        }

        private func maxScrollOffsetY(in scrollView: UIScrollView) -> CGFloat {
            let visibleHeight = scrollView.bounds.height - scrollView.adjustedContentInset.bottom
            return max(-scrollView.adjustedContentInset.top, scrollView.contentSize.height - visibleHeight)
        }

        private func distanceFromBottom(in scrollView: UIScrollView) -> CGFloat {
            max(0, maxScrollOffsetY(in: scrollView) - scrollView.contentOffset.y)
        }

        private func scrollToBottom(in collectionView: UICollectionView, animated: Bool) {
            guard !displayedRowIDs.isEmpty else { return }
            let lastIndexPath = IndexPath(item: displayedRowIDs.count - 1, section: 1)
            if animated {
                collectionView.layoutIfNeeded()
                collectionView.scrollToItem(at: lastIndexPath, at: .bottom, animated: true)
            } else {
                withoutScrollCallbacks {
                    collectionView.layoutIfNeeded()
                    collectionView.scrollToItem(at: lastIndexPath, at: .bottom, animated: false)
                    collectionView.layoutIfNeeded()
                    let targetY = maxScrollOffsetY(in: collectionView)
                    collectionView.contentOffset = CGPoint(x: 0, y: targetY)
                }
            }
        }

        // MARK: UICollectionViewDataSource

        func numberOfSections(in collectionView: UICollectionView) -> Int { 2 }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            section == 0 ? 1 : displayedRowIDs.count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            if indexPath.section == 0 {
                let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.headerReuseID, for: indexPath)
                let headerView = parent.header
                cell.contentConfiguration = UIHostingConfiguration {
                    headerView
                }
                .margins(.all, 0)
                .background(.clear)
                return cell
            }

            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.rowReuseID, for: indexPath)
            let rowID = displayedRowIDs[indexPath.item]
            let model = parent.model
            let rowBuilder = parent.row
            cell.contentConfiguration = UIHostingConfiguration {
                ChatObservedTimelineCell(rowID: rowID, model: model, row: rowBuilder)
            }
            .margins(.all, 0)
            .background(.clear)
            return cell
        }

        // MARK: UIScrollViewDelegate

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            followsTail = false
            if parent.focusedMessageID != nil {
                parent.focusedMessageID = nil
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !suppressScrollCallbacks, hasCompletedInitialScroll else { return }
            let height = scrollView.bounds.height
            guard height > 0, scrollView.contentSize.height > height else { return }

            let distBottom = distanceFromBottom(in: scrollView)
            let distTop = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
            if scrollView.isDragging || scrollView.isDecelerating {
                followsTail = distBottom <= 20 && !parent.historical
            }

            guard scrollView.isDragging || scrollView.isDecelerating else { return }
            let threshold = max(600, height * 1.5)

            let nearTop = distTop <= threshold
            if nearTop && !didTriggerNearTop && parent.canLoadOlder {
                didTriggerNearTop = true
                parent.historyRequest &+= 1
            } else if !nearTop {
                didTriggerNearTop = false
            }

            let nearBottom = distBottom <= threshold
            if nearBottom && !didTriggerNearBottom && parent.canLoadNewer {
                didTriggerNearBottom = true
                parent.newerHistoryRequest &+= 1
            } else if !nearBottom {
                didTriggerNearBottom = false
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            followsTail = distanceFromBottom(in: scrollView) <= 20 && !parent.historical
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                followsTail = distanceFromBottom(in: scrollView) <= 20 && !parent.historical
            }
        }
    }
}

// MARK: - macOS (NSTableView + NSHostingView)

#elseif canImport(AppKit)

private final class TimelineHostingTableCellView<Content: View>: NSTableCellView {
    private var hostingView: NSHostingView<Content>?

    func configure(rootView: Content) {
        if let hostingView {
            hostingView.rootView = rootView
            return
        }
        let view = NSHostingView(rootView: rootView)
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        hostingView = view
    }
}

private struct NativeChatTimelineView<Header: View, Row: View>: NSViewRepresentable {
    let rowIDs: [String]
    let model: MessageTimelinePresentation
    let historical: Bool
    @Binding var focusedMessageID: String?
    let ownSendScrollRequest: Int
    let latestRequest: Int
    let canLoadOlder: Bool
    let canLoadNewer: Bool
    @Binding var historyRequest: Int
    @Binding var newerHistoryRequest: Int
    let composerHeight: CGFloat
    let header: Header
    let row: (MessageTimelineRow) -> Row

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: composerHeight, right: 0)
        scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: composerHeight, right: 0)

        let tableView = NSTableView()
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.rowHeight = 68
        tableView.usesAutomaticRowHeights = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.postsFrameChangedNotifications = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("timeline"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator

        scrollView.documentView = tableView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true

        context.coordinator.attach(scrollView: scrollView, tableView: tableView)
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        if abs(nsView.contentInsets.bottom - composerHeight) > 0.5 {
            nsView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: composerHeight, right: 0)
            nsView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: composerHeight, right: 0)
            context.coordinator.handleLayoutMetricsChanged()
        }
        context.coordinator.update(parent: self)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private static var headerCellID: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("chat.timeline.header") }
        private static var rowCellID: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("chat.timeline.row") }

        var parent: NativeChatTimelineView
        weak var scrollView: NSScrollView?
        weak var tableView: NSTableView?

        private var displayedRowIDs: [String] = []
        private var hasCompletedInitialScroll = false
        private var followsTail = true
        private var isLiveScrolling = false
        private var suppressScrollCallbacks = false
        private var isAdjustingLayout = false
        private var lastObservedOriginY: CGFloat = 0
        private var lastLatestRequest = 0
        private var lastOwnSendScrollRequest = 0
        private var lastFocusedRowID: String?
        private var didTriggerNearTop = false
        private var didTriggerNearBottom = false
        private var observers: [NSObjectProtocol] = []
        private var deferredBottomTask: Task<Void, Never>?

        init(parent: NativeChatTimelineView) {
            self.parent = parent
            self.lastLatestRequest = parent.latestRequest
            self.lastOwnSendScrollRequest = parent.ownSendScrollRequest
            super.init()
        }

        func attach(scrollView: NSScrollView, tableView: NSTableView) {
            self.scrollView = scrollView
            self.tableView = tableView
            let nc = NotificationCenter.default

            observers.append(nc.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleScrollBoundsChanged() }
            })

            observers.append(nc.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleLayoutMetricsChanged() }
            })

            observers.append(nc.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: tableView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleLayoutMetricsChanged() }
            })

            observers.append(nc.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleLiveScrollStarted() }
            })

            observers.append(nc.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleLiveScrollEnded() }
            })
        }

        func detach() {
            deferredBottomTask?.cancel()
            deferredBottomTask = nil
            let nc = NotificationCenter.default
            for observer in observers {
                nc.removeObserver(observer)
            }
            observers.removeAll()
            tableView?.dataSource = nil
            tableView?.delegate = nil
            tableView = nil
            scrollView = nil
        }

        func update(parent: NativeChatTimelineView) {
            self.parent = parent
            guard let scrollView, let tableView else { return }

            let nextRowIDs = parent.rowIDs
            let structuralUpdate = ChatTimelineStructuralUpdate.classify(
                previous: displayedRowIDs,
                next: nextRowIDs,
                hasCompletedInitialScroll: hasCompletedInitialScroll,
                isHistoricalMode: parent.historical || parent.focusedMessageID != nil
            )

            applyStructuralUpdate(structuralUpdate, nextRowIDs: nextRowIDs, scrollView: scrollView, tableView: tableView)

            if parent.latestRequest != lastLatestRequest {
                lastLatestRequest = parent.latestRequest
                followsTail = true
                scrollToBottom(scrollView: scrollView, tableView: tableView)
                scheduleDeferredBottomAlignment()
            } else if parent.ownSendScrollRequest != lastOwnSendScrollRequest {
                lastOwnSendScrollRequest = parent.ownSendScrollRequest
                if !parent.historical {
                    followsTail = true
                    scrollToBottom(scrollView: scrollView, tableView: tableView)
                    scheduleDeferredBottomAlignment()
                }
            }

            if let targetRowID = resolvedFocusRowID(for: parent.focusedMessageID, in: parent.model.rows),
               targetRowID != lastFocusedRowID,
               let idx = displayedRowIDs.firstIndex(of: targetRowID)
            {
                lastFocusedRowID = targetRowID
                followsTail = false
                scrollToMessage(at: idx, scrollView: scrollView, tableView: tableView)
            } else if parent.focusedMessageID == nil {
                lastFocusedRowID = nil
            }
        }

        private func handleLiveScrollStarted() {
            isLiveScrolling = true
            followsTail = false
            deferredBottomTask?.cancel()
            deferredBottomTask = nil
            if parent.focusedMessageID != nil {
                parent.focusedMessageID = nil
            }
        }

        private func handleLiveScrollEnded() {
            isLiveScrolling = false
            guard let scrollView, let tableView, hasCompletedInitialScroll else { return }
            followsTail = distanceFromBottom(scrollView: scrollView, tableView: tableView) <= 20 && !parent.historical
        }

        func handleLayoutMetricsChanged() {
            guard !suppressScrollCallbacks, !isAdjustingLayout,
                  let scrollView, let tableView,
                  scrollView.contentView.bounds.height > 1,
                  !displayedRowIDs.isEmpty else { return }

            isAdjustingLayout = true
            defer { isAdjustingLayout = false }

            if !hasCompletedInitialScroll {
                hasCompletedInitialScroll = true
                if let targetRowID = resolvedFocusRowID(for: parent.focusedMessageID, in: parent.model.rows),
                   let idx = displayedRowIDs.firstIndex(of: targetRowID)
                {
                    lastFocusedRowID = targetRowID
                    followsTail = false
                    scrollToMessage(at: idx, scrollView: scrollView, tableView: tableView)
                } else if !parent.historical {
                    followsTail = true
                    scrollToBottom(scrollView: scrollView, tableView: tableView)
                    scheduleDeferredBottomAlignment()
                }
            } else if followsTail && !isLiveScrolling && !parent.historical && parent.focusedMessageID == nil,
                      distanceFromBottom(scrollView: scrollView, tableView: tableView) > 1
            {
                scrollToBottom(scrollView: scrollView, tableView: tableView)
            }
        }

        /// `NSTableView.usesAutomaticRowHeights` 搭配 `NSHostingView` 会在首次滚动后异步完成末尾行高测量；
        /// 在非用户滚动且仍锁定尾部时，于下一布局轮次再补对齐一次，确保彻底落到底部。
        private func scheduleDeferredBottomAlignment() {
            deferredBottomTask?.cancel()
            deferredBottomTask = Task { @MainActor [weak self] in
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled, let self,
                      self.followsTail, !self.isLiveScrolling,
                      !self.parent.historical, self.parent.focusedMessageID == nil,
                      let scrollView = self.scrollView, let tableView = self.tableView,
                      scrollView.contentView.bounds.height > 1 else { return }
                if self.distanceFromBottom(scrollView: scrollView, tableView: tableView) > 1 {
                    self.scrollToBottom(scrollView: scrollView, tableView: tableView)
                }
            }
        }

        private func applyStructuralUpdate(
            _ update: ChatTimelineStructuralUpdate,
            nextRowIDs: [String],
            scrollView: NSScrollView,
            tableView: NSTableView
        ) {
            switch update {
            case .contentOnly:
                return

            case .snapToBottom:
                displayedRowIDs = nextRowIDs
                withoutScrollCallbacks {
                    tableView.reloadData()
                }
                if !displayedRowIDs.isEmpty && scrollView.contentView.bounds.height > 1 {
                    hasCompletedInitialScroll = true
                    if let targetRowID = resolvedFocusRowID(for: parent.focusedMessageID, in: parent.model.rows),
                       let idx = displayedRowIDs.firstIndex(of: targetRowID)
                    {
                        lastFocusedRowID = targetRowID
                        followsTail = false
                        scrollToMessage(at: idx, scrollView: scrollView, tableView: tableView)
                    } else if !parent.historical {
                        followsTail = true
                        scrollToBottom(scrollView: scrollView, tableView: tableView)
                        scheduleDeferredBottomAlignment()
                    }
                }

            case .appendBottom(let oldCount, let newCount):
                let wasNearBottom = distanceFromBottom(scrollView: scrollView, tableView: tableView) <= 80
                displayedRowIDs = nextRowIDs
                let range = IndexSet(integersIn: (oldCount + 1)..<(newCount + 1))
                withoutScrollCallbacks {
                    tableView.insertRows(at: range, withAnimation: [])
                }
                if (wasNearBottom || followsTail) && !isLiveScrolling && !parent.historical {
                    followsTail = true
                    scrollToBottom(scrollView: scrollView, tableView: tableView)
                    scheduleDeferredBottomAlignment()
                }

            case .prependTop:
                let clipView = scrollView.contentView
                let oldHeight = tableView.frame.height
                let oldOffsetY = clipView.bounds.origin.y
                displayedRowIDs = nextRowIDs

                withoutScrollCallbacks {
                    tableView.reloadData()
                    tableView.layoutSubtreeIfNeeded()
                    let deltaHeight = tableView.frame.height - oldHeight
                    if deltaHeight > 0 {
                        let targetY = min(
                            max(-scrollView.contentInsets.top, oldOffsetY + deltaHeight),
                            maxScrollOriginY(scrollView: scrollView, tableView: tableView)
                        )
                        clipView.scroll(to: NSPoint(x: 0, y: targetY))
                        scrollView.reflectScrolledClipView(clipView)
                        lastObservedOriginY = clipView.bounds.origin.y
                    }
                }

            case .reanchor:
                let clipView = scrollView.contentView
                let visibleRows = tableView.rows(in: clipView.bounds)
                var anchorID: String?
                var anchorOffsetFromTop: CGFloat = 0
                let firstDataRow = max(1, visibleRows.location)
                if visibleRows.length > 0, firstDataRow - 1 < displayedRowIDs.count {
                    anchorID = displayedRowIDs[firstDataRow - 1]
                    anchorOffsetFromTop = tableView.rect(ofRow: firstDataRow).minY - clipView.bounds.origin.y
                }

                displayedRowIDs = nextRowIDs
                withoutScrollCallbacks {
                    tableView.reloadData()
                    tableView.layoutSubtreeIfNeeded()
                    if let anchorID, let newIdx = displayedRowIDs.firstIndex(of: anchorID) {
                        let targetY = tableView.rect(ofRow: newIdx + 1).minY - anchorOffsetFromTop
                        let minY = -scrollView.contentInsets.top
                        let maxY = maxScrollOriginY(scrollView: scrollView, tableView: tableView)
                        let clampedY = min(max(minY, targetY), maxY)
                        clipView.scroll(to: NSPoint(x: 0, y: clampedY))
                        scrollView.reflectScrolledClipView(clipView)
                        lastObservedOriginY = clipView.bounds.origin.y
                    }
                }
            }
        }

        private func withoutScrollCallbacks(_ block: () -> Void) {
            suppressScrollCallbacks = true
            defer { suppressScrollCallbacks = false }
            block()
        }

        private func maxScrollOriginY(scrollView: NSScrollView, tableView: NSTableView) -> CGFloat {
            let insets = scrollView.contentInsets
            let visibleHeight = scrollView.contentView.bounds.height - insets.bottom
            return max(-insets.top, tableView.frame.height - visibleHeight)
        }

        private func distanceFromBottom(scrollView: NSScrollView, tableView: NSTableView) -> CGFloat {
            let maxY = maxScrollOriginY(scrollView: scrollView, tableView: tableView)
            return max(0, maxY - scrollView.contentView.bounds.origin.y)
        }

        private func scrollToMessage(at itemIndex: Int, scrollView: NSScrollView, tableView: NSTableView) {
            let targetRow = itemIndex + 1
            guard targetRow < tableView.numberOfRows else { return }
            withoutScrollCallbacks {
                tableView.layoutSubtreeIfNeeded()
                tableView.scrollRowToVisible(targetRow)
                tableView.layoutSubtreeIfNeeded()
                let rowRect = tableView.rect(ofRow: targetRow)
                let clipView = scrollView.contentView
                let visibleHeight = clipView.bounds.height - scrollView.contentInsets.bottom
                let centeredY = rowRect.midY - visibleHeight * 0.5
                let minY = -scrollView.contentInsets.top
                let maxY = maxScrollOriginY(scrollView: scrollView, tableView: tableView)
                clipView.scroll(to: NSPoint(x: 0, y: min(max(minY, centeredY), maxY)))
                scrollView.reflectScrolledClipView(clipView)
                lastObservedOriginY = clipView.bounds.origin.y
            }
        }

        private func scrollToBottom(scrollView: NSScrollView, tableView: NSTableView) {
            guard !displayedRowIDs.isEmpty else { return }
            withoutScrollCallbacks {
                tableView.layoutSubtreeIfNeeded()
                tableView.scrollRowToVisible(displayedRowIDs.count)
                tableView.layoutSubtreeIfNeeded()
                let clipView = scrollView.contentView
                let maxY = maxScrollOriginY(scrollView: scrollView, tableView: tableView)
                clipView.scroll(to: NSPoint(x: 0, y: maxY))
                scrollView.reflectScrolledClipView(clipView)
                lastObservedOriginY = clipView.bounds.origin.y
            }
        }

        private func handleScrollBoundsChanged() {
            guard !suppressScrollCallbacks, hasCompletedInitialScroll,
                  let scrollView, let tableView else { return }
            let visibleHeight = scrollView.contentView.bounds.height - scrollView.contentInsets.bottom
            guard visibleHeight > 0 else { return }

            let currentY = scrollView.contentView.bounds.origin.y
            let scrolledUpward = currentY < lastObservedOriginY - 1
            let scrolledDownward = currentY > lastObservedOriginY + 1
            lastObservedOriginY = currentY

            let distBottom = distanceFromBottom(scrollView: scrollView, tableView: tableView)
            let distTop = currentY + scrollView.contentInsets.top

            // 仅在用户主动滚动（触控板/鼠标滚轮/滚动条拖动）时更新 followsTail，
            // 避免自动行高异步测量把表格撑高时误把 followsTail 置为 false。
            if isLiveScrolling || scrolledUpward || scrolledDownward {
                followsTail = distBottom <= 20 && !parent.historical
                if scrolledUpward, parent.focusedMessageID != nil {
                    parent.focusedMessageID = nil
                }
            }

            guard tableView.frame.height > visibleHeight else { return }
            guard isLiveScrolling || scrolledUpward || scrolledDownward else { return }
            let threshold = max(600, visibleHeight * 1.5)

            let nearTop = distTop <= threshold
            if nearTop && !didTriggerNearTop && parent.canLoadOlder {
                didTriggerNearTop = true
                parent.historyRequest &+= 1
            } else if !nearTop {
                didTriggerNearTop = false
            }

            let nearBottom = distBottom <= threshold
            if nearBottom && !didTriggerNearBottom && parent.canLoadNewer {
                didTriggerNearBottom = true
                parent.newerHistoryRequest &+= 1
            } else if !nearBottom {
                didTriggerNearBottom = false
            }
        }

        // MARK: NSTableViewDataSource & NSTableViewDelegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            displayedRowIDs.count + 1
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            if row == 0 {
                let cell = (tableView.makeView(withIdentifier: Self.headerCellID, owner: self) as? TimelineHostingTableCellView<Header>)
                    ?? {
                        let created = TimelineHostingTableCellView<Header>()
                        created.identifier = Self.headerCellID
                        return created
                    }()
                cell.configure(rootView: parent.header)
                return cell
            }

            let rowID = displayedRowIDs[row - 1]
            let content = ChatObservedTimelineCell(rowID: rowID, model: parent.model, row: parent.row)
            let cell = (tableView.makeView(withIdentifier: Self.rowCellID, owner: self) as? TimelineHostingTableCellView<ChatObservedTimelineCell<Row>>)
                ?? {
                    let created = TimelineHostingTableCellView<ChatObservedTimelineCell<Row>>()
                    created.identifier = Self.rowCellID
                    return created
                }()
            cell.configure(rootView: content)
            return cell
        }
    }
}

#endif
