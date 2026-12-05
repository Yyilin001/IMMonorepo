import Foundation
import IMClientKit
import Observation
import UIKit

/// Loads the 48pt preview for a staged composer attachment. The View supplies
/// the already-injected lease accessor; decoding and release stay here.
@MainActor
@Observable
final class ConversationAttachmentRowModel {
    private(set) var preview: UIImage?

    func load(
        attachment: ConversationAttachmentItem,
        borrow: @MainActor (UUID) async throws -> ResourceFileLease
    ) async {
        guard attachment.attachment.contentType.hasPrefix("image/") else { return }
        do {
            let lease = try await borrow(attachment.id)
            let result = await PhotoLibraryImage.preview(at: lease.fileURL)
            await lease.release()
            guard !Task.isCancelled else { return }
            preview = result?.image
        } catch is CancellationError {
        } catch {
            preview = nil
        }
    }
}
