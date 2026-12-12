import AVFoundation
import ImageIO
import IMClientKit
import IMCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import UniformTypeIdentifiers

/// Photo decoding and export are bounded and run away from the UI actor.
actor ProfileAvatarImageProcessor {
    enum Failure: Error, Equatable { case unreadable, invalidCrop }
    func image(_ photo: NormalizedPhoto) throws -> SendableImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(photo.data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw Failure.unreadable }
        return .init(image: PlatformImage.from(cgImage: image))
    }
    func camera(_ captured: SendableImage) throws -> NormalizedPhoto {
        #if canImport(UIKit)
        try Task.checkCancellation()
        let source = captured.image
        let size = source.size
        guard size.width > 0, size.height > 0 else { throw Failure.unreadable }
        let ratio = min(1, 2048 / max(size.width, size.height))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true
        let output = UIGraphicsImageRenderer(size: .init(width: size.width * ratio, height: size.height * ratio), format: format).image { context in
            UIColor.white.setFill(); context.fill(.init(x: 0, y: 0, width: size.width * ratio, height: size.height * ratio))
            source.draw(in: .init(x: 0, y: 0, width: size.width * ratio, height: size.height * ratio))
        }
        guard let data = output.jpegData(compressionQuality: 0.9), let cg = output.cgImage else { throw Failure.unreadable }
        return .init(data: data, format: .jpeg, imageDimensions: try .init(width: cg.width, height: cg.height))
        #else
        throw Failure.unreadable
        #endif
    }
    func crop(_ photo: NormalizedPhoto, unitRect: CGRect) throws -> NormalizedPhoto {
        guard [unitRect.minX, unitRect.minY, unitRect.width, unitRect.height].allSatisfy(\.isFinite),
              unitRect.width > 0, unitRect.height > 0 else { throw Failure.invalidCrop }
        let prepared = try image(photo)
        guard let source = prepared.image.cgImageCompat else { throw Failure.unreadable }
        let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let requested = CGRect(x: unitRect.minX * bounds.width, y: unitRect.minY * bounds.height,
                               width: unitRect.width * bounds.width, height: unitRect.height * bounds.height)
            .intersection(bounds).integral
        let side = min(requested.width, requested.height)
        guard side >= 1, let cropped = source.cropping(to: .init(x: requested.minX, y: requested.minY, width: side, height: side)) else { throw Failure.invalidCrop }
        let outputSize = min(1024, Int(side))
        guard let context = CGContext(data: nil, width: outputSize, height: outputSize, bitsPerComponent: 8,
            bytesPerRow: outputSize * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure.unreadable }
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(.init(x: 0, y: 0, width: outputSize, height: outputSize))
        context.interpolationQuality = .high
        context.draw(cropped, in: .init(x: 0, y: 0, width: outputSize, height: outputSize))
        guard let result = context.makeImage() else { throw Failure.unreadable }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw Failure.unreadable }
        CGImageDestinationAddImage(destination, result, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.unreadable }
        try Task.checkCancellation()
        return .init(data: data as Data, format: .jpeg, imageDimensions: try .init(width: outputSize, height: outputSize))
    }
}

private enum ProfileAvatarStep: Hashable {
    case crop
}

