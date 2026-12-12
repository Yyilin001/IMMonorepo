import IMClientKit
import IMCore
import SwiftUI
#if canImport(UIKit)
import UIKit

struct ConversationImageZoomView: UIViewRepresentable {
    let image: UIImage
    @Environment(\.messageZoomInteraction) private var interaction

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ImageScrollView {
        let view = ImageScrollView()
        interaction?.imageScroll = view
        view.delegate = context.coordinator
        view.imageView.image = image
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
        return view
    }

    func updateUIView(_ view: ImageScrollView, context: Context) {
        guard view.imageView.image !== image else { return }
        view.replaceImage(image)
    }

    static func dismantleUIView(_ view: ImageScrollView, coordinator: Coordinator) {
        view.delegate = nil
        for gesture in view.gestureRecognizers ?? [] where gesture is UITapGestureRecognizer {
            view.removeGestureRecognizer(gesture)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? ImageScrollView)?.imageView
        }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? ImageScrollView)?.centerImage()
        }
        @objc func doubleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? ImageScrollView else { return }
            if view.zoomScale > view.minimumZoomScale + 0.01 {
                view.setZoomScale(view.minimumZoomScale, animated: true)
            } else {
                let scale = min(view.maximumZoomScale, 2.5)
                let point = gesture.location(in: view.imageView)
                let size = CGSize(width: view.bounds.width / scale, height: view.bounds.height / scale)
                view.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                     width: size.width, height: size.height), animated: true)
            }
        }
    }

    final class ImageScrollView: UIScrollView {
        let imageView = UIImageView()
        private var fittedBounds: CGSize = .zero

        init() {
            super.init(frame: .zero)
            backgroundColor = .black
            minimumZoomScale = 1
            maximumZoomScale = 5
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            if #available(iOS 26.0, *) {
                topEdgeEffect.isHidden = true
                bottomEdgeEffect.isHidden = true
                leftEdgeEffect.isHidden = true
                rightEdgeEffect.isHidden = true
            }
            imageView.contentMode = .scaleAspectFit
            imageView.isAccessibilityElement = true
            imageView.accessibilityLabel = "图片"
            addSubview(imageView)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != fittedBounds else { return }
            resetImageLayout()
        }

        func replaceImage(_ image: UIImage) {
            let scale = zoomScale
            let x = (contentOffset.x + bounds.width / 2) / max(1, contentSize.width)
            let y = (contentOffset.y + bounds.height / 2) / max(1, contentSize.height)
            imageView.image = image
            resetImageLayout()
            guard scale > minimumZoomScale else { return }
            setZoomScale(scale, animated: false)
            centerImage()
            let offsetX = min(contentSize.width - bounds.width + contentInset.right,
                              max(-contentInset.left, x * contentSize.width - bounds.width / 2))
            let offsetY = min(contentSize.height - bounds.height + contentInset.bottom,
                              max(-contentInset.top, y * contentSize.height - bounds.height / 2))
            setContentOffset(CGPoint(x: offsetX, y: offsetY), animated: false)
        }

        func resetImageLayout() {
            guard bounds.width > 0, bounds.height > 0, let image = imageView.image,
                  image.size.width > 0, image.size.height > 0 else { return }
            fittedBounds = bounds.size
            setZoomScale(1, animated: false)
            let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
            imageView.frame = CGRect(origin: .zero, size: CGSize(width: image.size.width * scale, height: image.size.height * scale))
            contentSize = imageView.bounds.size
            centerImage()
        }

        func centerImage() {
            contentInset = UIEdgeInsets(top: max(0, (bounds.height - contentSize.height) / 2), left: max(0, (bounds.width - contentSize.width) / 2),
                                       bottom: max(0, (bounds.height - contentSize.height) / 2), right: max(0, (bounds.width - contentSize.width) / 2))
        }
    }
}
#else
import AppKit
import UniformTypeIdentifiers

struct ConversationImageZoomView: View {
    let image: PlatformImage
    @State private var baseScale: CGFloat = 1
    @State private var gestureScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var dragOffset: CGSize = .zero
    @State private var feedback: String?

