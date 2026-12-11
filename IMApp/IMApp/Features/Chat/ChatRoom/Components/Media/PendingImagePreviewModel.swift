import Foundation
import ImageIO
import IMClientKit
import IMCore
import Observation
import UniformTypeIdentifiers

/// Loads the bounded thumbnail for a pending outgoing image or video.
/// For videos with a locally captured JPEG poster, decodes directly from memory.
@MainActor
@Observable
final class PendingImagePreviewModel {
    private(set) var thumbnail: PlatformImage?

    func load(
        image: PendingResourceSendSnapshot.LocalImage,
        borrow: (@MainActor (UUID) async throws -> ResourceFileLease)?,
        cache: LocalMediaThumbnailCache?,
        remember: (@MainActor (PlatformImage, MediaID) -> Void)?
    ) async {
        if let posterJPEG = image.posterJPEG {
            let decoded: SendableImage? = await Task.detached(priority: .userInitiated) {
                guard let source = CGImageSourceCreateWithData(posterJPEG as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
                return SendableImage(image: PlatformImage.from(cgImage: cgImage))
            }.value
            guard !Task.isCancelled else { return }
            if let pixels = decoded?.image {
                remember?(pixels, image.mediaID)
                thumbnail = pixels
                return
            }
        }
        guard let borrow else { return }
        do {
            let lease = try await borrow(image.jobID)
            let result: SendableImage?
            if image.isVideo {
                let ext = UTType(mimeType: image.contentType)?.preferredFilenameExtension?.lowercased() ?? "mp4"
                if let presented = try? await lease.forPresentation(fileExtension: ext) {
                    await lease.release()
                    result = await PhotoLibraryVideo.preview(at: presented.fileURL, maximumPixelSize: 640)
                    await presented.release()
                } else {
                    result = await PhotoLibraryVideo.preview(at: lease.fileURL, maximumPixelSize: 640)
                    await lease.release()
                }
            } else {
                result = await cache?.thumbnail(fileURL: lease.fileURL, maximumPixelSize: 1280)
                await lease.release()
            }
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
