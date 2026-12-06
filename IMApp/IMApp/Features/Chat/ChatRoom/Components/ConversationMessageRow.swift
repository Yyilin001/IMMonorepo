import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit
import AVKit
import UniformTypeIdentifiers

struct ConversationMessageRow: View {
    @State private var userProfile: UserProfileTarget?
    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    let beginEditing: () -> Void
    let showReadReceipts: () -> Void
    let beginForward: () -> Void
    let beginCopyAttachments: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            if message.isOutgoing { Spacer(minLength: 56) }
            if !message.isOutgoing, let key = store.authorPresentationKey(for: message) {
                Button { userProfile = .init(key: key) } label: {
                    if let image = store.participantAvatar(for: message) {
                        Image(uiImage: image.image).resizable().scaledToFill()
                            .frame(width: 32, height: 32)
                            .clipShape(RoundedRectangle(cornerRadius: 10.24))
                            .frame(minWidth: 44, minHeight: 44)
                            .accessibilityHidden(true)
                    } else {
                        AuthorizedAvatarView(key: key, size: 32)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }.buttonStyle(.plain).accessibilityLabel("查看发送者资料")
                    .accessibilityIdentifier("im.message.author-profile.\(message.id)")
            }
            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 4) {
                if !message.isOutgoing, store.isGroupConversation {
                    if let info = store.participantInfo(for: message) {
                        Text(info.displayName)
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.leading, 12)
                    } else if let key = store.authorPresentationKey(for: message) {
                        AuthorizedProfileNameView(key: key)
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.leading, 12)
                    }
                }
                ConversationMessageBubble(store: store, message: message, beginEditing: beginEditing, showReadReceipts: showReadReceipts, beginForward: beginForward, beginCopyAttachments: beginCopyAttachments)
            }
            if !message.isOutgoing { Spacer(minLength: 44) }
        }

        // Keep the row queryable without letting its identifier overwrite the
        // independently actionable message controls (edit and
        // withdrawal) in SwiftUI's accessibility bridge.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("im.message.row.\(message.id)")
        .contentShape(Rectangle())
        .overlay(alignment: message.isOutgoing ? .topTrailing : .topLeading) {
            if store.isSelectingMessagesForForward && !message.isWithdrawn {
                Image(systemName: store.selectedForForward(message) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(store.selectedForForward(message) ? Color.accentColor : Color.secondary)
                    .font(.title3)
                    .padding(4)
                    .accessibilityHidden(true)
            }
        }
        .onTapGesture {
            if store.isSelectingMessagesForForward { store.toggleForwardSelection(for: message) }
        }
        .userProfileSheet(item: $userProfile)
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            if visible { Task { await store.reportVisibleMessage(message) } }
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
        .accessibilityAction(named: Text(store.selectedForForward(message) ? "取消选择转发消息" : "选择转发消息")) {
            if store.isSelectingMessagesForForward { store.toggleForwardSelection(for: message) }
        }
    }
}
