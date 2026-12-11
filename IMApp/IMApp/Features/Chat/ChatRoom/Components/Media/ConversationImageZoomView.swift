import IMClientKit
import IMCore
import SwiftUI
#if canImport(UIKit)
import UIKit

struct ConversationImageZoomView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ImageScrollView {
        let view = ImageScrollView()
        view.delegate = context.coordinator
        view.imageView.image = image
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
        return view
    }

    func updateUIView(_ view: ImageScrollView, context: Context) {
        guard view.imageView.image !== image else { return }
        view.imageView.image = image
        view.resetImageLayout()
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
struct ConversationImageZoomView: View {
    let image: PlatformImage
    @State private var scale: CGFloat = 1

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            Image(platformImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTapGesture(count: 2) {
                    withAnimation { scale = scale > 1.05 ? 1 : 2.5 }
                }
        }
        .background(.black)
    }
}
#endif
