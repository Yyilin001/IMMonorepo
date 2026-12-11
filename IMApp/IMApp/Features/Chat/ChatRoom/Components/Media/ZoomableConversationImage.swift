import Foundation
import IMClientKit
import IMCore
import SwiftUI

struct ZoomableConversationImage: View {
    @State private var zoomPath = NavigationPath()

    let image: PlatformImage
    var loadOriginal: (@MainActor () async -> PlatformImage?)? = nil
    @Namespace private var transition
    @State private var selection: Selection?

    private struct Selection: Identifiable {
        let id = UUID()
        let image: PlatformImage
    }

    var body: some View {
        Button { selection = Selection(image: image) } label: {
            Image(platformImage: image).resizable().scaledToFit()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看大图")
        .accessibilityIdentifier("im.message.image.open")
        .imageTransition(transition, source: true)
        #if os(iOS)
        .fullScreenCover(item: $selection) { selected in
            NavigationStack(path: $zoomPath) {
                ConversationOriginalImageView(preview: selected.image, loadOriginal: loadOriginal)
                    .ignoresSafeArea()
                    .background(.black)
                    .navigationTitle("图片")
                    .platformInlineNavigationTitle()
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
                ConversationOriginalImageView(preview: selected.image, loadOriginal: loadOriginal)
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
    let preview: PlatformImage
    let loadOriginal: (@MainActor () async -> PlatformImage?)?
    @State private var original: PlatformImage?
    @State private var failed = false
    @State private var retry = 0
    var body: some View {
        ConversationImageZoomView(image: original ?? preview)
            .overlay(alignment: .bottom) {
                if failed { Button("重试加载原图") { retry += 1 }.padding().tint(.white) }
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
