import Foundation
import IMClientKit
import IMCore
import SwiftUI

struct ZoomableConversationImage: View {
    @Environment(ConversationDetailStore.self) private var conversation: ConversationDetailStore?
    #if os(iOS)
    @Environment(\.messageZoomMediaID) private var mediaID
    @Environment(\.messageZoomRow) private var zoomRow
    #endif

    let image: PlatformImage?
    var originalSize: String? = nil
    var loadCachedOriginal: (@MainActor () async -> PlatformImage?)? = nil
    var loadCachedNativeOriginal: (@MainActor () async -> ResourcePresentation?)? = nil
    var loadExpanded: (@MainActor () async -> PlatformImage?)? = nil
    var loadOriginal: (@MainActor () async -> PlatformImage?)? = nil
    var loadNativeOriginal: (@MainActor () async -> ResourcePresentation?)? = nil
    @State private var selection: Selection?

    private struct Selection: Identifiable {
        let id = UUID()
        let image: PlatformImage?
    }

    private func open() {
        #if os(iOS)
        if #available(iOS 18, *), let zoomRow, let mediaID {
            zoomRow.present(mediaID: mediaID, store: conversation) { close in
                viewer(preview: image, close: close)
            }
            return
        }
        #endif
        selection = Selection(image: image)
    }

    var body: some View {
        Button(action: open) {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            } else {
                Label("查看原图（\(originalSize ?? "大小未知")）", systemImage: "arrow.down.circle")
                    .font(.caption)
                    .frame(minHeight: 44)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(image == nil ? "查看原图，\(originalSize ?? "大小未知")" : "查看大图")
        .accessibilityIdentifier("im.message.image.open")
        #if os(iOS)
        .fullScreenCover(item: $selection) { selected in
            fallbackViewer(selected)
        }
        #else
        .sheet(item: $selection) { selected in
            fallbackViewer(selected)
                .frame(minWidth: 640, minHeight: 480)
        }
        #endif
    }

    private func fallbackViewer(_ selected: Selection) -> some View {
        viewer(preview: selected.image) { selection = nil }
            .onAppear { conversation?.setMediaPresented(true, id: selected.id) }
            .onDisappear { conversation?.setMediaPresented(false, id: selected.id) }
    }

    private func viewer(preview: PlatformImage?, close: @escaping @MainActor () -> Void) -> some View {
        NavigationStack {
            ConversationOriginalImageView(
                preview: preview,
                originalSize: originalSize,
                loadCachedOriginal: loadCachedOriginal,
                loadCachedNativeOriginal: loadCachedNativeOriginal,
                loadExpanded: loadExpanded,
                loadOriginal: loadOriginal,
                loadNativeOriginal: loadNativeOriginal,
                onClose: close
            )
            .background(.black)
            .navigationTitle("图片")
            #if os(iOS)
            .ignoresSafeArea()
            .platformInlineNavigationTitle()
            .duoDisableVerticalBar()
            .toolbarColorScheme(.dark, for: .navigationBar)
            .background(TransparentNavigationBarConfigurator().allowsHitTesting(false))
            #endif
            .modifier(TransparentViewerToolbarBackground())
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭", systemImage: "xmark", action: close)
                        .accessibilityIdentifier("im.message.image.close")
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct TransparentViewerToolbarBackground: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        Group {
            if #available(iOS 26.0, *) {
                content
                    .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                    .scrollEdgeEffectHidden(true, for: .all)
            } else if #available(iOS 18.0, *) {
                content
                    .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            } else {
                content
                    .toolbarBackground(.hidden, for: .navigationBar)
            }
        }
        #elseif os(macOS)
        Group {
            if #available(macOS 26.0, *) {
                content
                    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                    .scrollEdgeEffectHidden(true, for: .all)
            } else if #available(macOS 15.0, *) {
                content
                    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            } else {
                content
                    .toolbarBackground(.hidden, for: .windowToolbar)
            }
        }
        #else
        content
        #endif
    }
}

#if os(iOS)
import UIKit

/// 确保全屏图片查看器所在的 `UINavigationBar` 始终使用完全透明背景，
/// 避免滚动视图触发默认半透明底色或底部分隔线，同时完整保留原生工具栏按钮样式。
private struct TransparentNavigationBarConfigurator: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.applyTransparentNavigationBar()
    }

    final class Controller: UIViewController {
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyTransparentNavigationBar()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyTransparentNavigationBar()
        }

        func applyTransparentNavigationBar() {
            guard let navBar = navigationController?.navigationBar else { return }
            let appearance = UINavigationBarAppearance()
            appearance.configureWithTransparentBackground()
            appearance.backgroundColor = .clear
            appearance.backgroundEffect = nil
            appearance.shadowColor = .clear
            appearance.titleTextAttributes = [.foregroundColor: UIColor.white]
            navBar.standardAppearance = appearance
            navBar.scrollEdgeAppearance = appearance
            navBar.compactAppearance = appearance
            navBar.compactScrollEdgeAppearance = appearance
            navBar.isTranslucent = true
            navBar.setBackgroundImage(UIImage(), for: .default)
            navBar.shadowImage = UIImage()
        }
    }
}
#endif

