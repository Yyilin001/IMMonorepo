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
            index: index
        )
    }
}

private struct ConversationMediaAttachmentRowContent: View {
    private enum PresentedSheet: Identifiable {
        case player
        case preview
        var id: String { switch self { case .player: "player"; case .preview: "preview" } }
    }

    @State private var quickLookPath = NavigationPath()

    @Bindable var store: ConversationDetailStore
    let mediaNode: MediaStateNode
    let message: ConversationMessageItem
    let media: MediaReference
    let presentation: MediaPresentation
    let index: Int
    @State private var presentedSheet: PresentedSheet?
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
        index: Int
    ) {
        self.store = store
        self.mediaNode = mediaNode
        self.message = message
        self.media = media
        self.presentation = presentation
        self.index = index
        let pendingProgress = message.isOutgoing ? UploadRevealProgressTracker.peek(for: media.mediaID) : nil
        _completionRevealProgress = State(initialValue: pendingProgress ?? 1.0)
        _showsCompletionBar = State(initialValue: pendingProgress != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
        if presentation.kind == .file, let descriptor = presentation.resourceDescriptor {
            Label(descriptor.displayName.value, systemImage: "doc")
                .font(.subheadline).lineLimit(2)
                .accessibilityIdentifier(identifier + ".name")
            Text(byteCountLabel).font(.caption).foregroundStyle(secondaryContentColor)
        }
        if presentation.kind == .image || presentation.kind == .animatedImage {
            imageAttachment(mediaNode: mediaNode)
        } else {
        switch mediaNode.downloadState {
        case .notDownloaded:
            downloadButton(title: downloadTitle, systemImage: "arrow.down.circle")
        case .downloading:
            Label("正在下载\(kindLabel)", systemImage: "arrow.down.circle")
                .font(.caption)
                .foregroundStyle(secondaryContentColor)
                .accessibilityLabel("正在下载\(kindLabel)")
                .accessibilityIdentifier(identifier)
        case .downloaded(let downloaded):
            downloadedContent(downloaded)
        case .failed:
            downloadButton(title: "重新下载\(kindLabel)", systemImage: "arrow.clockwise")
        }
        }
        }
        .foregroundStyle(contentColor)
        .tint(contentColor)
        .task(id: [message.id, String(message.revision), media.mediaID.rawValue].joined(separator: ":")) {
            if presentation.kind == .image || presentation.kind == .animatedImage {
                await store.loadImagePreview(media, from: message)
            } else { await store.restoreCachedMedia(media, from: message) }
        }
        .onDisappear { previewRequested = false; Task { await model.dismissPreview() } }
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
                    onUnavailable: { store.mediaFileUnavailable(downloaded) }
                )
            }
            if presentation.kind == .video || presentation.kind == .audio {
                Button(playbackTitle, systemImage: playbackSymbol) {
                    presentedSheet = .player
                }
                .font(.caption)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityHint("播放已下载到此设备的\(kindLabel)")
                .accessibilityIdentifier(identifier + ".play")

            }
            if presentation.kind == .file, let descriptor = presentation.resourceDescriptor {
                Button("查看文件", systemImage: "doc.text.magnifyingglass") { previewRequested = true }
                    .font(.caption).frame(minWidth: 44, minHeight: 44)
                    .disabled(previewRequested || model.preview != nil)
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
            }
            if let failure = model.fileActionFailure {
                Text(failure).font(.caption).foregroundStyle(secondaryContentColor)
                    .accessibilityIdentifier(identifier + ".feedback")
            }
        }
        .sheet(item: $presentedSheet) { sheet in
            switch sheet {
            case .player:
                LocalMediaPlayerSheet(
                    downloaded: downloaded,
                    kind: presentation.kind,
                    accessibilityIdentifier: identifier + ".player",
                    onUnavailable: { store.mediaFileUnavailable(downloaded) }
                )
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
        .onDisappear { previewRequested = false; Task { await model.dismissPreview() } }
    }

    private var imageDimensions: LocalResourceImageDimensions? {
        guard let width = presentation.resourceDescriptor?.pixelWidth,
              let height = presentation.resourceDescriptor?.pixelHeight else { return nil }
        return try? .init(width: width, height: height)
    }

    private func imageAttachment(mediaNode: MediaStateNode) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ConversationImageLayout(dimensions: imageDimensions) {
                if case .downloaded(let file) = mediaNode.previewState {
                    LocalMediaImagePreview(downloaded: file, accessibilityLabel: kindLabel,
                        accessibilityValue: byteCountLabel, accessibilityIdentifier: identifier + ".preview",
                        initialImage: mediaNode.initialPreview?.image,
                        maximumPixelSize: 1280, loadOriginal: { await store.originalImage(media, from: message) },
                        onUnavailable: { store.imagePreviewUnavailable(file) })
                        .progressivePixelReveal(
                            progress: completionRevealProgress,
                            densityScale: 1.0,
                            fillMode: .dissolve,
                            colorStyle: .fullSpectrum
                        )
                } else if mediaNode.previewState == .failed {
                    ConversationImageAvailabilityPlaceholder(availability: .retry,
                        download: { Task { await store.loadImagePreview(media, from: message) } })
                        .accessibilityIdentifier(identifier)
                } else if message.isOutgoing, !message.isWithdrawn,
                          let pixels = store.outgoingPreview(for: media.mediaID) {
                    ZoomableConversationImage(image: pixels, loadOriginal: { await store.originalImage(media, from: message) })
                        .progressivePixelReveal(
                            progress: completionRevealProgress,
                            densityScale: 1.0,
                            fillMode: .dissolve,
                            colorStyle: .fullSpectrum
                        )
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
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .task(id: media.mediaID) {
                guard completionRevealProgress < 0.999 else { return }
                UploadRevealProgressTracker.clear(for: media.mediaID)
                withAnimation(.easeOut(duration: 0.55)) {
                    completionRevealProgress = 1.0
                }
                try? await Task.sleep(for: .milliseconds(560))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    showsCompletionBar = false
                }
            }
            if let failure = model.fileActionFailure {
                Text(failure).font(.caption).foregroundStyle(secondaryContentColor)
                    .accessibilityIdentifier(identifier + ".feedback")
            }
        }
    }

    @ViewBuilder
    private func downloadButton(title: String, systemImage: String) -> some View {
        Button(title, systemImage: systemImage) {
            Task { await store.downloadMedia(media, from: message) }
        }
        .font(.caption)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityHint("重新验证权限后下载\(kindLabel)到此设备，\(byteCountLabel)")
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
        "下载\(kindLabel)"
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

/// 本地媒体图片预览。
///
/// 即便会话行很小，下载到的图片也可能达到数千万像素。
/// 因此在 MainActor 之外解码并降采样，且只保留有界的缩略图缓存，
