import Foundation
import Observation

/// Owns the bounded thumbnail state for one staged group-avatar draft row.
@MainActor
@Observable
final class GroupAvatarDraftPreviewModel {
    private(set) var preview: PlatformImage?

    func load(image: StagedConversationAttachment, cache: LocalMediaThumbnailCache,
              store: GroupAvatarManagementStore) async {
        let result = await store.preview(image, cache: cache)
        guard !Task.isCancelled else { return }
        preview = result
    }
}
