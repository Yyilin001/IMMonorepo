import Foundation
import IMClientKit
import IMCore
import Observation

/// Owns the attachment lease and QuickLook state for one saved favorite.
/// The View only requests an attachment and presents the returned URL.
@MainActor
@Observable
final class FavoriteDetailModel {
    private(set) var previewURL: URL?
    private(set) var feedback: String?

    @ObservationIgnored
    private var lease: ConversationMediaFileLease?

    func open(
        _ attachment: FavoriteAttachment,
        favoriteID: UUID,
        load: @MainActor (FavoriteAttachment, UUID) async throws -> ConversationMediaFileLease
    ) async {
        do {
            let file = try await load(attachment, favoriteID)
            guard !Task.isCancelled else { await file.release(); return }
            await closePreview()
            guard !Task.isCancelled else { await file.release(); return }
            lease = file
            previewURL = file.fileURL
            feedback = nil
        } catch is CancellationError {
        } catch {
            feedback = ResourceFailure.message(error)
        }
    }

    func closePreview() async {
        let released = lease
        lease = nil
        previewURL = nil
        await released?.release()
    }

    func showDeleteFailure() {
        feedback = "无法移除收藏，请重试。"
    }
}
