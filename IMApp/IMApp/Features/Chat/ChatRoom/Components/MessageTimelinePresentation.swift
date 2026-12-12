import IMCore
import Observation
import ProgressivePixelReveal
import SwiftUI
import IMClientKit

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
        var revision: UInt64 = 0
    }

    private(set) var rowIDs: [String] = []
    @ObservationIgnored private(set) var rows: [MessageTimelineRow] = []
    @ObservationIgnored private var rowsByID: [String: MessageTimelineRow] = [:]
    @ObservationIgnored let rowNodes = MessageRowNodeStore()
    private(set) var hasInvalidSnapshot = false
    @ObservationIgnored private(set) var revision = 0

    #if os(iOS)
    func contains(_ key: MessageZoomID) -> Bool {
        rowsByID[key.rowID].map(key.matches) ?? false
    }
    #endif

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

struct OptionalMessageBubbleSurface: ViewModifier {
    let enabled: Bool
    let isOutgoing: Bool
    var isWithdrawn = false
    var hasPaddedText = false

    func body(content: Content) -> some View {
        if enabled {
            content.modifier(MessageBubbleSurface(
                isOutgoing: isOutgoing,
                isWithdrawn: isWithdrawn,
                hasPaddedText: hasPaddedText
            ))
        } else {
            content
        }
    }
}

struct PendingMessageRow: View {
    let pending: DurableConversationSendService.Pending
    var avatarKey: ProfileViewLookupKey? = nil
    let retry: () -> Void
    let cancel: () -> Void
    var rememberImage: (@MainActor (PlatformImage, MediaID) -> Void)? = nil
    var borrowImage: (@MainActor (UUID) async throws -> ResourceFileLease)? = nil

    private var imageOnly: Bool {
        pending.text.isEmpty && !pending.images.isEmpty && pending.fileUploads.isEmpty &&
            pending.total == pending.images.count && pending.images.allSatisfy { !$0.isVideo }
    }

    private var fileOnly: Bool {
        pending.text.isEmpty && pending.images.isEmpty && pending.total > 0
    }

