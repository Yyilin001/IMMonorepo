import AVKit
import Foundation
import ImageIO
import IMClientKit
import IMCore
import Observation
import ProgressivePixelReveal
import QuickLook
#if canImport(QuickLookUI)
import QuickLookUI
#endif
import SwiftUI
import UniformTypeIdentifiers

struct ConversationMediaAttachmentRow: View {
    @Bindable var store: ConversationDetailStore
    let message: ConversationMessageItem
    let media: MediaReference
    let presentation: MediaPresentation
    let index: Int
    var isStandaloneSurface: Bool = false

    var body: some View {
        // 必须由子 View 强持有 `mediaNode`：MediaStateNodeStore 仅保存弱引用，
        // 若只在当前 body 局部变量里读取，body 返回后 ARC 会立即释放节点，
        // 导致冷启动首次 loadImagePreview 完成后状态更新丢失、图片一直停在占位图。
        ConversationMediaAttachmentRowContent(
            store: store,
            mediaNode: store.mediaStateNode(for: media.mediaID),
            message: message,
            media: media,
            presentation: presentation,
            index: index,
            isStandaloneSurface: isStandaloneSurface
        )
    }
}

private struct ConversationMediaAttachmentRowContent: View {
    private enum PresentedSheet: Identifiable {
        case player
        case preview
        var id: String { switch self { case .player: "player"; case .preview: "preview" } }
    }

    @State private var coverID = UUID()
    @Environment(\.accountResourceLibrary) private var library
    @Environment(\.imWindowSize) private var imWindowSize
    #if os(iOS)
    @Environment(\.messageZoomRow) private var zoomRow
    #endif
    @State private var quickLookPath = NavigationPath()

    @Bindable var store: ConversationDetailStore
    let mediaNode: MediaStateNode
    let message: ConversationMessageItem
    let media: MediaReference
    let presentation: MediaPresentation
    let index: Int
    let isStandaloneSurface: Bool
    @State private var presentedSheet: PresentedSheet?
    @State private var streamingSheet = false
    @State private var previewRequested = false
    @State private var model = ConversationMediaAttachmentRowModel()
    @State private var completionRevealProgress: Double
    @State private var showsCompletionBar: Bool

