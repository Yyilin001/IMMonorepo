import Foundation
import IMClientKit
import Observation
import UniformTypeIdentifiers

/// Loads the 48pt preview for a staged composer attachment. The View supplies
/// the already-injected lease accessor; decoding and release stay here.
@MainActor
@Observable
final class ConversationAttachmentRowModel {
    private(set) var preview: PlatformImage?

    func load(
        attachment: ConversationAttachmentItem,
        borrow: @MainActor (UUID) async throws -> ResourceFileLease
    ) async {
        let contentType = attachment.attachment.contentType
        let isImage = contentType.hasPrefix("image/")
        let isVideo = contentType.hasPrefix("video/")
        guard isImage || isVideo else { return }
        do {
            let lease = try await borrow(attachment.id)
            let result: SendableImage?
            if isImage {
                result = await PhotoLibraryImage.preview(at: lease.fileURL)
                await lease.release()
            } else {
                let ext = UTType(mimeType: contentType)?.preferredFilenameExtension?.lowercased() ?? "mov"
                if let presentationLease = try? await lease.forPresentation(fileExtension: ext) {
                    await lease.release()
                    result = await PhotoLibraryVideo.preview(at: presentationLease.fileURL, maximumPixelSize: 160)
                    await presentationLease.release()
                } else {
                    result = await PhotoLibraryVideo.preview(at: lease.fileURL, maximumPixelSize: 160)
                    await lease.release()
                }
            }
            guard !Task.isCancelled else { return }
            preview = result?.image
        } catch is CancellationError {
        } catch {
            preview = nil
        }
    }
}
