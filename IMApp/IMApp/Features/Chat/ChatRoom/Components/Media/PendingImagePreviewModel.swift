import Foundation
import IMClientKit
import IMCore
import Observation
import UIKit

/// Loads the bounded thumbnail for a pending outgoing image. The View only
/// supplies its already-injected lease closure and renders `thumbnail`.
@MainActor
@Observable
final class PendingImagePreviewModel {
    private(set) var thumbnail: UIImage?

    func load(
        image: PendingResourceSendSnapshot.LocalImage,
        borrow: (@MainActor (UUID) async throws -> ResourceFileLease)?,
        cache: LocalMediaThumbnailCache?,
        remember: (@MainActor (UIImage, MediaID) -> Void)?
    ) async {
        guard let borrow else { return }
        do {
            let lease = try await borrow(image.jobID)
            let result = await cache?.thumbnail(fileURL: lease.fileURL, maximumPixelSize: 1280)
            await lease.release()
            guard !Task.isCancelled else { return }
            if let pixels = result?.image {
                remember?(pixels, image.mediaID)
                thumbnail = pixels
            }
        } catch is CancellationError {
        } catch {
            thumbnail = nil
        }
    }
}
