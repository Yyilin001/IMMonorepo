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
            try Task.checkCancellation()
            await closePreview()
            lease = file
            previewURL = file.fileURL
            feedback = nil
        } catch is CancellationError {
        } catch {
            feedback = "无法读取附件，请稍后重试。"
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