/// Open immediately with the thumbnail. Original transfer belongs to this
/// presentation's task and never changes the chat row's dimensions or pixels.
private struct ConversationOriginalImageView: View {
    let preview: PlatformImage?
    let originalSize: String?
    let loadCachedOriginal: (@MainActor () async -> PlatformImage?)?
    let loadCachedNativeOriginal: (@MainActor () async -> ResourcePresentation?)?
    let loadExpanded: (@MainActor () async -> PlatformImage?)?
    let loadOriginal: (@MainActor () async -> PlatformImage?)?
    let loadNativeOriginal: (@MainActor () async -> ResourcePresentation?)?
    let onClose: () -> Void
    @State private var nativeOriginal: ResourcePresentation?
    @State private var expanded: PlatformImage?
    @State private var original: PlatformImage?
    @State private var failed = false
    @State private var loading = false
    @State private var retry = 0
    @State private var didCheckLocalOriginal = false
    #if os(macOS)
    private let retryAlignment = Alignment.top // 底部留给缩放和导出工具栏。
    #else
    private let retryAlignment = Alignment.bottom
    #endif

    var body: some View {
        DuoTabletopMediaContainer {
            if let nativeOriginal {
                ResourceQuickLook(presentation: nativeOriginal)
                    .accessibilityIdentifier("im.message.image.native-original")
            } else if let image = original ?? expanded ?? preview {
                ConversationImageZoomView(image: image)
                    .overlay(alignment: retryAlignment) {
                        if loadOriginal != nil && original == nil && didCheckLocalOriginal {
                            if loading {
                                ProgressView("正在读取原图").padding().foregroundStyle(.white).tint(.white)
                            } else {
                                Button(failed ? "重试原图" : "查看原图 · \(originalSize ?? "大小未知")",
                                       systemImage: failed ? "arrow.clockwise" : "arrow.down.circle") { retry += 1 }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.black.opacity(0.7))
                                    .accessibilityIdentifier("im.message.image.original")
                                    .padding(.bottom, 48)
                            }
                        }
                    }
            } else if failed {
                Button("重试加载原图") { retry += 1 }.padding().tint(.white)
            } else {
                ProgressView("正在加载原图").tint(.white).foregroundStyle(.white)
            }
        } secondary: {
            VStack(spacing: 14) {
                Text(original != nil || nativeOriginal != nil ? "已加载原图" : (failed ? "原图加载失败" : "正在预览图片"))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.75))
                HStack(spacing: 16) {
                    if failed {
                        Button("重试原图") { retry += 1 }
                            .buttonStyle(.borderedProminent)
                    }
                    Button("关闭预览", action: onClose)
                        .buttonStyle(.bordered)
                        .tint(.white)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.92))
        }
            .task(id: retry) {
                if preview != nil, retry == 0 {
                    // 优先纯本地检查：若用户曾点过「查看原图」且本地资源未被清理，直接自动展示原图。
                    if let loadCachedNativeOriginal, let cached = await loadCachedNativeOriginal() {
                        guard !Task.isCancelled else { await cached.lease.release(); return }
                        nativeOriginal = cached
                        didCheckLocalOriginal = true
                        return
                    }
                    if let loadCachedOriginal, let cached = await loadCachedOriginal() {
                        guard !Task.isCancelled else { return }
                        original = cached
                        didCheckLocalOriginal = true
                        return
                    }
                    didCheckLocalOriginal = true
                    guard let image = await loadExpanded?(), !Task.isCancelled else { return }
                    expanded = image
                    return
                }
                // A nil preview means the explicit original action was tapped in the row.
                didCheckLocalOriginal = true
                guard let loadOriginal else { return }
                loading = true
                defer { loading = false }
                failed = false
                if let loadNativeOriginal {
                    let presentation = await loadNativeOriginal()
                    guard !Task.isCancelled else {
                        if let lease = presentation?.lease { await lease.release() }
                        return
                    }
                    nativeOriginal = presentation
                    failed = presentation == nil
                    return
                }
                let value = await loadOriginal()
                guard !Task.isCancelled else { return }
                original = value; failed = value == nil
            }
            .onDisappear {
                if let lease = nativeOriginal?.lease {
                    nativeOriginal = nil
                    Task { await lease.release() }
                }
            }
    }
}
