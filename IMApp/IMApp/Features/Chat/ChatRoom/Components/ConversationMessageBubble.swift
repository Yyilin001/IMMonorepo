import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import UIKit
import AVKit
import UniformTypeIdentifiers

struct ConversationMessageBubble: View {
    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    let beginEditing: () -> Void
    let showReadReceipts: () -> Void
    let beginForward: () -> Void
    let beginCopyAttachments: () -> Void

    @ViewBuilder
    private var messageBody: some View {
        switch message.body {
        case .text(let text, let entities):
            if !text.isEmpty {
                ZStack(alignment: message.isOutgoing ? .trailing : .leading) {
                    RichMessageText(text: text, entities: entities)
                        // A withdrawn-message bubble already has a neutral
                        // background. Keep its tombstone readable rather than
                        // using low-contrast secondary text on that surface.
                        .foregroundStyle(message.isOutgoing && !message.isWithdrawn ? Color.white : Color.primary)
                        .accessibilityHidden(true)
                }
                // Do not let a short Text view become the accessible node:
                // the wrapper is the message body and owns a full target.
                .frame(minWidth: 44, minHeight: 44, alignment: message.isOutgoing ? .trailing : .leading)
                .accessibilityElement()
                .accessibilityLabel(text)
                .accessibilityValue(Text(message.createdAt, format: .dateTime.hour().minute()))
                .accessibilityIdentifier("im.message.body.\(message.id)")
            }
        }
    }

    var body: some View {
        VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 5) {
            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 3) {
                if let replyTo = message.replyTo {
                    Label(store.replyPreview(for: replyTo), systemImage: "arrowshape.turn.up.left")
                        .font(.caption)
                        .foregroundStyle(message.isOutgoing && !message.isWithdrawn ? Color.white : Color.secondary)
                        .lineLimit(1)
                        .accessibilityLabel("回复：\(store.replyPreview(for: replyTo))")
                        .accessibilityIdentifier("im.message.reply.reference.\(message.id)")
                }
                messageBody
                if !message.mentions.isEmpty {
                    Text(mentionSummary)
                        .font(.caption)
                        .foregroundStyle(message.isOutgoing && !message.isWithdrawn ? Color.white : Color.secondary)
                        .accessibilityLabel(mentionSummary)
                        .accessibilityIdentifier("im.message.mentions.\(message.id)")
                }
                let links = Array(Set(message.entities.compactMap { entity -> URL? in
                    entity.kind == .link ? entity.linkURL : nil
                }))
                if !links.isEmpty {
                    ForEach(links, id: \.self) { url in
                        SafeLinkPreview(url: url, messageID: message.id)
                    }
                }
                if !message.media.isEmpty {
                    VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 6) {
                        ForEach(Array(message.media.enumerated()), id: \.element.mediaID) { index, media in
                            ConversationMediaAttachmentRow(
                                store: store,
                                message: message,
                                media: media,
                                presentation: message.presentation(for: media),
                                index: index
                            )
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("消息附件")
                    .accessibilityValue(message.text.isEmpty
                        ? attachmentSummary + ", " + message.createdAt.formatted(.dateTime.hour().minute())
                        : attachmentSummary)
                    .accessibilityIdentifier("im.message.attachments.\(message.id)")
                }
            }
            .modifier(MessageBubbleSurface(isOutgoing: message.isOutgoing, isWithdrawn: message.isWithdrawn))
            .contextMenu { messageActions }
            // The message body (or attachment summary) announces this time.
            // Keep one readable message target instead of a second tiny node.
            Text(message.createdAt, format: .dateTime.hour().minute())
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .accessibilityHidden(true)
            if message.isOutgoing && message.isReadByPeer {
                Text("已读")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("对方已读")
                    .accessibilityIdentifier("im.message.read.\(message.id)")
            }
            if message.isForwarded {
                Label("转发的消息", systemImage: "arrowshape.turn.up.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("im.message.forwarded.\(message.id)")
            }
            if store.isGroupConversation && message.isPinnedInGroup {
                Label("已置顶", systemImage: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("im.group.message.pinned.\(message.id)")
            }
        }
    }

    @ViewBuilder
    private var messageActions: some View {
        if !message.isWithdrawn {
            Button("回复", systemImage: "arrowshape.turn.up.left") { store.composer.beginReply(to: message) }
                .accessibilityIdentifier("im.message.reply.\(message.id)")
        }
        if message.isOutgoing && store.isGroupConversation && !message.isWithdrawn {
            Button("查看已读", systemImage: "checkmark.message") { showReadReceipts() }
                .accessibilityIdentifier("im.message.group-readers.\(message.id)")
        }
        if !message.isWithdrawn {
            Button("转发", systemImage: "arrowshape.turn.up.right") { beginForward() }
                .accessibilityIdentifier("im.message.forward.\(message.id)")
            if !message.media.isEmpty {
                Button("复制附件到会话", systemImage: "doc.on.doc", action: beginCopyAttachments)
            }
        }
        if store.canEditMessage(message) {
            Button("编辑", systemImage: "pencil") { beginEditing() }
                .accessibilityIdentifier("im.message.edit.\(message.id)")
        }
        if store.canWithdrawMessage(message) {
            Button("撤回", systemImage: "arrow.uturn.backward", role: .destructive) {
                Task { await store.withdrawMessage(message) }
            }
            .disabled(!store.canWithdrawMessage(message))
            .accessibilityValue(store.isMessageActionInFlight(message) ? "正在保存消息操作" : "")
            .accessibilityIdentifier("im.message.withdraw.\(message.id)")
        }
        if !message.isWithdrawn {
            Button("收藏", systemImage: "star") { Task { await store.createFavorite(message) } }
            .accessibilityIdentifier("im.message.favorite.\(message.id)")
            if store.groupManagement.canManageMessages && !message.isWithdrawn {
                Button("管理移除消息", systemImage: "trash", role: .destructive) {
                    Task { await store.groupManagement.prepareMessageRemoval(message) }
                }
                .accessibilityIdentifier("im.group.message.remove.\(message.id)")
            }
            if store.isGroupConversation {
                Button(message.isPinnedInGroup ? "取消置顶消息" : "置顶消息", systemImage: message.isPinnedInGroup ? "pin.slash" : "pin") { Task { await store.groupManagement.pinInGroup(message) } }
                    .accessibilityIdentifier("im.group.message.pin.\(message.id)")
            }
        }
    }

    private var attachmentSummary: String {
        let images = message.mediaPresentations.filter { $0.kind == .image || $0.kind == .animatedImage }.count
        let videos = message.mediaPresentations.filter { $0.kind == .video }.count
        let audio = message.mediaPresentations.filter { $0.kind == .audio }.count
        let files = message.media.count - images - videos - audio
        let components = [
            images > 0 ? "\(images) 张图片" : nil,
            videos > 0 ? "\(videos) 个视频" : nil,
            audio > 0 ? "\(audio) 个音频" : nil,
            files > 0 ? "\(files) 个文件" : nil,
        ].compactMap { $0 }
        return components.joined(separator: "、")
    }

    private var mentionSummary: String {
        let userCount = message.mentions.reduce(into: 0) { count, target in
            if case .user = target { count += 1 }
        }
        let includesEveryone = message.mentions.contains(.everyone)
        switch (includesEveryone, userCount) {
        case (true, 0): return "提及所有人"
        case (true, _): return "提及所有人及 \(userCount) 位成员"
        case (false, _): return "提及 \(userCount) 位成员"
        }
    }
}
