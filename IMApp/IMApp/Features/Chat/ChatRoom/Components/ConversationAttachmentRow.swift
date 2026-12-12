import Foundation
import IMClientKit
import IMCore
import Observation
import SwiftUI
import AVKit
import UniformTypeIdentifiers

struct ConversationAttachmentRow: View {
    @Bindable var store: ConversationComposerStore
    let attachment: ConversationAttachmentItem
    @State private var model = ConversationAttachmentRowModel()

    var body: some View {
        let removalLabel = "移除附件 " + attachment.displayName
        let removeIdentifier = "im.message.attachment.remove." + attachment.id.uuidString
        let isVideo = attachment.attachment.contentType.hasPrefix("video/")
        HStack(spacing: 8) {
            if let preview = model.preview {
                Image(platformImage: preview).resizable().scaledToFill()
                    .frame(width: 48, height: 48)
                    .overlay {
                        if isVideo {
                            Image(systemName: "play.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .shadow(radius: 2)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: isVideo ? "video.fill" : attachmentIcon(for: attachment.state))
                    .foregroundStyle(attachmentColor(for: attachment.state))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.displayName)
                    .lineLimit(1)
                Text(attachmentStatusText(for: attachment.state))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("附件 " + attachment.displayName)
            .accessibilityValue(attachmentStatusText(for: attachment.state))
            Spacer()
            if store.attachments.count > 1 {
                Menu("调整顺序", systemImage: "arrow.left.arrow.right") {
                    Button("向前移动") { store.moveAttachment(id: attachment.id, step: -1) }
                        .disabled(store.attachments.first?.id == attachment.id)
                    Button("向后移动") { store.moveAttachment(id: attachment.id, step: 1) }
                        .disabled(store.attachments.last?.id == attachment.id)
                }
                .labelStyle(.iconOnly)
                .disabled(store.isSending)
            }
            Button("移除", role: .destructive) {
                Task { await store.removeAttachment(id: attachment.id) }
            }
            .frame(minWidth: 44, minHeight: 44)
            .disabled(store.isSending)
            .accessibilityLabel(removalLabel)
            .accessibilityIdentifier(removeIdentifier)
        }
        .task(id: attachment.id) {
            await model.load(attachment: attachment) { id in
                try await store.borrowAttachment(id: id)
            }
        }
    }

    private func attachmentIcon(for state: ConversationAttachmentItem.State) -> String {
        switch state {
        case .staged: "paperclip"
        case .uploading: "arrow.up.circle"
        case .available: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private func attachmentColor(for state: ConversationAttachmentItem.State) -> Color {
        switch state {
        case .staged: .secondary
        case .uploading: .blue
        case .available: .green
        case .failed: .red
        }
    }

    private func attachmentStatusText(for state: ConversationAttachmentItem.State) -> String {
        switch state {
        case .staged: "\(ResourceDisplay.bytes(attachment.attachment.byteCount)) · 已就绪"
        case .uploading: "正在上传并等待安全扫描"
        case .available: "已准备发送"
        case .failed: "上传失败，可重试"
        }
    }
}