struct ProfileAvatarEditor: View {
    let store: PublicIdentitySettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var modal: SourceModal?
    @State private var path: [ProfileAvatarStep] = []
    @State private var photo: NormalizedPhoto?
    @State private var task: Task<Void, Never>?
    @State private var isImporting = false
    @State private var model = ProfileAvatarEditorModel()
    private enum SourceModal: String, Identifiable {
        case library, camera, cameraPermission
        var id: String { rawValue }
    }
    var body: some View {
        NavigationStack(path: $path) {
            PlatformGroupedList {
                Section {
                    ProfileAvatarThumbnail(store: store, size: 144)
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                }.listRowBackground(Color.clear)
                Section {
                    Button { modal = .library } label: {
                        Label("从相册选择", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(PlatformListRowButtonStyle())
                    .accessibilityIdentifier("im.profile.avatar.library")
                    #if canImport(UIKit)
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { requestCamera() } label: {
                            Label("拍照", systemImage: "camera")
                        }
                        .buttonStyle(PlatformListRowButtonStyle())
                        .accessibilityIdentifier("im.profile.avatar.camera")
                    }
                    #endif
                }.disabled(isImporting || !store.canEdit)
                if isImporting { Section { ProgressView("正在读取照片…") } }
                if let feedback = model.feedback { Section { Text(feedback).foregroundStyle(.secondary) } }
            }
            .groupedPageSurface().navigationTitle("更换头像").platformInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(store.isSaving)
                        .accessibilityIdentifier("im.profile.avatar.cancel")
                }
            }
            .navigationDestination(for: ProfileAvatarStep.self) { _ in
                if let photo {
                    ProfileAvatarCropView(photo: photo, processor: model.processor) { cropped in
                        let saved = await store.saveAvatar(cropped)
                        if saved { dismiss() }
                        return saved ? nil : (store.feedback ?? "头像未能保存，请重试。")
                    }
                }
            }
        }
        .interactiveDismissDisabled(store.isSaving)
        .photoLibraryPicker(isPresented: binding(.library), isImporting: $isImporting, maximumSelectionCount: 1) { photo in
            self.photo = photo; path = [.crop]
        }
        #if canImport(UIKit)
        .fullScreenCover(isPresented: binding(.camera)) {
            ProfileAvatarCamera { captured in
                modal = nil
                guard let captured else { return }
                run {
                    if let processed = await model.cameraPhoto(from: captured) {
                        photo = processed; path = [.crop]
                    }
                }
            }.ignoresSafeArea()
        }
        .alert("无法使用相机", isPresented: binding(.cameraPermission)) {
            Button("打开设置") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
            Button("取消", role: .cancel) { }
        } message: { Text("请在系统设置中允许相机访问，以拍摄头像。") }
        #endif
        .onDisappear { task?.cancel() }
    }
    private func binding(_ source: SourceModal) -> Binding<Bool> {
        .init(get: { modal == source }, set: { if $0 { modal = source } else if modal == source { modal = nil } })
    }
    private func run(_ action: @escaping @MainActor () async -> Void) {
        task?.cancel()
        task = Task { isImporting = true; defer { isImporting = false }; await action() }
    }
    private func requestCamera() {
        run {
            let allowed = await model.requestCameraAccess()
            guard !Task.isCancelled else { return }
            modal = allowed ? .camera : .cameraPermission
        }
    }
}

#if canImport(UIKit)
private struct ProfileAvatarCamera: UIViewControllerRepresentable {
    var capture: @MainActor (SendableImage?) -> Void
    func makeCoordinator() -> Coordinator { .init(capture: capture) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera; picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) { context.coordinator.capture = capture }
    static func dismantleUIViewController(_ controller: UIImagePickerController, coordinator: Coordinator) { controller.delegate = nil }
    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        var capture: @MainActor (SendableImage?) -> Void
        init(capture: @escaping @MainActor (SendableImage?) -> Void) { self.capture = capture }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { capture(nil) }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            capture((info[.originalImage] as? UIImage).map { .init(image: $0) })
        }
    }
}
#endif

struct ProfileAvatarCropView: View {
    let photo: NormalizedPhoto
    let processor: ProfileAvatarImageProcessor
    let save: @MainActor (NormalizedPhoto) async -> String?
    @State private var crop = ProfileAvatarCropController()
    @State private var model: ProfileAvatarCropModel?
    @State private var task: Task<Void, Never>?

    init(photo: NormalizedPhoto, processor: ProfileAvatarImageProcessor,
         save: @escaping @MainActor (NormalizedPhoto) async -> String?) {
        self.photo = photo
        self.processor = processor
        self.save = save
    }
    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 24) {
                Text("移动和缩放照片，调整头像显示范围。")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Spacer(minLength: 0)
                if let image = model?.image {
                    ProfileAvatarCropCanvas(image: image.image, controller: crop)
                        .frame(width: side(geometry.size), height: side(geometry.size))
                        .overlay { Circle().stroke(.white.opacity(0.9), lineWidth: 1).allowsHitTesting(false) }
                        .clipped()
                        .accessibilityLabel("头像裁剪区域")
                        .accessibilityHint("拖动调整位置，双指缩放照片")
                        .accessibilityAdjustableAction { crop.zoom($0 == .increment ? 1.2 : 1 / 1.2) }
                        .accessibilityIdentifier("im.profile.avatar.crop.canvas")
                } else { ProgressView("正在读取照片…").frame(maxWidth: .infinity, maxHeight: .infinity) }
                Spacer(minLength: 0)
                if model?.saving == true { ProgressView("正在保存头像…") }
                if let feedback = model?.feedback { Text(feedback).font(.footnote).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity).padding(24)
        }
        .background(.black).preferredColorScheme(.dark)
        .navigationTitle("调整头像").platformInlineNavigationTitle()
        .navigationBarBackButtonHidden(model?.saving == true)
        .toolbar { ToolbarItem(placement: .confirmationAction) {
            Button("使用") {
                guard let activeModel = model else { return }
                task?.cancel()
                task = Task {
                    await activeModel.save(photo, unitRect: crop.unitRect, save: save)
                }
            }.disabled(model?.image == nil || model?.saving == true).accessibilityIdentifier("im.profile.avatar.crop.confirm")
        } }
        .task {
            let activeModel = model ?? {
                let created = ProfileAvatarCropModel(processor: processor)
                model = created
                return created
            }()
            await activeModel.load(photo)
        }
        .onDisappear { task?.cancel() }
    }
    private func side(_ size: CGSize) -> CGFloat { max(120, min(size.width - 48, size.height - 200, 420)) }
}

