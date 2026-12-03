import IMV2Core
import Observation
import SwiftUI
import IMV2ClientKit
import UIKit

enum V2MessageTimelineRow: Hashable, Identifiable {
    case committed(V2ConversationTimelineItem)
    case pending(V2DurableConversationSendService.Pending)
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
final class V2MessageTimelinePresentation {
    struct Snapshot: Equatable {
        let timeline: [V2ConversationTimelineItem]
        let pending: [V2DurableConversationSendService.Pending]
    }

    private(set) var rows: [V2MessageTimelineRow] = []
    private(set) var hasInvalidSnapshot = false
    @ObservationIgnored private(set) var revision = 0

    func prepare(_ items: [V2ConversationTimelineItem], pending: [V2DurableConversationSendService.Pending]) -> [V2MessageTimelineRow]? {
        let next = Self.merge(items, pending: pending)
        hasInvalidSnapshot = Set(next.map(\.id)).count != next.count
        return hasInvalidSnapshot ? nil : next
    }

    func publish(_ next: [V2MessageTimelineRow]) {
        guard next != rows else { return }
        rows = next
        revision &+= 1
    }

    private static func merge(_ items: [V2ConversationTimelineItem], pending: [V2DurableConversationSendService.Pending]) -> [V2MessageTimelineRow] {
        let confirmed = Set(items.compactMap { item -> UUID? in
            if case .message(let message, _) = item { return message.localSendIntentID }
            return nil
        })
        let pending = pending.filter { !confirmed.contains($0.id) }.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        var result: [V2MessageTimelineRow] = []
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
        result.append(contentsOf: pending[next...].map(V2MessageTimelineRow.pending))
        return result
    }

}

struct V2MessageBubbleSurface: ViewModifier {
    let isOutgoing: Bool
    var isWithdrawn = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(isOutgoing && !isWithdrawn ? V2VisualStyle.outgoing : V2VisualStyle.incoming,
                in: UnevenRoundedRectangle(topLeadingRadius: isOutgoing ? 19 : 5,
                    bottomLeadingRadius: 19, bottomTrailingRadius: 19, topTrailingRadius: isOutgoing ? 5 : 19))
    }
}

struct V2PendingMessageRow: View {
    let pending: V2DurableConversationSendService.Pending
    let retry: () -> Void
    let cancel: () -> Void
    var rememberImage: (@MainActor (UIImage, MediaID) -> Void)? = nil
    var borrowImage: (@MainActor (UUID) async throws -> V2ResourceFileLease)? = nil

    var body: some View {
        HStack(alignment: .top) {
            Spacer(minLength: 56)
            VStack(alignment: .trailing, spacing: 5) {
                VStack(alignment: .trailing, spacing: 3) {
                    if !pending.text.isEmpty || (pending.images.isEmpty && pending.total == 0) {
                        Text(verbatim: pending.text.isEmpty ? "附件" : pending.text)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    }
                    if !pending.images.isEmpty {
                        ForEach(pending.images, id: \.jobID) { image in
                            V2PendingImagePreview(image: image, remember: rememberImage, borrow: borrowImage)
                        }
                    }
                    ForEach(0..<max(0, pending.total - pending.images.count), id: \.self) { _ in
                        V2ConversationMediaPlaceholder(systemImage: "paperclip")
                            .frame(width: 200, height: 88)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel("待发送附件")
                    }
                }
                .foregroundStyle(.white)
                .modifier(V2MessageBubbleSurface(isOutgoing: true))
                HStack {
                    Text(pending.status).foregroundStyle(.secondary)
                    if pending.canRetry { Button(pending.retryTitle, action: retry) }
                    if pending.canCancel { Button("取消", action: cancel) }
                }
                .font(.caption2)
                .buttonStyle(.borderless)
                .padding(.horizontal, 4)
            }
        }
        .accessibilityIdentifier("v2.message.pending.\(pending.id.uuidString)")
    }
}

private struct V2PendingImagePreview: View {
    let image: V2PendingResourceSendSnapshot.LocalImage
    let remember: (@MainActor (UIImage, MediaID) -> Void)?
    let borrow: (@MainActor (UUID) async throws -> V2ResourceFileLease)?
    @Environment(\.v2MediaThumbnailCache) private var cache
    @State private var thumbnail: UIImage?

    var body: some View {
        VStack(spacing: 6) {
            V2ConversationImageLayout(dimensions: image.dimensions) {
                if let thumbnail {
                    V2ZoomableConversationImage(image: thumbnail)
                } else {
                    V2ConversationMediaPlaceholder()
                }
            }
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityLabel("待发送图片")
        .task(id: image.jobID) {
            guard let borrow else { return }
            do {
                let lease = try await borrow(image.jobID)
                let result = await cache?.thumbnail(fileURL: lease.fileURL, maximumPixelSize: 1280)
                await lease.release()
                guard !Task.isCancelled else { return }
                if let pixels = result?.image {
                    remember?(pixels, image.mediaID)
                    thumbnail = pixels
                }
            } catch { }
        }
    }
}
