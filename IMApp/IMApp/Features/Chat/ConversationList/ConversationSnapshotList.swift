import IMClientKit
import IMCore
import SwiftUI

/// 使用不可变快照渲染；排序和业务事实继续由数据库 actor 提供。
struct ConversationSnapshotList: View {
    let store: ConversationListStore
    let query: String
    let navigation: RootNavigationStore
    @State var presentation = ConversationSnapshotPresentation()
    @State private var position = ScrollPosition(edge: .top)
    @State private var openSwipe: ConversationSwipeSelection?
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 52

    var body: some View {
        let key = ConversationListSnapshot.Key(revision: store.listRevision, archived: store.isShowingArchived, query: query)
        let snapshot = presentation.snapshot
        let visibleRows = key.sameList(as: snapshot.key) ? snapshot.rows : []
        Group {
            if key.sameList(as: snapshot.key), !snapshot.hasUnfilteredRows {
                ConversationEmptyState(
                    title: key.archived ? "没有隐藏的聊天" : "暂无会话",
                    symbol: key.archived ? "archivebox" : "bubble.left.and.bubble.right",
                    description: key.archived ? "隐藏的聊天会显示在这里。" : "与朋友聊聊，或创建群聊开启新的讨论。"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visibleRows) { row in
                            ConversationSnapshotRow(row: row, store: store, navigation: navigation, openSwipe: $openSwipe)
                                .overlay(alignment: .bottom) {
                                    Divider().padding(.leading, 12 + avatarSize + 14).allowsHitTesting(false)
                                }
                                .id(row.id)
                        }
                    }
                }
                .modifier(ConversationSwipeContainer())
                .scrollBounceBehavior(.always, axes: .vertical)
                .accessibilityIdentifier("im.conversation.list")
                .scrollPosition($position)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top > 20
                } action: { _, awayFromTop in
                    presentation.setOrderFrozen(awayFromTop)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if presentation.isOrderFrozen {
                        Button {
                            position.scrollTo(edge: .top)
                        } label: {
                            Label("回到顶部恢复排序", systemImage: "arrow.up")
                                .font(.footnote.weight(.medium))
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .accessibilityIdentifier("im.conversation.resume-order")
                    }
                }
            }
        }
        .onChange(of: key, initial: true) { old, key in
            if !key.sameList(as: old) {
                openSwipe = nil
                position.scrollTo(edge: .top)
            }
            presentation.submit(.init(key: key, conversations: store.items, pending: store.directConversationRequests))
        }
        .task { await presentation.run() }
    }
}

private struct ConversationSnapshotRow: View {
    let row: ConversationListSnapshot.Row
    let store: ConversationListStore
    let navigation: RootNavigationStore

    @Binding var openSwipe: ConversationSwipeSelection?
    @Environment(\.colorSchemeContrast) private var contrast

    // Match the plain List's secondary text while preserving the increased-contrast system color.
    private var secondaryText: Color { contrast == .increased ? .secondary : .primary.opacity(0.5) }

    @ViewBuilder var body: some View {
        switch row {
        case .conversation(let item):
            Button {
                if openSwipe != nil { openSwipe = nil }
                else if let roomID = try? RoomID(item.id) { navigation.pushConversation(.init(roomID: roomID)) }
            } label: {
                ConversationSummaryRow(item: item, secondaryText: secondaryText).equatable()
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ConversationRowButtonStyle())
            .accessibilityIdentifier("im.conversation.\(item.kind.accessibilityIdentifierComponent).\(item.id)")
            .contextMenu { conversationMenu(item) }
            .modifier(ConversationRowSwipe(item: item, selection: $openSwipe) { action in
                await store.applySwipe(action, to: item.id)
            })
        case let .pending(request, status):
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
                }.padding(.vertical, 12).padding(.horizontal, 12).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("im.conversation.local.\(request.work.id.uuidString)")

        }
    }

    @ViewBuilder private func conversationMenu(_ item: ConversationListItem) -> some View {
        Menu("会话置顶", systemImage: "pin") {
            Button(item.isPinned ? "取消置顶会话" : "置顶会话") {
                Task { await store.updateConversationState(item, isPinned: !item.isPinned) }
            }
        }
        Menu("隐藏聊天", systemImage: "eye.slash") {
            Button(item.isArchived ? "取消隐藏" : "隐藏聊天") {
                Task { await store.updateConversationState(item, isArchived: !item.isArchived) }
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

@MainActor
enum ConversationSwipeAction {
    case pin(Bool), archive(Bool), mute(Bool)
}

private extension ConversationListStore {
    func applySwipe(_ action: ConversationSwipeAction, to roomID: String) async {
        guard let item = items.first(where: { $0.id == roomID && $0.isArchived == isShowingArchived }) else { return }
        switch action {
        case .pin(let value): await updateConversationState(item, isPinned: value)
        case .archive(let value): await updateConversationState(item, isArchived: value)
        case .mute(let value):
            await updateConversationState(item, muteUntil: .some(value ? Date().addingTimeInterval(315_576_000) : nil))
        }
    }
}
