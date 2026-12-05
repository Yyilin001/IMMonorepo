import Foundation
import IMClientKit
import IMCore
import SwiftUI
import UIKit

struct LocalMediaImagePreview: View {
    let downloaded: DownloadedConversationMedia
    let accessibilityLabel: String
    let accessibilityValue: String
    let accessibilityIdentifier: String
    let onUnavailable: @MainActor () -> Void
    let maximumPixelSize: Int
    let loadOriginal: (@MainActor () async -> UIImage?)?
    @Environment(\.mediaThumbnailCache) private var thumbnailCache
    @State private var model: LocalMediaImagePreviewModel

    init(downloaded: DownloadedConversationMedia, accessibilityLabel: String, accessibilityValue: String,
         accessibilityIdentifier: String, initialImage: UIImage? = nil, maximumPixelSize: Int = 2048,
         loadOriginal: (@MainActor () async -> UIImage?)? = nil, onUnavailable: @escaping @MainActor () -> Void) {
        self.downloaded = downloaded
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
        self.accessibilityIdentifier = accessibilityIdentifier
        self.onUnavailable = onUnavailable
        self.maximumPixelSize = maximumPixelSize; self.loadOriginal = loadOriginal
        _model = State(initialValue: .init(initialImage: initialImage, downloaded: downloaded,
            maximumPixelSize: maximumPixelSize))
    }

    var body: some View {
        Group {
            if let image = model.image {
                ZoomableConversationImage(image: image, loadOriginal: loadOriginal)
            } else {
                ConversationMediaPlaceholder()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier(accessibilityIdentifier)
        .task(id: downloaded) {
            if await model.load(downloaded, cache: thumbnailCache) == .unavailable {
                onUnavailable()
            }
        }
    }
}

