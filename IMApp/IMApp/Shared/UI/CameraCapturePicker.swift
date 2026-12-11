import AVFoundation
import Foundation
import IMClientKit
import IMCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
private enum ChatCameraCaptureOutput: Sendable {
    case photo(SendableImage)
    case video(PhotoLibraryVideo)
}

private struct ChatCameraController: UIViewControllerRepresentable {
    var onComplete: @MainActor (Result<ChatCameraCaptureOutput, Error>?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onComplete: onComplete)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        let available = UIImagePickerController.availableMediaTypes(for: .camera) ?? []
        var desired: [String] = []
        if available.contains(UTType.image.identifier) {
            desired.append(UTType.image.identifier)
        }
        if available.contains(UTType.movie.identifier) {
            desired.append(UTType.movie.identifier)
        }
        picker.mediaTypes = desired.isEmpty ? [UTType.image.identifier] : desired
        picker.videoQuality = .typeMedium
        picker.videoMaximumDuration = 60
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {
        context.coordinator.onComplete = onComplete
    }

    static func dismantleUIViewController(_ uiViewController: UIImagePickerController, coordinator: Coordinator) {
        uiViewController.delegate = nil
        coordinator.onComplete = { _ in }
    }

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        var onComplete: @MainActor (Result<ChatCameraCaptureOutput, Error>?) -> Void

        init(onComplete: @escaping @MainActor (Result<ChatCameraCaptureOutput, Error>?) -> Void) {
            self.onComplete = onComplete
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onComplete(nil)
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let videoURL = info[.mediaURL] as? URL {
                do {
                    let prepared = try PhotoLibraryVideo.prepare(from: videoURL)
                    onComplete(.success(.video(prepared)))
                } catch {
                    onComplete(.failure(error))
                }
                return
            }
            if let image = info[.originalImage] as? UIImage {
                onComplete(.success(.photo(.init(image: image))))
                return
            }
            onComplete(.failure(PhotoLibraryImage.ImportError.unreadable))
        }
    }
}

private enum ChatCameraPhotoNormalizer {
    nonisolated static func normalize(_ captured: SendableImage) throws -> NormalizedPhoto {
        try Task.checkCancellation()
        let source = captured.image
        let size = source.size
        guard size.width > 0, size.height > 0 else {
            throw PhotoLibraryImage.ImportError.unreadable
        }
        let maxSide = CGFloat(PhotoLibraryImage.maximumPixelSize)
        let ratio = min(1, maxSide / max(size.width, size.height))
        let targetSize = CGSize(width: max(1, (size.width * ratio).rounded()),
                                height: max(1, (size.height * ratio).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            source.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        try Task.checkCancellation()
        guard let data = rendered.jpegData(compressionQuality: 0.85),
              !data.isEmpty,
              let cgImage = rendered.cgImage else {
            throw PhotoLibraryImage.ImportError.unreadable
        }
        guard data.count <= PhotoLibraryImage.maximumInputBytes else {
            throw PhotoLibraryImage.ImportError.tooLarge
        }
        return NormalizedPhoto(
            data: data,
            format: .jpeg,
            imageDimensions: try .init(width: cgImage.width, height: cgImage.height)
        )
    }
}

@MainActor
private struct ChatCameraPickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var isImporting: Bool
    let onImport: @MainActor (PhotoLibraryMediaItem) async -> Void

    @State private var isShowingCameraCover = false
    @State private var isShowingPermissionAlert = false
    @State private var feedback: String?
    @State private var processingTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) { _, requested in
                guard requested else { return }
                isPresented = false
                requestCameraAndPresent()
            }
            .fullScreenCover(isPresented: $isShowingCameraCover) {
                ChatCameraController { result in
                    isShowingCameraCover = false
                    guard let result else { return }
                    handleCapture(result)
                }
                .ignoresSafeArea()
                .duoDisableVerticalBar()
            }
            .alert("无法使用相机", isPresented: $isShowingPermissionAlert) {
                Button("打开设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("请在系统设置中允许访问相机，以便拍摄照片或视频发送。")
            }
            .alert("无法添加拍摄内容", isPresented: Binding(get: { feedback != nil }, set: { if !$0 { feedback = nil } })) {
                Button("好", role: .cancel) { feedback = nil }
            } message: {
                Text(feedback ?? "")
            }
            .onDisappear {
                processingTask?.cancel()
                processingTask = nil
            }
    }

    private func requestCameraAndPresent() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            feedback = "当前设备不支持相机拍摄。"
            return
        }
        processingTask?.cancel()
        processingTask = Task {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            let allowed: Bool
            switch status {
            case .authorized:
                allowed = true
            case .notDetermined:
                allowed = await AVCaptureDevice.requestAccess(for: .video)
            default:
                allowed = false
            }
            guard !Task.isCancelled else { return }
            if allowed {
                isShowingCameraCover = true
            } else {
                isShowingPermissionAlert = true
            }
        }
    }

    private func handleCapture(_ result: Result<ChatCameraCaptureOutput, Error>) {
        processingTask?.cancel()
        processingTask = Task {
            isImporting = true
            defer { isImporting = false }
            switch result {
            case .failure(let error):
                if error as? PhotoLibraryVideo.ImportError == .tooLarge
                    || error as? PhotoLibraryImage.ImportError == .tooLarge {
                    feedback = "拍摄的视频或照片不能超过 50 MB。"
                } else {
                    feedback = "无法读取拍摄内容，请重试。"
                }
            case .success(.video(let video)):
                defer { video.cleanup() }
                guard !Task.isCancelled else { return }
                await onImport(.video(video))
            case .success(.photo(let image)):
                do {
                    let normalized = try await Task.detached(priority: .userInitiated) {
                        try ChatCameraPhotoNormalizer.normalize(image)
                    }.value
                    guard !Task.isCancelled else { return }
                    await onImport(.photo(normalized))
                } catch is CancellationError {
                    return
                } catch PhotoLibraryImage.ImportError.tooLarge {
                    feedback = "拍摄的照片不能超过 50 MB。"
                } catch {
                    feedback = "无法处理拍摄的照片，请重试。"
                }
            }
        }
    }
}
#endif

extension View {
    @ViewBuilder
    func chatCameraPicker(
        isPresented: Binding<Bool>,
        isImporting: Binding<Bool>,
        onImport: @escaping @MainActor (PhotoLibraryMediaItem) async -> Void
    ) -> some View {
        #if canImport(UIKit)
        modifier(ChatCameraPickerModifier(isPresented: isPresented, isImporting: isImporting, onImport: onImport))
        #else
        self
        #endif
    }
}