    private var usesStandaloneMediaSurface: Bool {
        imageOnly || fileOnly
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Spacer(minLength: 44)
            VStack(alignment: .trailing, spacing: 5) {
                VStack(alignment: .trailing, spacing: 6) {
                    if !pending.text.isEmpty || (pending.images.isEmpty && pending.total == 0) {
                        Text(verbatim: pending.text.isEmpty ? "附件" : pending.text)
                    }
                    if !pending.images.isEmpty {
                        ForEach(pending.images, id: \.jobID) { image in
                            PendingImagePreview(
                                image: image,
                                targetProgress: pending.jobProgress[image.jobID] ?? 0.0,
                                cornerRadius: imageOnly ? 14 : 10,
                                remember: rememberImage,
                                borrow: borrowImage
                            )
                        }
                    }
                    ForEach(pending.fileUploads, id: \.jobID) { upload in
                        PendingFileUploadCard(
                            targetProgress: pending.jobProgress[upload.jobID] ?? 0,
                            totalBytes: upload.totalBytes,
                            isStandaloneCard: fileOnly
                        )
                    }
                    ForEach(0..<max(0, pending.total - pending.images.count - pending.fileUploads.count), id: \.self) { _ in
                        PendingFileUploadCard(
                            targetProgress: nil,
                            totalBytes: nil,
                            isStandaloneCard: fileOnly
                        )
                    }
                }
                .foregroundStyle(usesStandaloneMediaSurface ? Color.primary : Color.white)
                .modifier(OptionalMessageBubbleSurface(
                    enabled: !usesStandaloneMediaSurface,
                    isOutgoing: true
                ))
                HStack {
                    // 上传百分比已在每个附件上展示，保留等待、失败和处理中的提示。
                    if !pending.reportsUpload || (pending.uploadProgress ?? 1) >= 1 {
                        Text(pending.status).foregroundStyle(.secondary)
                    }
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

/// 在待发送气泡与已提交消息之间平滑衔接真实资源上传的像素渐进进度（0% → 100%）。
@MainActor
enum UploadRevealProgressTracker {
    private static var progressByMediaID: [MediaID: Double] = [:]
    private static var insertionOrder: [MediaID] = []

    static func peek(for mediaID: MediaID) -> Double? {
        progressByMediaID[mediaID]
    }

    static func record(_ progress: Double, for mediaID: MediaID) {
        let clamped = min(1.0, max(0.0, progress))
        if progressByMediaID[mediaID] == nil {
            insertionOrder.append(mediaID)
            if insertionOrder.count > 64 {
                let oldest = insertionOrder.removeFirst()
                progressByMediaID.removeValue(forKey: oldest)
            }
        }
        progressByMediaID[mediaID] = clamped
    }

    static func clear(for mediaID: MediaID) {
        progressByMediaID.removeValue(forKey: mediaID)
        insertionOrder.removeAll { $0 == mediaID }
    }
}

/// 120Hz 同步插值的上传进度条浮层（`DitherProgressBar` + `Animatable` 百分比数字同步过渡）。
struct UploadProgressOverlayBar: View, @preconcurrency Animatable {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let clamped = min(max(progress, 0.0), 1.0)
        HStack(spacing: 8) {
            DitherProgressBar(
                progress: clamped,
                rows: 3,
                cellSize: 2.2,
                spacing: 0.8,
                filledColor: .white,
                emptyColor: .white.opacity(0.28)
            )
            Text("\(Int((clamped * 100).rounded()))%")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 34, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(8)
    }
}

private struct PendingFileUploadCard: View {
    let targetProgress: Double?
    let totalBytes: Int64?
    let isStandaloneCard: Bool
    @State private var displayedProgress: Double

    init(targetProgress: Double?, totalBytes: Int64? = nil, isStandaloneCard: Bool = false) {
        self.targetProgress = targetProgress
        self.totalBytes = totalBytes
        self.isStandaloneCard = isStandaloneCard
        _displayedProgress = State(initialValue: min(1.0, max(0.0, targetProgress ?? 0)))
    }

    private var subtitleText: String {
        var parts: [String] = []
        if let totalBytes, totalBytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
        }
        if targetProgress != nil {
            parts.append("上传中 \(Int((displayedProgress * 100).rounded()))%")
        } else {
            parts.append("正在准备")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let clampedTarget = min(1.0, max(0.0, targetProgress ?? 0))
        let shape = RoundedRectangle(cornerRadius: isStandaloneCard ? 14 : 12, style: .continuous)
        let primaryColor: Color = isStandaloneCard ? .primary : .white
        let secondaryColor: Color = isStandaloneCard ? .secondary : .white.opacity(0.82)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isStandaloneCard ? VisualStyle.accent.opacity(0.14) : Color.white.opacity(0.2))
                        .frame(width: 44, height: 44)
                    Image(systemName: "doc.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(isStandaloneCard ? VisualStyle.accent : .white)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text("文件附件")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(secondaryColor)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            DitherProgressBar(
                progress: displayedProgress,
                rows: 3,
                cellSize: 2.4,
                spacing: 0.9,
                filledColor: isStandaloneCard ? VisualStyle.accent : .white,
                emptyColor: isStandaloneCard ? VisualStyle.accent.opacity(0.18) : .white.opacity(0.28)
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .frame(width: isStandaloneCard ? 248 : 232, alignment: .leading)
        .background(
            isStandaloneCard ? VisualStyle.incoming : Color.white.opacity(0.14),
            in: shape
        )
        .overlay {
            if isStandaloneCard {
                shape.strokeBorder(VisualStyle.separator, lineWidth: 0.5).allowsHitTesting(false)
            }
        }
        .shadow(color: isStandaloneCard ? .black.opacity(0.04) : .clear, radius: 3, y: 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("待发送附件")
        .accessibilityValue(targetProgress == nil ? "正在准备附件" : "\(Int(displayedProgress * 100))%")
        .onChange(of: clampedTarget) { _, next in
            guard next != displayedProgress else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                displayedProgress = next
            }
        }
    }
}

private struct PendingImagePreview: View {
    let image: PendingResourceSendSnapshot.LocalImage
    let targetProgress: Double
    let cornerRadius: CGFloat
    let remember: (@MainActor (PlatformImage, MediaID) -> Void)?
    let borrow: (@MainActor (UUID) async throws -> ResourceFileLease)?
    @Environment(\.imWindowSize) private var imWindowSize
    @Environment(\.mediaThumbnailCache) private var cache
    @State private var model = PendingImagePreviewModel()
    @State private var displayedProgress: Double

    init(
        image: PendingResourceSendSnapshot.LocalImage,
        targetProgress: Double,
        cornerRadius: CGFloat = 10,
        remember: (@MainActor (PlatformImage, MediaID) -> Void)?,
        borrow: (@MainActor (UUID) async throws -> ResourceFileLease)?
    ) {
        self.image = image
        self.targetProgress = targetProgress
        self.cornerRadius = cornerRadius
        self.remember = remember
        self.borrow = borrow
        let clamped = min(1.0, max(0.0, targetProgress))
        _displayedProgress = State(initialValue: clamped)
    }

    var body: some View {
        let clampedTarget = min(1.0, max(0.0, targetProgress))
        VStack(spacing: 6) {
            ConversationImageLayout(
                dimensions: image.dimensions,
                maxHeight: DuoLayoutMetrics.mediaBubbleMaxHeight(containerHeight: imWindowSize.height)
            ) {
                ZStack {
                    if let thumbnail = model.thumbnail {
                        if image.isVideo {
                            Image(platformImage: thumbnail)
                                .resizable()
                                .scaledToFill()
                                .progressivePixelReveal(
                                    progress: displayedProgress,
                                    densityScale: 1.0,
                                    fillMode: .dissolve,
                                    colorStyle: .fullSpectrum
                                )
                        } else {
                            ZoomableConversationImage(image: thumbnail)
                                .progressivePixelReveal(
                                    progress: displayedProgress,
                                    densityScale: 1.0,
                                    fillMode: .dissolve,
                                    colorStyle: .fullSpectrum
                                )
                                .messageZoomSource(image.mediaID)
                        }
                    } else if image.isVideo {
                        Color.black.opacity(0.75)
                    } else {
                        ConversationMediaPlaceholder()
                    }
                }
                .overlay(alignment: .topLeading) {
                    if image.isVideo {
                        HStack(spacing: 4) {
                            Image(systemName: "video.fill")
                                .font(.caption2)
                            if let durationText = MediaDurationFormatting.formatted(image.durationMilliseconds) {
                                Text(durationText)
                                    .font(.caption2.weight(.medium))
                                    .monospacedDigit()
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(8)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if displayedProgress < 1 {
                    UploadProgressOverlayBar(progress: displayedProgress)
                        .transition(.opacity)
                }
            }
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .accessibilityLabel(image.isVideo ? "待发送视频" : "待发送图片")
        .accessibilityValue("已上传 \(Int(displayedProgress * 100))%")
        .onAppear {
            UploadRevealProgressTracker.record(displayedProgress, for: image.mediaID)
            if clampedTarget != displayedProgress {
                withAnimation(.easeOut(duration: 0.22)) {
                    displayedProgress = clampedTarget
                }
                UploadRevealProgressTracker.record(clampedTarget, for: image.mediaID)
            }
        }
        .onChange(of: clampedTarget) { _, next in
            guard next != displayedProgress else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                displayedProgress = next
            }
            UploadRevealProgressTracker.record(next, for: image.mediaID)
        }
        .task(id: image.jobID) {
            await model.load(image: image, borrow: borrow, cache: cache, remember: remember)
        }
    }
}