    private var effectiveScale: CGFloat {
        min(5.0, max(1.0, baseScale * gestureScale))
    }

    var body: some View {
        ZStack {
            Color.black
            Image(platformImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(effectiveScale)
                .offset(
                    x: offset.width + dragOffset.width,
                    y: offset.height + dragOffset.height
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            gestureScale = value.magnification
                        }
                        .onEnded { value in
                            baseScale = min(5.0, max(1.0, baseScale * value.magnification))
                            gestureScale = 1
                            if baseScale <= 1.01 {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    baseScale = 1
                                    offset = .zero
                                }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            guard effectiveScale > 1.02 else { return }
                            dragOffset = value.translation
                        }
                        .onEnded { value in
                            guard effectiveScale > 1.02 else {
                                dragOffset = .zero
                                return
                            }
                            offset.width += value.translation.width
                            offset.height += value.translation.height
                            dragOffset = .zero
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        if baseScale > 1.05 {
                            baseScale = 1
                            offset = .zero
                        } else {
                            baseScale = 2.5
                        }
                    }
                }
                .contextMenu {
                    Button("拷贝图片", systemImage: "doc.on.doc") { copyImage() }
                    Button("另存当前预览…", systemImage: "square.and.arrow.down") { savePreview() }
                    Divider()
                    Button("适应窗口", systemImage: "arrow.up.left.and.arrow.down.right") { resetZoom() }
                }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let feedback {
                    Text(feedback)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.75), in: Capsule())
                        .transition(.opacity)
                }
                HStack(spacing: 4) {
                    zoomToolButton("minus.magnifyingglass", help: "缩小 (⌘-)") {
                        adjustZoom(by: 1 / 1.35)
                    }
                    .keyboardShortcut("-", modifiers: .command)

                    Text("\(Int((effectiveScale * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(minWidth: 46)

                    zoomToolButton("plus.magnifyingglass", help: "放大 (⌘+)") {
                        adjustZoom(by: 1.35)
                    }
                    .keyboardShortcut("=", modifiers: .command)

                    Divider()
                        .frame(height: 14)
                        .overlay(.white.opacity(0.25))
                        .padding(.horizontal, 4)

                    zoomToolButton("1.magnifyingglass", help: "适应窗口 (⌘0)") {
                        resetZoom()
                    }
                    .keyboardShortcut("0", modifiers: .command)

                    zoomToolButton("doc.on.doc", help: "拷贝图片") {
                        copyImage()
                    }

                    zoomToolButton("square.and.arrow.down", help: "另存当前预览…") {
                        savePreview()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .environment(\.colorScheme, .dark)
            }
            .padding(.bottom, 16)
        }
    }

    private func zoomToolButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white)
        }
        .buttonStyle(PlatformIconButtonStyle(size: 30))
        .help(help)
    }

    private func adjustZoom(by factor: CGFloat) {
        withAnimation(.easeInOut(duration: 0.18)) {
            baseScale = min(5.0, max(1.0, baseScale * factor))
            if baseScale <= 1.01 {
                baseScale = 1
                offset = .zero
            }
        }
    }

    private func resetZoom() {
        withAnimation(.easeInOut(duration: 0.2)) {
            baseScale = 1
            gestureScale = 1
            offset = .zero
            dragOffset = .zero
        }
    }

    private func copyImage() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        showFeedback("已拷贝图片")
    }

    private func savePreview() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.directoryURL = .downloadsDirectory
        panel.nameFieldStringValue = "IM-\(Int(Date().timeIntervalSince1970)).png"
        Task { @MainActor in
            guard await panel.beginSheetModal(for: window) == .OK, let target = panel.url else { return }
            guard let data = image.pngDataCompat() else {
                showFeedback("无法导出图片")
                return
            }
            do {
                try data.write(to: target, options: .atomic)
                showFeedback("已保存为“\(target.lastPathComponent)”")
            } catch {
                showFeedback("保存失败")
            }
        }
    }

    private func showFeedback(_ text: String) {
        withAnimation { feedback = text }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            if feedback == text {
                withAnimation { feedback = nil }
            }
        }
    }
}
#endif
