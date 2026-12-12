import Foundation
import IMClientKit
import IMCore
import SwiftUI

struct ZoomableConversationImage: View {
    @Environment(ConversationDetailStore.self) private var conversation: ConversationDetailStore?
    @State private var zoomPath = NavigationPath()

    let image: PlatformImage?
    var originalSize: String? = nil
    var loadOriginal: (@MainActor () async -> PlatformImage?)? = nil
    var loadNativeOriginal: (@MainActor () async -> ResourcePresentation?)? = nil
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
                    originalSize: originalSize,
                    loadOriginal: loadOriginal,
                    loadNativeOriginal: loadNativeOriginal,
                    onClose: { selection = nil }
                )
                    .ignoresSafeArea()
                    .onAppear { conversation?.setMediaPresented(true, id: selected.id) }
                    .onDisappear { conversation?.setMediaPresented(false, id: selected.id) }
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
                    originalSize: originalSize,
                    loadOriginal: loadOriginal,
                    loadNativeOriginal: loadNativeOriginal,
                    onClose: { selection = nil }
                )
                    .onAppear { conversation?.setMediaPresented(true, id: selected.id) }
                    .onDisappear { conversation?.setMediaPresented(false, id: selected.id) }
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
    let originalSize: String?
    let loadOriginal: (@MainActor () async -> PlatformImage?)?
    let loadNativeOriginal: (@MainActor () async -> ResourcePresentation?)?
    let onClose: () -> Void
    @State private var nativeOriginal: ResourcePresentation?
    @State private var original: PlatformImage?
    @State private var failed = false
    @State private var loading = false
    @State private var retry = 0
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
            } else if let image = original ?? preview {
                ConversationImageZoomView(image: image)
                    .overlay(alignment: retryAlignment) {
                        if loadOriginal != nil && original == nil {
                            if loading {
                                ProgressView("正在读取原件").padding().foregroundStyle(.white).tint(.white)
                            } else {
                                Button(failed ? "重试原件" : "查看原件 · \(originalSize ?? "大小未知")",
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
                // A nil preview means the explicit original action was tapped in the row.
                guard let loadOriginal, preview == nil || retry > 0 else { return }
                loading = true
                defer { loading = false }
                failed = false
                if let loadNativeOriginal {
                    let presentation = await loadNativeOriginal()
                    guard !Task.isCancelled else { return }
                    nativeOriginal = presentation
                    failed = presentation == nil
                    return
                }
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
