import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import AVKit
import UniformTypeIdentifiers

struct ConversationMessageBubble: View {
    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    let beginEditing: () -> Void
    let showReadReceipts: () -> Void
    let beginForward: () -> Void
    @State private var originalToShare: MediaReference?

    private var textOnly: Bool {
        !message.text.isEmpty && message.replyTo == nil && message.mentions.isEmpty &&
            message.media.isEmpty && !message.entities.contains { $0.kind == .link && $0.linkURL != nil }
    }

    @ViewBuilder
    private var messageBody: some View {
        switch message.body {
        case .text(let text, let entities):
            if !text.isEmpty {
                Group {
                    if textOnly {
                        RichMessageText(text: text, entities: entities).modifier(MessageBubbleInsets())
                    } else {
                        RichMessageText(text: text, entities: entities)
                    }
                }
                .foregroundStyle(message.isOutgoing && !message.isWithdrawn ? Color.white : Color.primary)
                .accessibilityElement(children: .ignore)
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
                    .modifier(MessageOriginalSharePresenter(store: store, message: message, selection: $originalToShare))
                }
            }
            .modifier(MessageBubbleSurface(isOutgoing: message.isOutgoing, isWithdrawn: message.isWithdrawn, hasPaddedText: textOnly))
            .contextMenu { messageActions }
            MessageTimestamp(message: message)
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
                MessageOriginalShareActions(
                    message: message,
                    nodes: message.media.map { store.mediaStateNode(for: $0.mediaID) },
                    selection: $originalToShare
                )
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

/// 节点池使用弱引用，菜单和气泡需要持有同一组节点以跟随下载状态更新。
private struct MessageOriginalShareActions: View {
    let message: ConversationMessageItem
    let nodes: [MediaStateNode]
    @Binding var selection: MediaReference?

    var body: some View {
        let originals = message.media.enumerated().filter { index, _ in
            if case .downloaded = nodes[index].downloadState { return true }
            return false
        }
        if message.media.count == 1, let original = originals.first {
            Button("分享原件", systemImage: "square.and.arrow.up") { selection = original.element }
                .accessibilityIdentifier("im.message.share.\(message.id)")
        } else if !originals.isEmpty {
            Menu("分享原件", systemImage: "square.and.arrow.up") {
                ForEach(originals, id: \.element.mediaID) { index, media in
                    let name = message.presentation(for: media).resourceDescriptor?.displayName.value ?? "附件"
                    Button("\(index + 1). \(name)") { selection = media }
                        .accessibilityIdentifier("im.message.share.\(message.id).\(index)")
                }
            }
            .accessibilityIdentifier("im.message.share.\(message.id)")
        }
    }
}

struct MessageTimestamp: View {
    let message: ConversationMessageItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if message.isOutgoing {
                // 回执只改变可见性，保持时间位置和消息行尺寸不变。
                Text("已读")
                    .opacity(message.isReadByPeer ? 1 : 0)
                    .accessibilityHidden(!message.isReadByPeer)
                    .accessibilityLabel("对方已读")
                    .accessibilityIdentifier("im.message.read.\(message.id)")
            }
            // 消息正文或附件摘要已经向 VoiceOver 提供时间。
            Text(message.createdAt, format: .dateTime.hour().minute())
                .accessibilityHidden(true)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 4)
    }
}
