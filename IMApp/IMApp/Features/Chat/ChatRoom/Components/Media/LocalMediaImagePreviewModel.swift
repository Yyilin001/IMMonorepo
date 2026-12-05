import Foundation
import Observation
import UIKit

/// Owns thumbnail loading and the file-lease lifetime for a local media preview.
/// The View only starts the view-scoped task and renders `image`.
@MainActor
@Observable
final class LocalMediaImagePreviewModel {
    enum LoadOutcome: Equatable {
        case loaded
        case unavailable
        case cancelled
        case failed
    }

    private(set) var image: UIImage?
    private(set) var loadedFile: DownloadedConversationMedia?

    @ObservationIgnored
    private let maximumPixelSize: Int

    init(initialImage: UIImage? = nil, downloaded: DownloadedConversationMedia? = nil, maximumPixelSize: Int = 2048) {
        self.image = initialImage
        self.loadedFile = initialImage == nil ? nil : downloaded
        self.maximumPixelSize = maximumPixelSize
    }

    func load(_ downloaded: DownloadedConversationMedia, cache: LocalMediaThumbnailCache?) async -> LoadOutcome {
        guard loadedFile != downloaded || image == nil else { return .loaded }
        guard let cache else { return .failed }
        image = nil
        do {
            let lease = try await downloaded.borrowFile()
            let result = await cache.thumbnail(fileURL: lease.fileURL, maximumPixelSize: maximumPixelSize)
            await lease.release()
            guard !Task.isCancelled else { return .cancelled }
            image = result?.image
            loadedFile = downloaded
            return .loaded
        } catch is CancellationError {
            return .cancelled
        } catch MediaFileAccessError.unavailable {
            image = nil
            return .unavailable
        } catch {
            image = nil
            return .failed
        }
    }
}