/// UIKit owns the transient pan/zoom geometry. Export reads it once on explicit
/// confirmation, avoiding SwiftUI writes during UIScrollView layout callbacks.
#if canImport(UIKit)
@MainActor
private final class ProfileAvatarCropController {
    weak var scroll: AvatarCropScrollView?
    var unitRect: CGRect {
        guard let scroll, scroll.zoomScale > 0 else { return .zero }
        let size = scroll.imageView.bounds.size
        return .init(x: scroll.contentOffset.x / scroll.zoomScale / size.width,
                     y: scroll.contentOffset.y / scroll.zoomScale / size.height,
                     width: scroll.bounds.width / scroll.zoomScale / size.width,
                     height: scroll.bounds.height / scroll.zoomScale / size.height)
    }
    func zoom(_ factor: CGFloat) {
        guard let scroll else { return }
        scroll.setZoomScale(min(scroll.maximumZoomScale, max(scroll.minimumZoomScale, scroll.zoomScale * factor)), animated: true)
    }
}

private struct ProfileAvatarCropCanvas: UIViewRepresentable {
    let image: UIImage
    let controller: ProfileAvatarCropController
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> AvatarCropScrollView {
        let view = AvatarCropScrollView(image: image)
        view.delegate = context.coordinator; controller.scroll = view
        return view
    }
    func updateUIView(_ view: AvatarCropScrollView, context: Context) { controller.scroll = view }
    static func dismantleUIView(_ view: AvatarCropScrollView, coordinator: Coordinator) { view.delegate = nil }
    final class Coordinator: NSObject, UIScrollViewDelegate {
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { (scrollView as? AvatarCropScrollView)?.imageView }
    }
}

private final class AvatarCropScrollView: UIScrollView {
    let imageView: UIImageView
    private var previousSize = CGSize.zero
    init(image: UIImage) {
        imageView = UIImageView(image: image)
        super.init(frame: .zero)
        imageView.frame = .init(origin: .zero, size: image.size)
        addSubview(imageView)
        showsVerticalScrollIndicator = false; showsHorizontalScrollIndicator = false
        bounces = false; bouncesZoom = false; contentInsetAdjustmentBehavior = .never
    }
    required init?(coder: NSCoder) { nil }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0, bounds.size != previousSize else { return }
        previousSize = bounds.size
        let size = imageView.bounds.size
        minimumZoomScale = max(bounds.width / size.width, bounds.height / size.height)
        maximumZoomScale = minimumZoomScale * 6
        zoomScale = minimumZoomScale
        contentSize = .init(width: size.width * zoomScale, height: size.height * zoomScale)
        contentOffset = .init(x: max(0, (contentSize.width - bounds.width) / 2), y: max(0, (contentSize.height - bounds.height) / 2))
    }
}
#else
@MainActor
private final class ProfileAvatarCropController {
    var unitRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    func zoom(_ factor: CGFloat) {}
}

private struct ProfileAvatarCropCanvas: View {
    let image: PlatformImage
    let controller: ProfileAvatarCropController

    var body: some View {
        Image(platformImage: image)
            .resizable()
            .scaledToFill()
            .onAppear {
                let w = max(image.size.width, 1)
                let h = max(image.size.height, 1)
                if w >= h {
                    let fraction = h / w
                    controller.unitRect = CGRect(x: (1 - fraction) / 2, y: 0, width: fraction, height: 1)
                } else {
                    let fraction = w / h
                    controller.unitRect = CGRect(x: 0, y: (1 - fraction) / 2, width: 1, height: fraction)
                }
            }
    }
}
#endif
