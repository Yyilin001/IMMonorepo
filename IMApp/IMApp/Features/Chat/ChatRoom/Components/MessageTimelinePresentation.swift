import IMCore
import Observation
import SwiftUI
import IMClientKit
import UIKit

enum MessageTimelineRow: Hashable, Identifiable {
    case committed(ConversationTimelineItem)
    case pending(DurableConversationSendService.Pending)
    var id: String {
        switch self {
        case .committed(let item):
            if case .message(let message, _) = item, let intentID = message.localSendIntentID {
                return "pending-" + intentID.uuidString
            }
            return item.id
        case .pending(let item): return "pending-" + item.id.uuidString
        }
    }
}

/// Publish a validated window atomically so a pending send and its acknowledgement share one row.
@MainActor @Observable
final class MessageTimelinePresentation {
    struct Snapshot: Equatable {
        let timeline: [ConversationTimelineItem]
        let pending: [DurableConversationSendService.Pending]
    }

    private(set) var rowIDs: [String] = []
    @ObservationIgnored private(set) var rows: [MessageTimelineRow] = []
    @ObservationIgnored private var rowsByID: [String: MessageTimelineRow] = [:]
    @ObservationIgnored let rowNodes = MessageRowNodeStore()
    private(set) var hasInvalidSnapshot = false
    @ObservationIgnored private(set) var revision = 0

    func rowNode(for id: String) -> MessageRowNode? {
        rowNodes.node(for: id) { rowsByID[id] }
    }

    func prepare(_ items: [ConversationTimelineItem], pending: [DurableConversationSendService.Pending]) -> [MessageTimelineRow]? {
        let next = Self.merge(items, pending: pending)
        hasInvalidSnapshot = Set(next.map(\.id)).count != next.count
        return hasInvalidSnapshot ? nil : next
    }

    func publish(_ next: [MessageTimelineRow]) {
        guard next != rows else { return }
        rows = next
        var map: [String: MessageTimelineRow] = [:]
        map.reserveCapacity(next.count)
        var nextIDs: [String] = []
        nextIDs.reserveCapacity(next.count)
        for item in next {
            map[item.id] = item
            nextIDs.append(item.id)
        }
        rowsByID = map
        rowNodes.sync(with: next)
        if nextIDs != rowIDs {
            rowIDs = nextIDs
        }
        revision &+= 1
    }

    private static func merge(_ items: [ConversationTimelineItem], pending: [DurableConversationSendService.Pending]) -> [MessageTimelineRow] {
        let confirmed = Set(items.compactMap { item -> UUID? in
            if case .message(let message, _) = item { return message.localSendIntentID }
            return nil
        })
        let pending = pending.filter { !confirmed.contains($0.id) }.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        var result: [MessageTimelineRow] = []
        result.reserveCapacity(items.count + pending.count)
        var next = 0
        // Server timeline order remains authoritative even across clock changes.
        // Local sends are inserted by their frozen creation time, independent of
        // failure status or the journal's active/terminal pagination priority.
        for item in items {
            let timestamp: Date = switch item {
            case .message(let message, _): message.createdAt
            case .activity(let activity): activity.createdAt
            }
            while next < pending.count && pending[next].createdAt <= timestamp {
                result.append(.pending(pending[next]))
                next += 1
            }
            result.append(.committed(item))
        }
        result.append(contentsOf: pending[next...].map(MessageTimelineRow.pending))
        return result
    }

}

struct OwnMessageAvatar: View {
    let key: ProfileViewLookupKey?

    var body: some View {
        Group {
            if let key {
                AuthorizedAvatarView(key: key, size: 40)
            } else {
                AvatarPlaceholder(title: "我", size: 40)
            }
        }
        .frame(width: 44, height: 44)
        .accessibilityHidden(true)
    }
}

struct MessageBubbleInsets: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minWidth: 44, minHeight: 44)
    }
}

struct MessageBubbleSurface: ViewModifier {
    let isOutgoing: Bool
    var isWithdrawn = false
    var hasPaddedText = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Group {
            if hasPaddedText { content }
            else { content.modifier(MessageBubbleInsets()) }
        }
        .background(isOutgoing && !isWithdrawn ? VisualStyle.outgoing : VisualStyle.incoming, in: shape)
        .overlay { shape.strokeBorder(VisualStyle.separator, lineWidth: 0.5).allowsHitTesting(false) }
        .contentShape(shape)
    }
}

struct PendingMessageRow: View {
    let pending: DurableConversationSendService.Pending
    var avatarKey: ProfileViewLookupKey? = nil
    let retry: () -> Void
    let cancel: () -> Void
    var rememberImage: (@MainActor (UIImage, MediaID) -> Void)? = nil
    var borrowImage: (@MainActor (UUID) async throws -> ResourceFileLease)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 5) {
                VStack(alignment: .trailing, spacing: 3) {
                    if !pending.text.isEmpty || (pending.images.isEmpty && pending.total == 0) {
                        Text(verbatim: pending.text.isEmpty ? "附件" : pending.text)
                    }
                    if !pending.images.isEmpty {
                        ForEach(pending.images, id: \.jobID) { image in
                            PendingImagePreview(image: image, remember: rememberImage, borrow: borrowImage)
                        }
                    }
                    ForEach(0..<max(0, pending.total - pending.images.count), id: \.self) { _ in
                        ConversationMediaPlaceholder(systemImage: "paperclip")
                            .frame(width: 200, height: 88)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel("待发送附件")
                    }
                }
                .foregroundStyle(.white)
                .modifier(MessageBubbleSurface(isOutgoing: true))
                HStack {
                    Text(pending.status).foregroundStyle(.secondary)
                    if pending.canRetry { Button(pending.retryTitle, action: retry) }
                    if pending.canCancel { Button("取消", action: cancel) }
                }
                .font(.caption2)
                .buttonStyle(.borderless)
                .padding(.horizontal, 4)
            }
            OwnMessageAvatar(key: avatarKey)
        }
        .accessibilityIdentifier("im.message.pending.\(pending.id.uuidString)")
    }
}

private struct PendingImagePreview: View {
    let image: PendingResourceSendSnapshot.LocalImage
    let remember: (@MainActor (UIImage, MediaID) -> Void)?
    let borrow: (@MainActor (UUID) async throws -> ResourceFileLease)?
    @Environment(\.mediaThumbnailCache) private var cache
    @State private var model = PendingImagePreviewModel()

    var body: some View {
        VStack(spacing: 6) {
            ConversationImageLayout(dimensions: image.dimensions) {
                if let thumbnail = model.thumbnail {
                    ZoomableConversationImage(image: thumbnail)
                } else {
                    ConversationMediaPlaceholder()
                }
            }
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityLabel("待发送图片")
        .task(id: image.jobID) {
            await model.load(image: image, borrow: borrow, cache: cache, remember: remember)
        }
    }
}
