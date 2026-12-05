import AVFoundation
import Foundation
import Observation

/// Owns camera permission and captured-photo processing for the avatar editor.
/// The View still owns the sheet/navigation state and starts the scoped task.
@MainActor
@Observable
final class ProfileAvatarEditorModel {
    let processor: ProfileAvatarImageProcessor
    private(set) var feedback: String?

    init(processor: ProfileAvatarImageProcessor = .init()) {
        self.processor = processor
    }

    func requestCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        default:
            return false
        }
    }

    func cameraPhoto(from captured: SendableImage) async -> NormalizedPhoto? {
        do {
            let photo = try await processor.camera(captured)
            try Task.checkCancellation()
            return photo
        } catch is CancellationError {
            return nil
        } catch {
            feedback = "照片处理失败，请重试。"
            return nil
        }
    }

    func clearFeedback() {
        feedback = nil
    }
}
