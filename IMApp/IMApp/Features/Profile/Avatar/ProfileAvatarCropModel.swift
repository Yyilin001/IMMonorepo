import Foundation
import Observation

/// Owns photo decoding, crop export and save feedback for the crop step.
/// Crop geometry itself stays in the View/controller.
@MainActor
@Observable
final class ProfileAvatarCropModel {
    private(set) var image: SendableImage?
    private(set) var saving = false
    private(set) var feedback: String?

    @ObservationIgnored
    private let processor: ProfileAvatarImageProcessor

    init(processor: ProfileAvatarImageProcessor) {
        self.processor = processor
    }

    func load(_ photo: NormalizedPhoto) async {
        do {
            image = try await processor.image(photo)
        } catch is CancellationError {
        } catch {
            feedback = "无法读取这张照片。"
        }
    }

    func save(_ photo: NormalizedPhoto, unitRect: CGRect,
              save: @MainActor (NormalizedPhoto) async -> String?) async {
        saving = true
        defer { saving = false }
        do {
            let result = try await processor.crop(photo, unitRect: unitRect)
            try Task.checkCancellation()
            feedback = await save(result)
        } catch is CancellationError {
        } catch {
            feedback = "无法处理这张照片，请重新选择。"
        }
    }
}