    init(
        store: ConversationDetailStore,
        mediaNode: MediaStateNode,
        message: ConversationMessageItem,
        media: MediaReference,
        presentation: MediaPresentation,
        index: Int,
        isStandaloneSurface: Bool = false
    ) {
        self.store = store
        self.mediaNode = mediaNode
        self.message = message
        self.media = media
        self.presentation = presentation
        self.index = index
        self.isStandaloneSurface = isStandaloneSurface
        let pendingProgress = message.isOutgoing ? UploadRevealProgressTracker.peek(for: media.mediaID) : nil
        let needsCompletionReveal = (pendingProgress ?? 1.0) < 0.999
        _completionRevealProgress = State(initialValue: needsCompletionReveal ? (pendingProgress ?? 1.0) : 1.0)
        _showsCompletionBar = State(initialValue: needsCompletionReveal)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if presentation.kind == .file {
                fileAttachmentCard(mediaNode: mediaNode)
            } else if presentation.kind == .image || presentation.kind == .animatedImage {
                imageAttachment(mediaNode: mediaNode)
                transferSection(mediaNode: mediaNode)
            } else if presentation.kind == .video {
                videoAttachment(mediaNode: mediaNode)
                transferSection(mediaNode: mediaNode)
            } else {
                switch mediaNode.downloadState {
                case .notDownloaded:
                    if presentation.kind == .audio {
                        Button("播放音频", systemImage: "play.circle") { streamingSheet = true }
                            .frame(minWidth: 44, minHeight: 44)
                            .accessibilityIdentifier(identifier + ".play")
                    }
                    if mediaNode.transfer == nil { downloadButton(title: downloadTitle, systemImage: "arrow.down.circle") }
                case .downloading:
                    if mediaNode.transfer == nil {
                        Label("正在下载\(kindLabel)", systemImage: "arrow.down.circle")
                            .font(.caption)
                            .foregroundStyle(secondaryContentColor)
                            .accessibilityLabel("正在下载\(kindLabel)")
                            .accessibilityIdentifier(identifier)
                    }
                case .downloaded(let downloaded):
                    downloadedContent(downloaded)
                case .failed:
                    if mediaNode.transfer == nil { downloadButton(title: "重新下载\(kindLabel)", systemImage: "arrow.clockwise") }
                }
                transferSection(mediaNode: mediaNode)
            }
        }
        .environment(store)
        .onChange(of: presentedSheet != nil || streamingSheet) { _, shown in store.setMediaPresented(shown, id: coverID) }
        .foregroundStyle(usesNativeCardForeground ? Color.primary : contentColor)
        .tint(usesNativeCardForeground ? VisualStyle.accent : contentColor)
        .sheet(isPresented: $streamingSheet) {
            player(downloaded: nil)
        }
        .sheet(item: $presentedSheet) { sheet in
            switch sheet {
            case .player:
                if case .downloaded(let downloaded) = mediaNode.downloadState {
                    player(downloaded: downloaded)
                }
            case .preview:
                if let item = model.preview {
                    NavigationStack(path: $quickLookPath) {
                        ResourceQuickLook(presentation: item)
                            .navigationTitle(item.descriptor.displayName.value).platformInlineNavigationTitle()
                            .toolbar { ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { presentedSheet = nil }
                            } }
                    }
                }
            }
        }
        .onChange(of: presentedSheet) { _, value in
            if value == nil { Task { await model.dismissPreview() } }
        }
        .onChange(of: message.isWithdrawn) { _, withdrawn in
            if withdrawn { streamingSheet = false; presentedSheet = nil }
        }
        .task(id: [message.id, String(message.revision), media.mediaID.rawValue].joined(separator: ":")) {
            await store.loadMediaRow(media, from: message, presentation: presentation)
        }
        .onDisappear {
            store.setMediaPresented(false, id: coverID)
            store.releaseRowFiles(for: media.mediaID)
            previewRequested = false
            Task { await model.dismissPreview() }
        }
    }

    private var usesNativeCardForeground: Bool {
        isStandaloneSurface && presentation.kind == .file
    }

    @ViewBuilder
    private func transferSection(mediaNode: MediaStateNode) -> some View {
        if let transfer = mediaNode.transfer, let library {
            MessageDownloadProgress(transfer: transfer)
            if !transfer.actions.isEmpty {
                ResourceTransferControls(center: library.center, transfer: transfer).id(transfer.id)
            }
        }
    }

    @ViewBuilder
    private func fileAttachmentCard(mediaNode: MediaStateNode) -> some View {
        let displayName = presentation.resourceDescriptor?.displayName.value ?? "文件"
        let badge = FileCardStyle.resolve(fileName: displayName, contentType: presentation.contentType)
        let cardShape = RoundedRectangle(cornerRadius: isStandaloneSurface ? 14 : 12, style: .continuous)
        let primaryText: Color = usesNativeCardForeground ? .primary : contentColor
        let secondaryText: Color = usesNativeCardForeground ? .secondary : secondaryContentColor
        let downloadedMedia: DownloadedConversationMedia? = {
            if case .downloaded(let downloaded) = mediaNode.downloadState { return downloaded }
            return nil
        }()
        let subtitle: String = {
            var parts: [String] = []
            if !badge.shortLabel.isEmpty { parts.append(badge.shortLabel) }
            if presentation.byteCount > 0 { parts.append(byteCountLabel) }
            switch mediaNode.downloadState {
            case .notDownloaded:
                parts.append(mediaNode.needsAuthorization ? "联网打开" : "点击下载")
            case .downloading:
                parts.append("正在下载")
            case .downloaded:
                parts.append("已下载")
            case .failed:
                parts.append("下载失败 · 点击重试")
            }
            return parts.joined(separator: " · ")
        }()
        let cardContent = VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(usesNativeCardForeground ? badge.accent.opacity(0.14) : Color.white.opacity(message.isOutgoing ? 0.2 : 0.12))
                        .frame(width: 44, height: 44)
                    Image(systemName: badge.symbol)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(usesNativeCardForeground ? badge.accent : (message.isOutgoing ? .white : badge.accent))
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(primaryText)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.leading)
                        .accessibilityIdentifier(identifier + ".name")
                    Text(subtitle)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                fileCardTrailingIndicator(state: mediaNode.downloadState, accent: badge.accent)
            }

            if let transfer = mediaNode.transfer, let library {
                VStack(alignment: .leading, spacing: 6) {
                    Divider()
                        .opacity(usesNativeCardForeground ? 0.6 : 0.25)
                    MessageDownloadProgress(transfer: transfer, expandsHorizontally: true)
                    if !transfer.actions.isEmpty {
                        ResourceTransferControls(center: library.center, transfer: transfer)
                            .id(transfer.id)
                            .font(.caption)
                    }
                }
            }

            if let failure = model.fileActionFailure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(secondaryText)
                    .accessibilityIdentifier(identifier + ".feedback")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .frame(width: isStandaloneSurface ? 248 : 232, alignment: .leading)
        .background(
            usesNativeCardForeground
                ? VisualStyle.incoming
                : (message.isOutgoing ? Color.white.opacity(0.14) : Color.primary.opacity(0.05)),
            in: cardShape
        )
        .overlay {
            if usesNativeCardForeground {
                cardShape
                    .strokeBorder(VisualStyle.separator, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
        .shadow(color: usesNativeCardForeground ? .black.opacity(0.04) : .clear, radius: 3, y: 1)
        .contentShape(cardShape)

        Group {
            if let downloaded = downloadedMedia, let descriptor = presentation.resourceDescriptor {
                Button {
                    previewRequested = true
                } label: {
                    cardContent
                }
                .buttonStyle(.plain)
                .disabled(previewRequested || model.preview != nil)
                .accessibilityLabel("查看文件，\(displayName)")
                .accessibilityValue(byteCountLabel)
                .accessibilityIdentifier(identifier + ".open")
                .task(id: previewRequested) {
                    guard previewRequested else { return }
                    defer { previewRequested = false }
                    if await model.openFilePreview(downloaded: downloaded, presentation: presentation,
                                                   descriptor: descriptor) {
                        store.mediaFileUnavailable(downloaded)
                    } else if model.preview != nil {
                        presentedSheet = .preview
                    }
                }
            } else if case .downloading = mediaNode.downloadState {
                cardContent
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("正在下载文件，\(displayName)")
                    .accessibilityIdentifier(identifier)
            } else {
                Button {
                    Task {
                        await store.downloadMedia(media, from: message)
                        if case .downloaded = mediaNode.downloadState {
                            previewRequested = true
                        }
                    }
                } label: {
                    cardContent
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mediaNode.downloadState == .failed ? "重新下载文件，\(displayName)" : "\(downloadTitle)，\(displayName)")
                .accessibilityHint("优先使用本机文件，需要时下载，\(byteCountLabel)")
                .accessibilityIdentifier(identifier)
            }
        }
    }

    @ViewBuilder
    private func fileCardTrailingIndicator(state: ConversationMediaDownloadState, accent: Color) -> some View {
        let iconColor: Color = usesNativeCardForeground ? accent : (message.isOutgoing ? .white : accent)
        let circleFill: Color = usesNativeCardForeground
            ? accent.opacity(0.12)
            : Color.white.opacity(message.isOutgoing ? 0.18 : 0.1)
        ZStack {
            Circle()
                .fill(state == .failed ? Color.red.opacity(usesNativeCardForeground ? 0.12 : 0.25) : circleFill)
                .frame(width: 30, height: 30)
            switch state {
            case .notDownloaded:
                Image(systemName: "arrow.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconColor)
            case .downloading:
                ProgressView()
                    .controlSize(.small)
                    .tint(iconColor)
            case .downloaded:
                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(iconColor)
            case .failed:
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(usesNativeCardForeground ? Color.red : .white)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func downloadedContent(_ downloaded: DownloadedConversationMedia) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if presentation.kind == .image || presentation.kind == .animatedImage {
                LocalMediaImagePreview(
                    downloaded: downloaded,
                    accessibilityLabel: kindLabel,
                    accessibilityValue: byteCountLabel,
                    accessibilityIdentifier: identifier + ".preview",
                    cornerRadius: isStandaloneSurface ? 14 : 10,
                    onUnavailable: { store.mediaFileUnavailable(downloaded) }
                )
            }
            if presentation.kind == .audio {
                Button(playbackTitle, systemImage: playbackSymbol) {
                    presentedSheet = .player
                }
                .font(.caption)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityHint("播放已下载到此设备的\(kindLabel)")
                .accessibilityIdentifier(identifier + ".play")
            }
            if let failure = model.fileActionFailure {
                Text(failure).font(.caption).foregroundStyle(secondaryContentColor)
                    .accessibilityIdentifier(identifier + ".feedback")
            }
        }
    }

    private var imageDimensions: LocalResourceImageDimensions? {
        guard let width = presentation.resourceDescriptor?.pixelWidth,
              let height = presentation.resourceDescriptor?.pixelHeight else {
            return store.previewDimensions(for: media.mediaID)
        }
        return try? .init(width: width, height: height)
    }

    /// Preserve the original file for animated images and oversized originals.
    /// Quick Look owns decoding these formats instead of flattening frame zero.
    private var usesNativeOriginalViewer: Bool {
        guard let descriptor = presentation.resourceDescriptor else { return false }
        let largest = max(descriptor.pixelWidth ?? 0, descriptor.pixelHeight ?? 0)
        return presentation.kind == .animatedImage || largest > 4096 ||
            descriptor.byteCount > 12 * 1024 * 1024
    }

    private var cachedNativeOriginal: (@MainActor () async -> ResourcePresentation?)? {
        guard usesNativeOriginalViewer, let descriptor = presentation.resourceDescriptor else { return nil }
        return {
            guard let file = await store.cachedLocalFile(media, from: message), !Task.isCancelled else { return nil }
            do {
                let lease = try await LocalMediaShareSheet.prepareLease(file.borrowFile(), kind: presentation.kind,
                    contentType: presentation.contentType, displayName: descriptor.displayName)
                guard !Task.isCancelled else { await lease.release(); return nil }
                return ResourcePresentation(purpose: .preview, descriptor: descriptor, lease: lease)
            } catch { return nil }
        }
    }

    private var nativeOriginal: (@MainActor () async -> ResourcePresentation?)? {
        guard usesNativeOriginalViewer, let descriptor = presentation.resourceDescriptor else { return nil }
        return {
            await store.downloadMedia(media, from: message)
            guard !Task.isCancelled, case .downloaded(let file) = store.mediaDownloadState(for: media) else { return nil }
            do {
                let lease = try await LocalMediaShareSheet.prepareLease(file.borrowFile(), kind: presentation.kind,
                    contentType: presentation.contentType, displayName: descriptor.displayName)
                guard !Task.isCancelled else { await lease.release(); return nil }
                return ResourcePresentation(purpose: .preview, descriptor: descriptor, lease: lease)
            } catch { return nil }
        }
    }

    private func imageAttachment(mediaNode: MediaStateNode) -> some View {
        let cornerRadius: CGFloat = isStandaloneSurface ? 14 : 10
        let imageShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            ConversationImageLayout(
                dimensions: imageDimensions,
                maxHeight: DuoLayoutMetrics.mediaBubbleMaxHeight(containerHeight: imWindowSize.height)
            ) {
                if case .downloaded(let file) = mediaNode.previewState {
                    LocalMediaImagePreview(downloaded: file, accessibilityLabel: kindLabel,
                        accessibilityValue: byteCountLabel, accessibilityIdentifier: identifier + ".preview",
                        initialImage: mediaNode.initialPreview?.image,
                        maximumPixelSize: ConversationDetailStore.bubbleImageMaxPixelSize,
                        cornerRadius: cornerRadius,
                        loadCachedOriginal: { await store.cachedOriginalImage(media, from: message) },
                        loadCachedNativeOriginal: cachedNativeOriginal,
                        loadExpanded: { await store.expandedImage(media, from: message) },
                        loadOriginal: { await store.originalImage(media, from: message) },
                        loadNativeOriginal: nativeOriginal,
                        onUnavailable: { store.imagePreviewUnavailable(file) })
                        .progressivePixelReveal(
                            progress: completionRevealProgress,
                            densityScale: 1.0,
                            fillMode: .dissolve,
                            colorStyle: .fullSpectrum
                        )
                        .messageZoomSource(media.mediaID)
                } else if mediaNode.previewState == .failed {
                    ConversationImageAvailabilityPlaceholder(availability: .retry,
                        download: { Task { await store.loadImagePreview(media, from: message) } })
                        .accessibilityIdentifier(identifier)
                } else if message.isOutgoing, !message.isWithdrawn,
                          let pixels = store.outgoingPreview(for: media.mediaID) {
                    ZoomableConversationImage(image: pixels, originalSize: byteCountLabel,
                        loadCachedOriginal: { await store.cachedOriginalImage(media, from: message) },
                        loadCachedNativeOriginal: cachedNativeOriginal,
                        loadExpanded: { await store.expandedImage(media, from: message) },
                        loadOriginal: { await store.originalImage(media, from: message) },
                        loadNativeOriginal: nativeOriginal)
                        .progressivePixelReveal(
                            progress: completionRevealProgress,
                            densityScale: 1.0,
                            fillMode: .dissolve,
                            colorStyle: .fullSpectrum
                        )
                        .messageZoomSource(media.mediaID)
                } else {
                    ConversationMediaPlaceholder().accessibilityLabel("正在加载缩略图")
                }
            }
            .overlay(alignment: .bottom) {
                if showsCompletionBar {
                    UploadProgressOverlayBar(progress: completionRevealProgress)
                        .transition(.opacity)
                }
            }
            .background(.secondary.opacity(0.12), in: imageShape)
            .clipShape(imageShape)
            .task(id: media.mediaID) {
                UploadRevealProgressTracker.clear(for: media.mediaID)
                guard completionRevealProgress < 0.999 else { return }
                withAnimation(.easeOut(duration: 0.30)) {
                    completionRevealProgress = 1.0
                }
                try? await Task.sleep(for: .milliseconds(310))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.20)) {
                    showsCompletionBar = false
                }
            }
            if mediaNode.previewState == .failed, mediaNode.transfer == nil,
               ConversationDetailStore.allowsOriginalWithoutPreview(presentation) {
                ZoomableConversationImage(image: nil, originalSize: byteCountLabel,
                    loadOriginal: { await store.originalWithoutPreview(media, from: message) }, loadNativeOriginal: nativeOriginal)
                    .messageZoomSource(media.mediaID)
                    .accessibilityIdentifier(identifier + ".original")
            } else if mediaNode.previewState == .failed, mediaNode.transfer == nil,
                      mediaNode.downloadState == .notDownloaded || mediaNode.downloadState == .failed {
                downloadButton(title: "作为文件下载 · " + byteCountLabel, systemImage: "arrow.down.circle")
            }
            if let failure = model.fileActionFailure {
                Text(failure).font(.caption).foregroundStyle(secondaryContentColor)
                    .accessibilityIdentifier(identifier + ".feedback")
            }
        }
    }

    private func videoAttachment(mediaNode: MediaStateNode) -> some View {
        let downloadedMedia: DownloadedConversationMedia? = {
            if case .downloaded(let downloaded) = mediaNode.downloadState { return downloaded }
            return nil
        }()
        let downloadedPoster: DownloadedConversationMedia? = {
            if case .downloaded(let file) = mediaNode.previewState { return file }
            return nil
        }()
        let outgoingPoster = (message.isOutgoing && !message.isWithdrawn)
            ? store.outgoingPreview(for: media.mediaID)
            : nil
        let durationText = MediaDurationFormatting.formatted(presentation.resourceDescriptor?.durationMilliseconds)

        return VideoAttachmentBubble(
            dimensions: imageDimensions,
            downloadState: mediaNode.downloadState,
            posterFile: downloadedPoster,
            initialPoster: mediaNode.initialPreview?.image ?? outgoingPoster,
            contentType: presentation.contentType,
            durationText: durationText,
            byteCountLabel: byteCountLabel,
            identifier: identifier,
            completionRevealProgress: completionRevealProgress,
            showsCompletionBar: showsCompletionBar,
            onDownload: { Task { await store.downloadMedia(media, from: message) } },
            onPlay: { poster in
                #if os(iOS)
                if #available(iOS 18, *), let zoomRow {
                    zoomRow.present(mediaID: media.mediaID, store: store) { close in
                        player(downloaded: downloadedMedia, poster: poster, onClose: close)
                            .preferredColorScheme(.dark)
                    }
                    return
                }
                #endif
                if downloadedMedia == nil { streamingSheet = true } else { presentedSheet = .player }
            },
            onPosterUnavailable: { file in store.imagePreviewUnavailable(file) }
        )
        .messageZoomSource(media.mediaID)
        .task(id: media.mediaID) {
            UploadRevealProgressTracker.clear(for: media.mediaID)
            guard completionRevealProgress < 0.999 else { return }
            withAnimation(.easeOut(duration: 0.30)) {
                completionRevealProgress = 1.0
            }
            try? await Task.sleep(for: .milliseconds(310))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.20)) {
                showsCompletionBar = false
            }
        }
        .sheet(item: $presentedSheet) { sheet in
            if sheet == .player, let downloaded = downloadedMedia {
                player(downloaded: downloaded)
            }
        }
    }

    private func player(
        downloaded: DownloadedConversationMedia?,
        poster: PlatformImage? = nil,
        onClose: (@MainActor () -> Void)? = nil
    ) -> LocalMediaPlayerSheet {
        var player = LocalMediaPlayerSheet(
            downloaded: downloaded,
            kind: presentation.kind,
            contentType: presentation.contentType,
            accessibilityIdentifier: identifier + ".player",
            onUnavailable: store.mediaFileUnavailable,
            poster: poster,
            onClose: onClose
        )
        if downloaded == nil {
            player.localFile = { [store, media, message] in try await store.localPlaybackFile(media, from: message) }
            player.stream = { [store, media, message] in try await store.openPlayback(media, from: message) }
            player.onDownload = { [store, media, message] in
                Task { await store.downloadMedia(media, from: message) }
            }
        }
        return player
    }

    @ViewBuilder
    private func downloadButton(title: String, systemImage: String) -> some View {
        Button(title, systemImage: systemImage) {
            Task {
                await store.downloadMedia(media, from: message)
                if presentation.kind == .file, case .downloaded = mediaNode.downloadState {
                    previewRequested = true
                }
            }
        }
        .font(.caption)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityHint("优先使用本机\(kindLabel)，需要时下载，\(byteCountLabel)")
        .accessibilityIdentifier(identifier)
    }

    private var contentColor: Color { message.isOutgoing ? .white : .primary }
    private var secondaryContentColor: Color { message.isOutgoing ? .white.opacity(0.85) : .secondary }

    private var kindLabel: String {
        switch presentation.kind {
        case .image: "图片"
        case .animatedImage: "动图"
        case .video: "视频"
        case .audio: "音频"
        case .file: "文件"
        }
    }

    private var downloadTitle: String {
        mediaNode.needsAuthorization ? "联网打开" : "下载\(kindLabel)"
    }

    private var byteCountLabel: String {
        presentation.byteCount > 0
            ? ByteCountFormatter.string(fromByteCount: presentation.byteCount, countStyle: .file)
            : "大小未知"
    }

    private var identifier: String {
        "im.message.media." + message.id + "." + String(index)
    }

    private var playbackTitle: String { presentation.kind == .video ? "播放视频" : "播放音频" }
    private var playbackSymbol: String { presentation.kind == .video ? "play.rectangle" : "play.circle" }
}

