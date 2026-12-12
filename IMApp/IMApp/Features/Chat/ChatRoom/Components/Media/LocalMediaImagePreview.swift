import Foundation
import IMClientKit
import IMCore
import SwiftUI

struct LocalMediaImagePreview: View {
    let downloaded: DownloadedConversationMedia
    let accessibilityLabel: String
    let accessibilityValue: String
    let accessibilityIdentifier: String
    let initialImage: PlatformImage?
    let onUnavailable: @MainActor () -> Void
    let maximumPixelSize: Int
    let loadExpanded: (@MainActor () async -> PlatformImage?)?
    let loadOriginal: (@MainActor () async -> PlatformImage?)?
    let loadNativeOriginal: (@MainActor () async -> ResourcePresentation?)?
    @Environment(\.mediaThumbnailCache) private var thumbnailCache
    @State private var model: LocalMediaImagePreviewModel?

    init(downloaded: DownloadedConversationMedia, accessibilityLabel: String, accessibilityValue: String,
         accessibilityIdentifier: String, initialImage: PlatformImage? = nil, maximumPixelSize: Int = 2048,
                 loadExpanded: (@MainActor () async -> PlatformImage?)? = nil,
         loadOriginal: (@MainActor () async -> PlatformImage?)? = nil,
         loadNativeOriginal: (@MainActor () async -> ResourcePresentation?)? = nil,
         onUnavailable: @escaping @MainActor () -> Void) {
        self.downloaded = downloaded
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
        self.accessibilityIdentifier = accessibilityIdentifier
        self.initialImage = initialImage
        self.onUnavailable = onUnavailable
        self.maximumPixelSize = maximumPixelSize
        self.loadExpanded = loadExpanded
        self.loadOriginal = loadOriginal
        self.loadNativeOriginal = loadNativeOriginal
    }

    var body: some View {
        Group {
            if let image = model?.image ?? initialImage {
                ZoomableConversationImage(image: image, originalSize: accessibilityValue, loadExpanded: loadExpanded,
                    loadOriginal: loadOriginal, loadNativeOriginal: loadNativeOriginal)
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
            let activeModel = model ?? {
                let created = LocalMediaImagePreviewModel(
                    initialImage: initialImage,
                    downloaded: downloaded,
                    maximumPixelSize: maximumPixelSize
                )
                model = created
                return created
            }()
            if await activeModel.load(downloaded, cache: thumbnailCache) == .unavailable {
                onUnavailable()
            }
        }
    }
}

