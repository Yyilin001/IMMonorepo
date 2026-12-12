import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import AVKit
import UniformTypeIdentifiers

struct ConversationMessageRow: View {
    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    let showProfile: (ProfileViewLookupKey) -> Void
    let beginEditing: () -> Void
    let showReadReceipts: () -> Void
    let beginForward: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if message.isOutgoing { Spacer(minLength: 44) }
            if !message.isOutgoing, let key = store.authorPresentationKey(for: message) {
                Button { showProfile(key) } label: {
                    AuthorizedAvatarView(key: store.avatarKey(forAuthor: key), size: 40)
                        .frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.plain)
                    .allowsHitTesting(!store.isSelectingMessagesForForward)
                    .accessibilityLabel("查看发送者资料")
                    .accessibilityIdentifier("im.message.author-profile.\(message.id)")
            }
            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 4) {
                if !message.isOutgoing, store.isGroupConversation, let key = store.authorPresentationKey(for: message) {
                    Button { showProfile(key) } label: {
                        AuthorizedProfileNameView(key: key)
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.leading, 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .allowsHitTesting(!store.isSelectingMessagesForForward)
                    .accessibilityIdentifier("im.message.author-name.\(message.id)")
                }
                ConversationMessageBubble(store: store, message: message, beginEditing: beginEditing, showReadReceipts: showReadReceipts, beginForward: beginForward)
            }
            if message.isOutgoing {
                if let key = store.ownAvatarKey {
                    Button { showProfile(key) } label: {
                        OwnMessageAvatar(key: key)
                    }
                    .buttonStyle(.plain)
                    .allowsHitTesting(!store.isSelectingMessagesForForward)
                    .accessibilityLabel("查看我的资料")
                    .accessibilityIdentifier("im.message.own-profile.\(message.id)")
                } else {
                    OwnMessageAvatar(key: nil)
                }
            } else {
                Spacer(minLength: 44)
            }
        }

        // Keep the row queryable without letting its identifier overwrite the
        // independently actionable message controls (edit and
        // withdrawal) in SwiftUI's accessibility bridge.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("im.message.row.\(message.id)")
        .contentShape(Rectangle())
        .overlay(alignment: message.isOutgoing ? .topLeading : .topTrailing) {
            if store.isSelectingMessagesForForward && !message.isWithdrawn {
                ForwardSelectionBadge(node: store.forwardSelectionNode(for: message.id))
            }
        }
        .onTapGesture {
            if store.isSelectingMessagesForForward { store.toggleForwardSelection(for: message) }
        }
        // VoiceOver message operations belong to the whole row, whose target
        // includes the complete bubble and surrounding touch area. Attaching
        // them to the bubble lets a one-character Text inherit actionable
        // semantics with an unusably small hit region.
        .modifier(MessageAccessibilityActions(
            canEdit: store.canEditMessage(message),
            canWithdraw: store.canWithdrawMessage(message),
            canUseMessageMenu: !message.isWithdrawn,
            reply: { store.composer.beginReply(to: message) },
            forward: beginForward,
            createFavorite: { Task { await store.createFavorite(message) } },
            edit: beginEditing,
            withdraw: { Task { await store.withdrawMessage(message) } }
        ))
        .accessibilityAction(named: Text(store.isSelectingMessagesForForward && store.forwardSelectionNode(for: message.id).isSelected ? "取消选择转发消息" : "选择转发消息")) {
            if store.isSelectingMessagesForForward { store.toggleForwardSelection(for: message) }
        }
    }
}

/// 强持有 `ForwardSelectionNode`，防止弱引用池在 body 返回后立即释放节点导致勾选状态不刷新。
private struct ForwardSelectionBadge: View {
    let node: ForwardSelectionNode

    var body: some View {
        Image(systemName: node.isSelected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(node.isSelected ? Color.accentColor : Color.secondary)
            .font(.title3)
            .padding(4)
            .accessibilityHidden(true)
    }
}
