import Foundation
import IMClientKit
import IMCore
import ImageIO
import Testing
import UniformTypeIdentifiers
import SwiftUI
import UIKit
@testable import IMApp

struct PhotoLibraryImageTests {
    @Test func normalizesOrientationBoundsPixelsAndDropsLocation() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try fixture(in: root, width: 5_000, height: 100, transparent: false, type: .jpeg,
                                 properties: [kCGImagePropertyOrientation: 6,
                                              kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.23,
                                                                             kCGImagePropertyGPSLatitudeRef: "N"]] as CFDictionary)
        let photo = try PhotoLibraryImage.prepare(from: source)
        let image = try #require(CGImageSourceCreateWithData(photo.content.data as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
        let width = try #require(properties[kCGImagePropertyPixelWidth as String] as? Int)
        let height = try #require(properties[kCGImagePropertyPixelHeight as String] as? Int)
        #expect(max(width, height) == PhotoLibraryImage.maximumPixelSize)
        #expect(height > width)
        #expect(photo.content.imageDimensions?.width == width)
        #expect(photo.content.imageDimensions?.height == height)
        #expect(properties[kCGImagePropertyGPSDictionary as String] == nil)
        #expect(CGImageSourceGetType(image) as String? == UTType.jpeg.identifier)
        #expect(photo.content.contentType == "image/jpeg")
    }

    @Test func originalPhotoTransferPreservesBytesAndRemovesStaging() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try fixture(in: root, width: 4200, height: 256, transparent: true, type: .png)
        let copied = try OriginalLibraryPhoto.prepare(from: source)
        #expect(copied.url != source)
        #expect(copied.url.lastPathComponent == source.lastPathComponent)
        #expect(try Data(contentsOf: copied.url) == Data(contentsOf: source))
        copied.cleanup()
        #expect(!FileManager.default.fileExists(atPath: copied.url.path))
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func preservesTransparencyAsPNG() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try fixture(in: root, width: 80, height: 60, transparent: true, type: .png)
        let photo = try PhotoLibraryImage.prepare(from: source)
        let image = try #require(CGImageSourceCreateWithData(photo.content.data as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
        #expect(CGImageSourceGetType(image) as String? == UTType.png.identifier)
        #expect(properties[kCGImagePropertyHasAlpha as String] as? Bool == true)
        #expect(photo.content.contentType == "image/png")
    }

    @Test func opaqueImageWithAlphaChannelUsesJPEG() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try fixture(in: root, width: 320, height: 240, transparent: true, type: .png, alpha: 1)
        let original = try #require(CGImageSourceCreateWithURL(source as CFURL, nil))
        let originalProperties = try #require(CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as? [String: Any])
        #expect(originalProperties[kCGImagePropertyHasAlpha as String] as? Bool == true)
        let photo = try PhotoLibraryImage.prepare(from: source)
        #expect(photo.content.contentType == "image/jpeg")
    }

    @Test func evenOneTransparentPixelStaysPNG() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try #require(CGContext(data: nil, width: 128, height: 96, bitsPerComponent: 8,
                                            bytesPerRow: 128 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
        context.clear(CGRect(x: 117, y: 83, width: 1, height: 1))
        let source = root.appending(path: "one-transparent-pixel.png")
        let destination = try #require(CGImageDestinationCreateWithURL(source as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        #expect(try PhotoLibraryImage.prepare(from: source).content.contentType == "image/png")
    }

    @Test func rejectsInvalidAndOversizedFiles() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "bad.jpg")
        try Data([1, 2, 3]).write(to: source)
        #expect(throws: PhotoLibraryImage.ImportError.unreadable) { try PhotoLibraryImage.prepare(from: source) }
        let file = try FileHandle(forWritingTo: source)
        try file.truncate(atOffset: UInt64(PhotoLibraryImage.maximumInputBytes + 1))
        try file.close()
        #expect(throws: PhotoLibraryImage.ImportError.tooLarge) { try PhotoLibraryImage.prepare(from: source) }
    }

    @Test func rejectsEncodedOutputBeyondItsBound() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try fixture(in: root, width: 32, height: 32, transparent: false, type: .jpeg)
        #expect(throws: PhotoLibraryImage.ImportError.tooLarge) {
            try PhotoLibraryImage.prepare(from: source, maximumOutputBytes: 8)
        }
    }

    @Test func preparesVideoCopyAndRejectsEmptyOrOversizedVideo() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }

        let empty = root.appending(path: "empty.mov")
        try Data().write(to: empty)
        #expect(throws: PhotoLibraryVideo.ImportError.unreadable) {
            try PhotoLibraryVideo.prepare(from: empty)
        }

        let valid = root.appending(path: "clip.mp4")
        let payload = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70])
        try payload.write(to: valid)
        let prepared = try PhotoLibraryVideo.prepare(from: valid, maximumBytes: 64)
        defer { prepared.cleanup() }
        #expect(prepared.temporaryFileURL.pathExtension == "mp4")
        #expect(try Data(contentsOf: prepared.temporaryFileURL) == payload)

        #expect(throws: PhotoLibraryVideo.ImportError.tooLarge) {
            try PhotoLibraryVideo.prepare(from: valid, maximumBytes: 4)
        }
    }

    @MainActor @Test func normalizationUsesNoTemporaryDiskCopyAndPublishesOneAccountOriginal() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try fixture(in: root, width: 32, height: 32, transparent: false, type: .jpeg)
        let before = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let photo = try PhotoLibraryImage.prepare(from: source)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == before)
        let fixture = try await OriginalResourceTestFixture(root: root)
        let attachment = try await fixture.stager.stageNormalizedPhoto(photo.content, purpose: .messageDraft(.init(uuid: UUID())))
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(try await fixture.read(.selection(attachment.localAssetID)) == photo.content.data)
        #expect(attachment.contentType == "image/jpeg")
        #expect(attachment.byteCount > 0)
        #expect(attachment.imageDimensions == photo.content.imageDimensions)
        let usage = try await fixture.resources.storageSnapshot()
        #expect(usage.files.count == 1 && usage.transferReservedBytes == 0 && usage.transferAllocatedBytes == 0)
        try await fixture.close()
    }

    @MainActor @Test func imageLayoutReservesIdenticalSpaceBeforeAndAfterDecode() throws {
        let dimensions = try LocalResourceImageDimensions(width: 1536, height: 2048)
        let expected = CGSize(width: 220, height: 220 * 2048.0 / 1536.0)
        #expect(ConversationImageLayout.size(dimensions: dimensions) == expected)
        #expect(ConversationImageLayout.size(dimensions: dimensions, availableWidth: 180) == CGSize(width: 180, height: 240))
        // 超高图保持固定宽度，高度按 maxHeight 裁切而不压缩宽度
        let tall = try LocalResourceImageDimensions(width: 1000, height: 3000)
        #expect(ConversationImageLayout.size(dimensions: tall) == CGSize(width: 220, height: 320))
        let placeholder = ImageRenderer(content: ConversationImageLayout(dimensions: dimensions) {
            ConversationMediaPlaceholder()
        })
        let decoded = ImageRenderer(content: ConversationImageLayout(dimensions: dimensions) {
            Image(systemName: "photo").resizable().scaledToFill().clipped()
        })
        placeholder.proposedSize = .init(width: 260, height: nil)
        decoded.proposedSize = .init(width: 260, height: nil)
        let placeholderSize = try #require(placeholder.uiImage).size
        let decodedSize = try #require(decoded.uiImage).size
        #expect(placeholderSize == decodedSize)
        #expect(abs(placeholderSize.width - expected.width) <= 1)
        #expect(abs(placeholderSize.height - expected.height) <= 1)
    }

    @MainActor @Test("键盘弹出缩短视口时图片行高度保持完整且底部不被输入栏遮挡剪切")
    func timelineImageRowKeepsFullHeightAndBottomClearsComposerWhenViewportShrinks() async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)

        let dimensions = try LocalResourceImageDimensions(width: 1000, height: 2000)
        let message = ConversationMessageItem(
            id: "img-msg-1",
            roomSequence: 1,
            revision: 1,
            text: "",
            createdAt: Date(timeIntervalSince1970: 1_000),
            isOutgoing: true,
            isWithdrawn: false
        )
        let snapshot = MessageTimelinePresentation.Snapshot(
            timeline: [.message(message, timelineSequence: 1)],
            pending: [],
            revision: 1
        )
        let host = UIHostingController(rootView: ChatTimelineScroll(
            snapshot: snapshot,
            roomID: "room-img",
            visibleMessage: .constant(nil),
            historical: false,
            focusedMessageID: .constant(nil),
            followsOwnSend: .constant(false),
            latestRequest: 0,
            canLoadOlder: false,
            loadOlder: {},
            header: { EmptyView() },
            row: { _ in
                VStack(alignment: .trailing, spacing: 5) {
                    ConversationImageLayout(dimensions: dimensions) {
                        Color.blue
                    }
                    Text("02:20").font(.caption2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            },
            composer: {
                Color.clear.frame(height: 64)
            }
        ))

        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }

        func findCollection(in view: UIView) -> UICollectionView? {
            if let collection = view as? UICollectionView, collection.accessibilityIdentifier == "im.message.list" { return collection }
            for child in view.subviews { if let match = findCollection(in: child) { return match } }
            return nil
        }

        var collectionView: UICollectionView?
        for _ in 0..<100 {
            host.view.layoutIfNeeded()
            if let found = findCollection(in: host.view),
               found.cellForItem(at: IndexPath(item: 0, section: 1)) != nil {
                collectionView = found
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let cv = try #require(collectionView)
        let cellBefore = try #require(cv.cellForItem(at: IndexPath(item: 0, section: 1)))
        let heightBefore = cellBefore.frame.height
        #expect(heightBefore >= 320)

        // 模拟键盘弹出导致容器可见高度缩小到 300pt（小于 320pt 图片高度 + 64pt 输入栏）
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
        host.view.setNeedsLayout()
        for _ in 0..<40 {
            host.view.layoutIfNeeded()
            cv.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }

        let cellAfter = try #require(cv.cellForItem(at: IndexPath(item: 0, section: 1)))
        let visibleBottomInContent = cv.contentOffset.y + cv.bounds.height - cv.adjustedContentInset.bottom
        #expect(abs(cellAfter.frame.height - heightBefore) <= 1)
        #expect(cellAfter.frame.maxY <= visibleBottomInContent + 1.5)
    }

    @MainActor @Test func preparingAttachmentKeepsPlaceholderAcrossProcessingUpdates() throws {
        let id = UUID()
        let date = Date()
        func rendered(completed: Int, status: String) throws -> CGSize {
            let pending = DurableConversationSendService.Pending(id: id, createdAt: date, text: "",
                completed: completed, total: 1, status: status, canRetry: false, retryTitle: "重试", canCancel: true)
            let renderer = ImageRenderer(content: PendingMessageRow(pending: pending, retry: {}, cancel: {}))
            renderer.proposedSize = .init(width: 390, height: nil)
            return try #require(renderer.uiImage).size
        }
        let preparing = try rendered(completed: 0, status: "正在准备附件")
        let processing = try rendered(completed: 1, status: "正在安全处理")
        #expect(preparing == processing)
        #expect(preparing.height >= 80)
    }

    @MainActor @Test func cacheLookupAndDownloadPlaceholdersKeepImageGeometry() throws {
        let dimensions = try LocalResourceImageDimensions(width: 1536, height: 2048)
        let expected = ConversationImageLayout.size(dimensions: dimensions)
        for availability in ConversationImageAvailabilityPlaceholder.Availability.allCases {
            let renderer = ImageRenderer(content: ConversationImageLayout(dimensions: dimensions) {
                ConversationImageAvailabilityPlaceholder(availability: availability, download: {})
            })
            renderer.proposedSize = .init(width: 260, height: nil)
            let renderedSize = try #require(renderer.uiImage).size
            #expect(abs(renderedSize.width - expected.width) <= 1)
            #expect(abs(renderedSize.height - expected.height) <= 1)
        }
    }

    @MainActor @Test func preparedImageIsVisibleInTheFirstRenderedFrame() async throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 120)).image { context in
            UIColor.blue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 80, height: 120))
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try ClientMediaTransferTarget(downloadPlan: .init(mode: .httpGet,
            url: #require(URL(string: "https://media.invalid/first-frame")), expiresAt: .distantFuture,
            expectedByteCount: 4, checksum: .init(value: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a")))
        let files = try await makeResourceMediaTestDownloader(downloader: .init(
            targetResolver: FirstFrameTargetResolver(target: target), byteTransfer: ResourceMediaSeedBytes(Data([1, 2, 3, 4]))), directory: root)
        let file = try await files.download(.init(mediaID: .init(uuid: UUID())))
        let decoded = SendableImage(image: image)
        let thumbnails = LocalMediaThumbnailCache(directories: [root]) { _, _ in decoded }
        let renderer = ImageRenderer(content: LocalMediaImagePreview(downloaded: file,
            accessibilityLabel: "图片", accessibilityValue: "", accessibilityIdentifier: "first-frame",
            initialImage: image, onUnavailable: {}).frame(width: 240, height: 320)
            .environment(\.mediaThumbnailCache, thumbnails))
        let rendered = try #require(renderer.uiImage?.cgImage)
        try renderer.uiImage?.pngData()?.write(to: URL(fileURLWithPath: "/tmp/im-resource-first-frame-render-20261027.png"))
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(rendered, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        #expect(pixel[2] > 200 && pixel[0] < 50 && pixel[1] < 50, "First-frame RGBA: \(pixel)")
        await thumbnails.close()
        try await files.close()
    }

    @MainActor @Test func fullScreenImageFitsAndKeepsZoomUntilViewportChanges() {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 80)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        }
        let view = ConversationImageZoomView.ImageScrollView()
        let coordinator = ConversationImageZoomView.Coordinator()
        view.delegate = coordinator
        view.imageView.image = image
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        view.layoutIfNeeded()
        #expect(view.imageView.bounds.size == CGSize(width: 390, height: 260))
        #expect(view.contentInset.top == 292)
        view.setZoomScale(3, animated: false)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        #expect(view.zoomScale == 3)
        view.setContentOffset(CGPoint(x: 400, y: -32), animated: false)
        let original = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 800)).image { _ in }
        view.replaceImage(original)
        #expect(view.zoomScale == 3)
        #expect(abs(view.contentOffset.x - 400) < 1)
        view.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        view.layoutIfNeeded()
        #expect(view.zoomScale == 1)
        #expect(view.imageView.bounds.size == CGSize(width: 585, height: 390))
        #expect(view.contentInset.left == 129.5)
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "photo-import-test-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func fixture(in root: URL, width: Int, height: Int, transparent: Bool, type: UTType,
                         properties: CFDictionary? = nil, alpha: CGFloat? = nil) throws -> URL {
        let info: CGImageAlphaInfo = transparent ? .premultipliedLast : .noneSkipLast
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: alpha ?? (transparent ? 0.5 : 1)))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let url = root.appending(path: "source.\(type.preferredFilenameExtension ?? "img")")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }
}

private actor FirstFrameTargetResolver: ClientMediaDownloadTargetResolver {
    let target: ClientMediaTransferTarget
    init(target: ClientMediaTransferTarget) { self.target = target }
    func resolveDownloadTarget(mediaID: MediaID, message: MediaMessageLocation?) -> ClientMediaTransferTarget { target }
}
