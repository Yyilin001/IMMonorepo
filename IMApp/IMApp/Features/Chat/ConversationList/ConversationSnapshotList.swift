import IMClientKit
import IMCore
import SwiftUI

/// 使用结构快照（`[RoomID]`）+ 按需挂载的单行 `@Observable` 节点渲染：
/// - 滚动冻结或仅内容变化时，外层 `ScrollView` / `LazyVStack` / `ForEach` 零重算；
/// - 仅当前可见且数据真正变化的行触发重绘，屏幕外消息产生零 UI 刷新。
struct ConversationSnapshotList: View {
    let store: ConversationListStore
    let query: String
    let navigation: RootNavigationStore
    private let injectedPresentation: ConversationSnapshotPresentation?
    @Environment(\.avatarPipeline) private var avatarPipeline
    @State private var ownedPresentation = ConversationSnapshotPresentation()
    @State private var scrollToTopTrigger = 0
    @State private var openSwipe: ConversationSwipeSelection?
    @State private var legacyViewportHeight: CGFloat = 0
    @Namespace private var scrollSpace
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 52

    init(
        store: ConversationListStore,
        query: String,
        navigation: RootNavigationStore,
        presentation: ConversationSnapshotPresentation? = nil
    ) {
        self.store = store
        self.query = query
        self.navigation = navigation
        self.injectedPresentation = presentation
    }

    private var presentation: ConversationSnapshotPresentation {
        injectedPresentation ?? ownedPresentation
    }

    private struct FeedTaskKey: Equatable {
        let query: String
        let localDisplayRevision: UInt64
    }

    var body: some View {
        let structure = presentation.displayedStructure
        Group {
            if structure.hasLoaded, !structure.hasUnfilteredRows {
                ConversationEmptyState(
                    title: structure.isArchived ? "没有隐藏的聊天" : "暂无会话",
                    symbol: structure.isArchived ? "archivebox" : "bubble.left.and.bubble.right",
                    description: structure.isArchived ? "隐藏的聊天会显示在这里。" : "与朋友聊聊，或创建群聊开启新的讨论。"
                )
                .accessibilityIdentifier("im.conversation.list")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            Color.clear
                                .frame(height: 0)
                                .id("im.conversation.list.top")
                            ForEach(structure.pendingRows) { row in
                                ConversationPendingRow(row: row, navigation: navigation)
                                    .overlay(alignment: .bottom) {
                                        Divider().padding(.leading, 12 + avatarSize + 14).allowsHitTesting(false)
                                    }
                                    .id(row.id)
                            }
                            ForEach(structure.conversationIDs, id: \.self) { roomID in
                                ConversationObservedRow(
                                    roomID: roomID,
                                    presentation: presentation,
                                    store: store,
                                    navigation: navigation,
                                    openSwipe: $openSwipe
                                )
                                .overlay(alignment: .bottom) {
                                    Divider().padding(.leading, 12 + avatarSize + 14).allowsHitTesting(false)
                                }
                                .id(roomID)
                            }
                        }
                        .modifier(ConversationListLegacyFreezeSensor(
                            scrollSpace: scrollSpace,
                            viewportHeight: legacyViewportHeight,
                            presentation: presentation
                        ))
                    }
                    .coordinateSpace(name: scrollSpace)
                    .modifier(ConversationSwipeContainer())
                    .scrollBounceBehavior(.always, axes: .vertical)
                    .accessibilityIdentifier("im.conversation.list")
                    .modifier(ConversationListScrollFreezeObserver(
                        presentation: presentation,
                        legacyViewportHeight: $legacyViewportHeight
                    ))
                    .onChange(of: scrollToTopTrigger) { _, _ in
                        proxy.scrollTo("im.conversation.list.top", anchor: .top)
                        presentation.setOrderFrozen(false)
                    }
                    .overlay(alignment: .bottom) {
                        if presentation.isOrderFrozen {
                            Button {
                                scrollToTopTrigger &+= 1
                            } label: {
                                Label("回到顶部恢复排序", systemImage: "arrow.up")
                                    .font(.footnote.weight(.medium))
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 44)
                                    .background(.regularMaterial, in: Capsule())
                            }
                            .padding(.bottom, 12)
                            .accessibilityIdentifier("im.conversation.resume-order")
                        }
                    }
                }
            }
        }
        .task(id: FeedTaskKey(
            query: query,
            localDisplayRevision: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? 0
                : (avatarPipeline?.localDisplayRevision ?? 0)
        )) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayRev = trimmed.isEmpty ? 0 : (avatarPipeline?.localDisplayRevision ?? 0)
            var lastKey: ConversationListSnapshot.Key?
            for await event in store.snapshotFeed() {
                let key = ConversationListSnapshot.Key(
                    revision: event.revision,
                    archived: event.archived,
                    query: query,
                    localDisplayRevision: displayRev
                )
                if let lastKey, !key.sameList(as: lastKey) {
                    openSwipe = nil
                    scrollToTopTrigger &+= 1
                }
                lastKey = key
                presentation.submit(.init(
                    key: key,
                    collection: event.collection,
                    pending: event.pending,
                    localDisplay: trimmed.isEmpty ? nil : avatarPipeline?.localDisplay
                ))
            }
        }
        .task { await presentation.run() }
    }
}