/// The platform controller retains its byte owner until UIKit releases the
/// actual preview hierarchy, including any dismissal transition.
#if canImport(UIKit)
struct ResourceQuickLook: UIViewControllerRepresentable {
    let presentation: ResourcePresentation
    func makeCoordinator() -> Coordinator { Coordinator(presentation: presentation) }
    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.owner = context.coordinator
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: Controller, context: Context) {}
    static func dismantleUIViewController(_ controller: Controller, coordinator: Coordinator) {
        controller.dataSource = nil
    }
    final class Controller: QLPreviewController { var owner: Coordinator? }
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        private let presentation: ResourcePresentation
        private let item: Item
        init(presentation: ResourcePresentation) { self.presentation = presentation; item = Item(presentation: presentation) }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { item }
    }
    final class Item: NSObject, QLPreviewItem {
        let previewItemURL: URL?
        let previewItemTitle: String?
        init(presentation: ResourcePresentation) {
            previewItemURL = presentation.lease.fileURL
            previewItemTitle = presentation.descriptor.displayName.value
        }
    }
}
#elseif canImport(QuickLookUI)
struct ResourceQuickLook: NSViewRepresentable {
    let presentation: ResourcePresentation

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        view.previewItem = presentation.lease.fileURL as NSURL
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        let url = presentation.lease.fileURL as NSURL
        if nsView.previewItem as? NSURL != url {
            nsView.previewItem = url
        }
    }

    static func dismantleNSView(_ nsView: QLPreviewView, coordinator: ()) {
        nsView.close()
    }
}
#endif

