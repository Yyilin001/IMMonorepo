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
    var rememberImage: (@MainActor (PlatformImage, MediaID) -> Void)? = nil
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
                            PendingImagePreview(
                                image: image,
                                targetProgress: pending.imageProgress[image.jobID] ?? 0.30,
                                isActivelyUploading: !pending.canRetry,
                                remember: rememberImage,
                                borrow: borrowImage
                            )
                        }
                    }
                    ForEach(0..<max(0, pending.total - pending.images.count), id: \.self) { _ in
                        PendingFileUploadCard(
                            targetProgress: pending.uploadProgress ?? 0.30,
                            isActivelyUploading: !pending.canRetry
                        )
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

/// 在待发送气泡与已提交消息之间无缝衔接 30% → 90% → 100% 的像素渐进进度。
@MainActor
enum UploadRevealProgressTracker {
    private static var progressByMediaID: [MediaID: Double] = [:]
    private static var insertionOrder: [MediaID] = []

    static func peek(for mediaID: MediaID) -> Double? {
        progressByMediaID[mediaID]
    }

    static func record(_ progress: Double, for mediaID: MediaID) {
        let clamped = min(0.90, max(0.30, progress))
        if progressByMediaID[mediaID] == nil {
            insertionOrder.append(mediaID)
            if insertionOrder.count > 64 {
                let oldest = insertionOrder.removeFirst()
                progressByMediaID.removeValue(forKey: oldest)
            }
        }
        progressByMediaID[mediaID] = max(progressByMediaID[mediaID] ?? 0.30, clamped)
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
    let targetProgress: Double
    let isActivelyUploading: Bool
    @State private var displayedProgress: Double

    init(targetProgress: Double, isActivelyUploading: Bool) {
        self.targetProgress = targetProgress
        self.isActivelyUploading = isActivelyUploading
        _displayedProgress = State(initialValue: min(0.90, max(0.30, targetProgress)))
    }

    var body: some View {
        let clampedTarget = min(0.90, max(0.30, targetProgress))
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "paperclip")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
                Text("正在上传附件")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text("\(Int((displayedProgress * 100).rounded()))%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
            DitherProgressBar(
                progress: displayedProgress,
                rows: 4,
                cellSize: 2.5,
                spacing: 0.9,
                filledColor: .white,
                emptyColor: .white.opacity(0.28)
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .frame(width: 220)
        .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("待发送附件")
        .accessibilityValue("\(Int((displayedProgress * 100).rounded()))%")
        .onChange(of: clampedTarget) { _, next in
            guard next > displayedProgress else { return }
            withAnimation(.smooth(duration: 0.45)) {
                displayedProgress = next
            }
        }
        .task(id: isActivelyUploading) {
            guard isActivelyUploading else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                let softCeiling = min(0.88, max(clampedTarget + 0.14, 0.72))
                guard displayedProgress < softCeiling else { continue }
                let step = min(0.015, (softCeiling - displayedProgress) * 0.25)
                guard step >= 0.002 else { continue }
                withAnimation(.linear(duration: 0.16)) {
                    displayedProgress = min(softCeiling, displayedProgress + step)
                }
            }
        }
    }
}

private struct PendingImagePreview: View {
    let image: PendingResourceSendSnapshot.LocalImage
    let targetProgress: Double
    let isActivelyUploading: Bool
    let remember: (@MainActor (PlatformImage, MediaID) -> Void)?
    let borrow: (@MainActor (UUID) async throws -> ResourceFileLease)?
    @Environment(\.imWindowSize) private var imWindowSize
    @Environment(\.mediaThumbnailCache) private var cache
    @State private var model = PendingImagePreviewModel()
    @State private var displayedProgress: Double

    init(
        image: PendingResourceSendSnapshot.LocalImage,
        targetProgress: Double,
        isActivelyUploading: Bool,
        remember: (@MainActor (PlatformImage, MediaID) -> Void)?,
        borrow: (@MainActor (UUID) async throws -> ResourceFileLease)?
    ) {
        self.image = image
        self.targetProgress = targetProgress
        self.isActivelyUploading = isActivelyUploading
        self.remember = remember
        self.borrow = borrow
        let initial = max(
            UploadRevealProgressTracker.peek(for: image.mediaID) ?? 0.30,
            min(0.90, max(0.30, targetProgress))
        )
        _displayedProgress = State(initialValue: initial)
    }

    var body: some View {
        let clampedTarget = min(0.90, max(0.30, targetProgress))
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
                        }
                    } else if image.isVideo {
                        Color.black.opacity(0.75)
                    } else {
                        ConversationMediaPlaceholder()
                    }
                    if image.isVideo {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 40))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white.opacity(0.85), .black.opacity(0.45))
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
                UploadProgressOverlayBar(progress: displayedProgress)
            }
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityLabel(image.isVideo ? "待发送视频" : "待发送图片")
        .accessibilityValue("已上传 \(Int((displayedProgress * 100).rounded()))%")
        .onAppear {
            UploadRevealProgressTracker.record(displayedProgress, for: image.mediaID)
            if clampedTarget > displayedProgress {
                withAnimation(.smooth(duration: 0.45)) {
                    displayedProgress = clampedTarget
                }
                UploadRevealProgressTracker.record(clampedTarget, for: image.mediaID)
            }
        }
        .onChange(of: clampedTarget) { _, next in
            guard next > displayedProgress else { return }
            withAnimation(.smooth(duration: 0.45)) {
                displayedProgress = next
            }
            UploadRevealProgressTracker.record(next, for: image.mediaID)
        }
        .task(id: isActivelyUploading) {
            guard isActivelyUploading else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                let softCeiling = min(0.88, max(clampedTarget + 0.14, 0.72))
                guard displayedProgress < softCeiling else { continue }
                let step = min(0.015, (softCeiling - displayedProgress) * 0.25)
                guard step >= 0.002 else { continue }
                let next = min(softCeiling, displayedProgress + step)
                withAnimation(.linear(duration: 0.16)) {
                    displayedProgress = next
                }
                UploadRevealProgressTracker.record(next, for: image.mediaID)
            }
        }
        .task(id: image.jobID) {
            await model.load(image: image, borrow: borrow, cache: cache, remember: remember)
        }
    }
}
