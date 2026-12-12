import Foundation
import IMClientKit
import IMCore
import SwiftUI

struct ZoomableConversationImage: View {
    @State private var zoomPath = NavigationPath()

    let image: PlatformImage?
    var originalSize: String? = nil
    var loadOriginal: (@MainActor () async -> PlatformImage?)? = nil
    @Namespace private var transition
    @State private var selection: Selection?

    private struct Selection: Identifiable {
        let id = UUID()
        let image: PlatformImage?
    }

    var body: some View {
        Button { selection = Selection(image: image) } label: {
            if let image {
                Image(platformImage: image).resizable().scaledToFit()
            } else {
                Label("查看原图（\(originalSize ?? "大小未知")）", systemImage: "arrow.down.circle")
                    .font(.caption)
                    .frame(minHeight: 44)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(image == nil ? "查看原图，\(originalSize ?? "大小未知")" : "查看大图")
        .accessibilityIdentifier("im.message.image.open")
        .imageTransition(transition, source: true)
        #if os(iOS)
        .fullScreenCover(item: $selection) { selected in
            NavigationStack(path: $zoomPath) {
                ConversationOriginalImageView(
                    preview: selected.image,
                    loadOriginal: loadOriginal,
                    onClose: { selection = nil }
                )
                    .ignoresSafeArea()
                    .background(.black)
                    .navigationTitle("图片")
                    .platformInlineNavigationTitle()
                    .duoDisableVerticalBar()
                    .toolbarColorScheme(.dark, for: .navigationBar)
                    .toolbarBackground(.hidden, for: .navigationBar)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("关闭", systemImage: "xmark") { selection = nil }
                                .accessibilityIdentifier("im.message.image.close")
                        }
                    }
            }
            .imageTransition(transition, source: false)
        }
        #else
        .sheet(item: $selection) { selected in
            NavigationStack(path: $zoomPath) {
                ConversationOriginalImageView(
                    preview: selected.image,
                    loadOriginal: loadOriginal,
                    onClose: { selection = nil }
                )
                    .background(.black)
                    .navigationTitle("图片")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("关闭", systemImage: "xmark") { selection = nil }
                                .accessibilityIdentifier("im.message.image.close")
                        }
                    }
            }
            .frame(minWidth: 640, minHeight: 480)
        }
        #endif
    }
}

/// Open immediately with the thumbnail. Original transfer belongs to this
/// presentation's task and never changes the chat row's dimensions or pixels.
private struct ConversationOriginalImageView: View {
    let preview: PlatformImage?
    let loadOriginal: (@MainActor () async -> PlatformImage?)?
    let onClose: () -> Void
    @State private var original: PlatformImage?
    @State private var failed = false
    @State private var retry = 0
    #if os(macOS)
    private let retryAlignment = Alignment.top // 底部留给缩放和导出工具栏。
    #else
    private let retryAlignment = Alignment.bottom
    #endif

    var body: some View {
        DuoTabletopMediaContainer {
            if let image = original ?? preview {
                ConversationImageZoomView(image: image)
                    .overlay(alignment: retryAlignment) {
                        if failed { Button("重试加载原图") { retry += 1 }.padding().tint(.white) }
                    }
            } else if failed {
                Button("重试加载原图") { retry += 1 }.padding().tint(.white)
            } else {
                ProgressView("正在加载原图").tint(.white).foregroundStyle(.white)
            }
        } secondary: {
            VStack(spacing: 14) {
                Text(original != nil ? "已加载原图" : (failed ? "原图加载失败" : "正在预览图片"))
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
                guard let loadOriginal else { return }
                failed = false
                let value = await loadOriginal()
                guard !Task.isCancelled else { return }
                original = value; failed = value == nil
            }
    }
}

private extension View {
    @ViewBuilder func imageTransition(_ namespace: Namespace.ID, source: Bool) -> some View {
        #if os(iOS)
        if #available(iOS 18, *) {
            if source { matchedTransitionSource(id: "image", in: namespace) }
            else { navigationTransition(.zoom(sourceID: "image", in: namespace)) }
        } else { self }
        #else
        self
        #endif
    }
}