private struct FileCardStyle {
    let symbol: String
    let accent: Color
    let shortLabel: String

    static func resolve(fileName: String, contentType: String) -> Self {
        let ext = (fileName as NSString).pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mime = contentType.lowercased()
        if ext == "pdf" || mime == "application/pdf" {
            return .init(symbol: "doc.richtext.fill", accent: Color(red: 0.88, green: 0.25, blue: 0.24), shortLabel: "PDF")
        }
        if ["doc", "docx", "rtf", "pages"].contains(ext) || mime.contains("word") {
            return .init(symbol: "doc.text.fill", accent: Color(red: 0.16, green: 0.45, blue: 0.90), shortLabel: ext.isEmpty ? "DOC" : ext.uppercased())
        }
        if ["xls", "xlsx", "csv", "numbers"].contains(ext) || mime.contains("spreadsheet") || mime.contains("excel") {
            return .init(symbol: "tablecells.fill", accent: Color(red: 0.15, green: 0.64, blue: 0.36), shortLabel: ext.isEmpty ? "XLS" : ext.uppercased())
        }
        if ["ppt", "pptx", "key"].contains(ext) || mime.contains("presentation") || mime.contains("powerpoint") {
            return .init(symbol: "chart.bar.doc.horizontal.fill", accent: Color(red: 0.90, green: 0.46, blue: 0.14), shortLabel: ext.isEmpty ? "PPT" : ext.uppercased())
        }
        if ["zip", "rar", "7z", "tar", "gz", "bz2", "xz", "dmg", "pkg"].contains(ext) || mime.contains("zip") || mime.contains("archive") || mime.contains("compressed") {
            return .init(symbol: "doc.zipper", accent: Color(red: 0.56, green: 0.36, blue: 0.86), shortLabel: ext.isEmpty ? "ZIP" : ext.uppercased())
        }
        if ["mp3", "m4a", "wav", "flac", "aac", "ogg"].contains(ext) || mime.hasPrefix("audio/") {
            return .init(symbol: "waveform", accent: Color(red: 0.88, green: 0.27, blue: 0.50), shortLabel: ext.isEmpty ? "AUDIO" : ext.uppercased())
        }
        if ["swift", "json", "xml", "yaml", "yml", "py", "js", "ts", "tsx", "jsx", "kt", "java", "go", "rs", "c", "cpp", "h", "sh", "sql", "html", "css"].contains(ext) {
            return .init(symbol: "chevron.left.forwardslash.chevron.right", accent: Color(red: 0.33, green: 0.38, blue: 0.86), shortLabel: ext.uppercased())
        }
        if ["txt", "md", "markdown", "log"].contains(ext) || mime.hasPrefix("text/") {
            return .init(symbol: "doc.plaintext.fill", accent: Color(red: 0.32, green: 0.54, blue: 0.78), shortLabel: ext.isEmpty ? "TXT" : ext.uppercased())
        }
        let label = ext.count > 0 && ext.count <= 6 ? ext.uppercased() : "文件"
        return .init(symbol: "doc.fill", accent: Color(red: 0.42, green: 0.48, blue: 0.56), shortLabel: label)
    }
}