private struct ConversationListScrollFreezeObserver: ViewModifier {
    let presentation: ConversationSnapshotPresentation
    @Binding var legacyViewportHeight: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, *) {
            content.onScrollGeometryChange(for: Bool.self) { geometry in
                // 仅当列表内容确实超出可视区域时才允许触发“离开顶部”冻结排序，
                // 避免单会话/少量会话上拉回弹（rubber-band）误触发状态切换。
                let scrollableDistance = geometry.contentSize.height - geometry.visibleRect.height
                guard scrollableDistance > 20 else { return false }
                return geometry.contentOffset.y + geometry.contentInsets.top > 20
            } action: { _, awayFromTop in
                presentation.setOrderFrozen(awayFromTop)
            }
        } else {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if abs(legacyViewportHeight - height) > 1 {
                    legacyViewportHeight = height
                }
            }
        }
    }
}

private struct ConversationListLegacyFreezeSensor: ViewModifier {
    let scrollSpace: Namespace.ID
    let viewportHeight: CGFloat
    let presentation: ConversationSnapshotPresentation

    func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, *) {
            content
        } else {
            content.onGeometryChange(for: Bool.self) { proxy in
                let scrollableDistance = proxy.size.height - viewportHeight
                guard viewportHeight > 0, scrollableDistance > 20 else { return false }
                return -proxy.frame(in: .named(scrollSpace)).minY > 20
            } action: { awayFromTop in
                presentation.setOrderFrozen(awayFromTop)
            }
        }
    }
}

/// 仅挂载并观察单个 `ConversationRowNode` 的行容器。
private struct ConversationObservedRow: View {
    let roomID: String
    let presentation: ConversationSnapshotPresentation
    let store: ConversationListStore
    let navigation: RootNavigationStore
    @Binding var openSwipe: ConversationSwipeSelection?

    var body: some View {
        if let node = presentation.rowNodes.node(for: roomID, initial: { presentation.currentItem(for: roomID) }) {
            ConversationObservedRowContent(
                node: node,
                store: store,
                navigation: navigation,
                openSwipe: $openSwipe
            )
        }
    }
}

private struct ConversationObservedRowContent: View {
    let node: ConversationRowNode
    let store: ConversationListStore
    let navigation: RootNavigationStore
    @Binding var openSwipe: ConversationSwipeSelection?
    @Environment(\.colorSchemeContrast) private var contrast

    private var secondaryText: Color { contrast == .increased ? .secondary : .primary.opacity(0.5) }

