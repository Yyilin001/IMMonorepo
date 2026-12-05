import Foundation
import IMClientKit
import IMCore
import Observation
import UniformTypeIdentifiers

/// Owns the file-preview lease and QuickLook item for one chat media row.
/// The View only requests a preview and presents `preview`.
@MainActor
@Observable
final class ConversationMediaAttachmentRowModel {
    private(set) var preview: ResourcePresentation?
    private(set) var fileActionFailure: String?

    /// Returns `true` when the file is no longer available to this account.
    func openFilePreview(
        downloaded: DownloadedConversationMedia,
        presentation: MediaPresentation,
        descriptor: ResourceDescriptor
    ) async -> Bool {
        fileActionFailure = nil
        do {
            let original = try await downloaded.borrowFile()
            let lease: ConversationMediaFileLease
            do {
                if let ext = UTType(mimeType: presentation.contentType)?.preferredFilenameExtension {
                    lease = try await original.forPresentation(fileExtension: ext.lowercased())
                    await original.release()
                } else {
                    lease = original
                }
            } catch {
                await original.release()
                throw error
            }
            guard !Task.isCancelled else {
                await lease.release()
                return false
            }
            await dismissPreview()
            preview = .init(purpose: .preview, descriptor: descriptor, lease: lease)
            return false
        } catch is CancellationError {
            return false
        } catch MediaFileAccessError.unavailable {
            return true
        } catch {
            fileActionFailure = ResourceFailure.message(error)
            return false
        }
    }

    func dismissPreview() async {
        let released = preview
        preview = nil
        if let lease = released?.lease { await lease.release() }
    }
}