/// 消息里只展示整个附件的进度，单个分段的字节数不能当作完整下载进度。
private struct MessageDownloadProgress: View {
    let transfer: ManagedResourceTransfer
    var expandsHorizontally: Bool = false

    var body: some View {
        if transfer.waitingReason != nil || transfer.phase != .transferring {
            Text(transfer.statusDescription).font(.caption)
        } else if let total = transfer.totalBytes, total > 0, let completed = completedBytes, completed > 0 {
            ProgressView(value: Double(min(completed, total)), total: Double(total))
                .frame(maxWidth: expandsHorizontally ? .infinity : 160)
                .accessibilityLabel("正在下载")
        } else {
            ProgressView("正在下载").font(.caption).controlSize(.small)
        }
    }

    private var completedBytes: Int64? {
        if let sample = transfer.attemptProgress, sample.partNumber == nil, sample.expectedBytes == transfer.totalBytes {
            return sample.transferredBytes
        }
        return transfer.confirmedBytes
    }
}

enum MediaDurationFormatting {
    static func formatted(_ milliseconds: Int64?) -> String? {
        guard let milliseconds, milliseconds > 0 else { return nil }
        let totalSeconds = max(1, Int((Double(milliseconds) / 1000.0).rounded()))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// 固定宽高比的视频消息气泡：未下载 / 下载中 / 已下载 / 失败统一复用 `ConversationImageLayout`，
/// 优先展示服务端封面（或发送中本地封面缓存），无服务端封面时在下载后自动提取视频首帧兜底。
private struct VideoAttachmentBubble: View {
    let dimensions: LocalResourceImageDimensions?
    let downloadState: ConversationMediaDownloadState
    let posterFile: DownloadedConversationMedia?
    let initialPoster: PlatformImage?
    let contentType: String
    let durationText: String?
    let byteCountLabel: String
    let identifier: String
    let completionRevealProgress: Double
    let showsCompletionBar: Bool
    let onDownload: () -> Void
    let onPlay: (PlatformImage?) -> Void
    let onPosterUnavailable: @MainActor (DownloadedConversationMedia) -> Void

    @Environment(\.imWindowSize) private var imWindowSize
    @Environment(\.mediaThumbnailCache) private var thumbnailCache
    @State private var posterModel: LocalMediaImagePreviewModel?
    @State private var fallbackFrame: PlatformImage?

    private var activePoster: PlatformImage? {
        posterModel?.image ?? initialPoster ?? fallbackFrame
    }

    private var downloadedMedia: DownloadedConversationMedia? {
        if case .downloaded(let downloaded) = downloadState { return downloaded }
        return nil
    }

    private var badgeText: String {
        if let durationText {
            return "\(durationText) · \(byteCountLabel)"
        }
        return byteCountLabel
    }

    var body: some View {
        bubbleActionContainer {
            ConversationImageLayout(
                dimensions: dimensions,
                maxHeight: DuoLayoutMetrics.mediaBubbleMaxHeight(containerHeight: imWindowSize.height)
            ) {
                ZStack {
                    if let poster = activePoster {
                        Image(platformImage: poster)
                            .resizable()
                            .scaledToFill()
                            .progressivePixelReveal(
                                progress: completionRevealProgress,
                                densityScale: 1.0,
                                fillMode: .dissolve,
                                colorStyle: .fullSpectrum
                            )
                    } else {
                        Color.black.opacity(0.78)
                    }

                    centerOverlay
                }
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 4) {
                        Image(systemName: "video.fill")
                            .font(.caption2)
                        Text(badgeText)
                            .font(.caption2.weight(.medium))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(8)
                }
            }
            .overlay(alignment: .bottom) {
                if showsCompletionBar {
                    UploadProgressOverlayBar(progress: completionRevealProgress)
                        .transition(.opacity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .task(id: posterFile) {
            guard let posterFile else { return }
            let activeModel = posterModel ?? {
                let created = LocalMediaImagePreviewModel(
                    initialImage: initialPoster,
                    downloaded: posterFile,
                    maximumPixelSize: ConversationDetailStore.bubbleImageMaxPixelSize
                )
                posterModel = created
                return created
            }()
            if await activeModel.load(posterFile, cache: thumbnailCache) == .unavailable {
                onPosterUnavailable(posterFile)
            }
        }
        .task(id: downloadedMedia?.mediaID) {
            guard let downloaded = downloadedMedia, activePoster == nil else { return }
            do {
                let original = try await downloaded.borrowFile()
                let ext = UTType(mimeType: contentType)?.preferredFilenameExtension?.lowercased() ?? "mp4"
                let loaded: SendableImage?
                if let presented = try? await original.forPresentation(fileExtension: ext) {
                    await original.release()
                    loaded = await PhotoLibraryVideo.preview(at: presented.fileURL, maximumPixelSize: 640)
                    await presented.release()
                } else {
                    loaded = await PhotoLibraryVideo.preview(at: original.fileURL, maximumPixelSize: 640)
                    await original.release()
                }
                guard !Task.isCancelled else { return }
                fallbackFrame = loaded?.image
            } catch {
                // Keep dark fallback with play button if thumbnail generation fails.
            }
        }
    }

    @ViewBuilder
    private func bubbleActionContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        switch downloadState {
        case .notDownloaded:
            Button { onPlay(activePoster) } label: { content() }
                .buttonStyle(.plain)
                .accessibilityLabel("播放视频")
                .accessibilityValue(badgeText)
                .accessibilityHint("按需加载，\(byteCountLabel)")
                .accessibilityIdentifier(identifier + ".play")
                .overlay(alignment: .topTrailing) {
                    Button(action: onDownload) {
                        Image(systemName: "arrow.down.circle.fill").font(.title2)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain).accessibilityLabel("下载完整视频")
                    .accessibilityIdentifier(identifier)
                }
        case .downloading:
            content()
                .accessibilityElement(children: .combine)
                .accessibilityLabel("正在下载视频")
                .accessibilityValue(badgeText)
                .accessibilityIdentifier(identifier)
        case .failed:
            Button(action: onDownload) { content() }
                .buttonStyle(.plain)
                .accessibilityLabel("重新下载视频")
                .accessibilityValue(badgeText)
                .accessibilityHint("优先使用本机视频，需要时下载，\(byteCountLabel)")
                .accessibilityIdentifier(identifier)
        case .downloaded:
            Button { onPlay(activePoster) } label: { content() }
                .buttonStyle(.plain)
                .accessibilityLabel("播放视频")
                .accessibilityValue(badgeText)
                .accessibilityHint("播放已下载到此设备的视频")
                .accessibilityIdentifier(identifier + ".play")
        }
    }

    @ViewBuilder
    private var centerOverlay: some View {
        switch downloadState {
        case .notDownloaded:
            Image(systemName: "play.circle.fill")
                .font(.system(size: 44))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.55))
                .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
        case .downloading:
            ProgressView()
                .controlSize(.regular)
                .tint(.white)
                .padding(14)
                .background(.black.opacity(0.55), in: Circle())
        case .failed:
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 44))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.6))
                .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
        case .downloaded:
            Image(systemName: "play.circle.fill")
                .font(.system(size: 44))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.55))
                .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
        }
    }
}

/// 本地媒体图片预览。
///
/// 即便会话行很小，下载到的图片也可能达到数千万像素。
/// 因此在 MainActor 之外解码并降采样，且只保留有界的缩略图缓存，