    var body: some View {
        let item = node.item
        let isSelected = navigation.highlightedConversationRoomID == item.id
        Button {
            if openSwipe != nil { openSwipe = nil }
            else if let roomID = try? RoomID(item.id) {
                store.markConversationSelectedLocally(roomID: item.id)
                store.prefetchRoomOnEntry(roomID: item.id)
                navigation.pushConversation(.init(roomID: roomID))
            }
        } label: {
            ConversationSummaryRow(item: item, secondaryText: secondaryText).equatable()
                .padding(.horizontal, 12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isSelected ? VisualStyle.accent.opacity(0.14) : Color.clear)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(ConversationRowButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("im.conversation.\(item.kind.accessibilityIdentifierComponent).\(item.id)")
        .contextMenu { conversationMenu(item) }
        .modifier(ConversationRowSwipe(item: item, selection: $openSwipe) { action in
            await store.applySwipe(action, to: item.id)
            if case .archive = action {
                navigation.clearConversationSelection(ifMatching: item.id)
            }
        })
    }

    @ViewBuilder private func conversationMenu(_ item: ConversationListItem) -> some View {
        Menu("会话置顶", systemImage: "pin") {
            Button(item.isPinned ? "取消置顶会话" : "置顶会话") {
                Task { await store.updateConversationState(item, isPinned: !item.isPinned) }
            }
        }
        Menu("隐藏聊天", systemImage: "eye.slash") {
            Button(item.isArchived ? "取消隐藏" : "隐藏聊天") {
                Task {
                    await store.updateConversationState(item, isArchived: !item.isArchived)
                    navigation.clearConversationSelection(ifMatching: item.id)
                }
            }
        }
        Menu("消息提醒", systemImage: "bell") {
            Button("免打扰 1 小时") { mute(item, for: 3600) }
            Button("免打扰 8 小时") { mute(item, for: 28800) }
            Button("持续免打扰") { mute(item, for: 315_576_000) }
            if item.muteUntil.map({ $0 > .now }) == true {
                Button("取消免打扰") { Task { await store.updateConversationState(item, muteUntil: .some(nil)) } }
            }
        }
    }

    private func mute(_ item: ConversationListItem, for seconds: TimeInterval) {
        Task { await store.updateConversationState(item, muteUntil: .some(Date().addingTimeInterval(seconds))) }
    }
}

private struct ConversationPendingRow: View {
    let row: ConversationListSnapshot.Row
    let navigation: RootNavigationStore
    @Environment(\.colorSchemeContrast) private var contrast

    private var secondaryText: Color { contrast == .increased ? .secondary : .primary.opacity(0.5) }

    var body: some View {
        if case let .pending(request, status) = row {
            let isSelected = navigation.highlightedLocalDirectOperationID == request.work.id
            Button {
                navigation.pushConversation(.localDirect(.init(operationID: DirectRoomOperationID(uuid: request.work.id))))
            } label: {
                HStack(spacing: 14) {
                    AuthorizedAvatarView(key: .init(userID: request.command.targetUserID, context: .relationship), size: 52)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(request.publicIdentity?.displayName ?? "聊天").font(.body.weight(.semibold))
                        Text(status).font(.subheadline).foregroundStyle(secondaryText).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "clock").foregroundStyle(.orange)
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isSelected ? VisualStyle.accent.opacity(0.14) : Color.clear)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("im.conversation.local.\(request.work.id.uuidString)")
        }
    }
}

@MainActor
enum ConversationSwipeAction {
    case pin(Bool), archive(Bool), mute(Bool)
}

private extension ConversationListStore {
    func applySwipe(_ action: ConversationSwipeAction, to roomID: String) async {
        guard let item = item(for: roomID), item.isArchived == isShowingArchived else { return }
        switch action {
        case .pin(let value): await updateConversationState(item, isPinned: value)
        case .archive(let value): await updateConversationState(item, isArchived: value)
        case .mute(let value):
            await updateConversationState(item, muteUntil: .some(value ? Date().addingTimeInterval(315_576_000) : nil))
        }
    }
}
