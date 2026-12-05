import Foundation
import IMClientKit
import IMCore
import Observation

/// Owns the thumbnail load state for one resource grid cell. The View only
/// starts the view-scoped task and renders `image`; service and cancellation
/// handling stay in the model.
@MainActor
@Observable
final class ResourceMediaCellModel {
    private(set) var image: SendableImage?

    @ObservationIgnored
    private let service: ResourceManagementService

    init(service: ResourceManagementService) {
        self.service = service
    }

    func load(_ entry: ResourceDirectoryEntry, cache: LocalMediaThumbnailCache?) async {
        image = nil
        guard let cache, entry.localState == .available else { return }
        do {
            let decoded = try await service.thumbnail(entry.descriptor.key, using: cache)
            guard !Task.isCancelled else { return }
            image = decoded
        } catch is CancellationError {
            // The cell left the grid; keep the placeholder.
        } catch {
            image = nil
        }
    }
}
