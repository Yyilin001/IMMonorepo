import Foundation
@testable import IMClientKit
@testable import IMClientRuntime
import IMCore
import Testing
import SwiftUI
import UIKit
@testable import IMApp

@MainActor
struct ConversationStoreTests {
    @Test("聊天内容尚未挂载时，根导航栈也能直接解析设置和资料页面")
    func chatDestinationsRegisteredBeforeRoomLoads() async throws {
        let navigation = RootNavigationStore()
        let list = makeConversationListStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
                                             userID: UserID(uuid: UUID()).rawValue)
        let room = list.detailStore(for: RoomID(uuid: UUID()).rawValue)
        let host = UIHostingController(rootView: NavigationStack(path: navigation.pathBinding) {
            Text("Root").conversationDestinations(.init(conversationStore: list, groupInvitationStore: nil, navigation: navigation))
        })
        let window = UIWindow(windowScene: try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func stack(_ controller: UIViewController) -> UINavigationController? {
            if let nav = controller as? UINavigationController { return nav }
            for child in controller.children {
                if let nav = stack(child) { return nav }
            }
            return nil
        }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let nav = try #require(stack(host))
        func check(_ title: String, depth: Int) async throws {
            for _ in 0..<40 {
                if nav.topViewController?.navigationItem.title == title, nav.transitionCoordinator == nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(nav.topViewController?.navigationItem.title == title)
            #expect(nav.viewControllers.count == depth)
            #expect(host.presentedViewController == nil)
        }
        navigation.showSettings(for: room)
        #expect(navigation.openRoom(room.roomID) === room)
        try await check("会话设置", depth: 2)
        navigation.push(ConversationDetailDestination.profile(.init(userID: UserID(uuid: UUID()), context: .directConversation)))
        try await check("用户资料", depth: 3)
        navigation.popLast()
        try await check("会话设置", depth: 2)
    }

    @Test func confirmedOutgoingImageRendersPendingPixelsBeforeDownload() throws {
        let store = ConversationDetailStore(environment: .init(userID: UserID(uuid: UUID()).rawValue,
            projections: .init(dataSource: ConversationDataSourceFake(summaries: [], messages: []))),
            context: .init(roomID: RoomID(uuid: UUID()).rawValue, kind: .group))
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let descriptor = try MediaPresentation(mediaID: media.mediaID, kind: .image, contentType: "image/png", byteCount: 100)
        let pixels = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        store.rememberOutgoingPreview(pixels, for: media.mediaID)
        func centerIsRed(outgoing: Bool) throws -> Bool {
            let message = ConversationMessageItem(id: UUID().uuidString, revision: 1, text: "", media: [media],
                mediaPresentations: [descriptor], createdAt: .now, isOutgoing: outgoing, isWithdrawn: false)
            let renderer = ImageRenderer(content: ConversationMediaAttachmentRow(store: store, message: message,
                media: media, presentation: descriptor, index: 0).frame(width: 240, height: 240))
            let frame = try #require(renderer.cgImage)
            var rgba: [UInt8] = [0, 0, 0, 0]
            return try rgba.withUnsafeMutableBytes { bytes in
                let ctx = try #require(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.draw(frame, in: CGRect(x: -(frame.width / 2), y: -(frame.height / 2), width: frame.width, height: frame.height))
                return bytes[0] > 220 && bytes[1] < 40 && bytes[2] < 40
            }
        }
        #expect(try centerIsRed(outgoing: true))
        #expect(try !centerIsRed(outgoing: false))
    }

    @Test func initialMessageSnapshotDoesNotWaitForImageAuthorizationOrDecode() async throws {
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let message = ConversationMessageItem(id: UUID().uuidString, revision: 1, text: "",
            media: [media], mediaPresentations: [try .init(mediaID: media.mediaID, kind: .image,
                contentType: "image/png", byteCount: 4)], createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let reader = ConversationMediaDownloaderFake(result: .failure)
        let thumbnails = LocalMediaThumbnailCache(directories: []) { _, _ in
            Issue.record("Initial timeline must not decode images"); return nil
        }
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: [message]),
            sender: nil, userID: "current-user", roomID: "room-a", mediaDownloader: reader, mediaThumbnails: thumbnails)
        await store.refresh()
        #expect(store.messages == [message])
        #expect(store.state == .loaded)
        #expect(await reader.cacheLookups == 0)
        #expect(await reader.requests().isEmpty)
        #expect(store.initialImagePreviews.isEmpty)
        await thumbnails.close()
    }

    @Test func localTimelinePublishesWhileAncillaryMetadataIsStillPaused() async {
        let message = ConversationMessageItem(id: UUID().uuidString, revision: 1, text: "cached message",
            createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let reader = ConversationDataSourceFake(summaries: [], messages: [message])
        await reader.pauseHistoryRead()
        let store = makeConversationDetailStore(dataSource: reader, sender: nil, userID: "user", roomID: "room")
        let refresh = Task { await store.refresh() }
        await reader.waitForHistoryRead()
        #expect(store.messages == [message])
        #expect(store.state == .loaded)
        await reader.resumeHistoryRead()
        await refresh.value
    }

    @Test func imageRowLoadsThumbnailAndDownloadsOriginalOnlyOnOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "thumbnail-route-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let target = try ClientMediaTransferTarget(downloadPlan: .init(mode: .httpGet,
            url: #require(URL(string: "https://media.invalid/fixture")), expiresAt: .distantFuture, expectedByteCount: 4,
            checksum: .init(value: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a")))
        let files = try await makeResourceMediaTestDownloader(downloader: .init(
            targetResolver: MediaDownloadTargetResolverFake(target: target), byteTransfer: MediaByteTransferFake(downloadedData: Data([1,2,3,4]))), directory: root)
        let file = try await files.download(media)
        let pixel = SendableImage(image: UIGraphicsImageRenderer(size: .init(width: 40, height: 80)).image { _ in })
        let thumbnails = LocalMediaThumbnailCache(directories: [root]) { _, size in
            #expect(size == 320 || size == 960 || size == 1280 || size == 2560); return pixel
        }
        let reader = ConversationMediaDownloaderFake(result: .success(file), cached: file)
        let message = ConversationMessageItem(id: UUID().uuidString, revision: 1, text: "",
            media: [media], mediaPresentations: [try .init(mediaID: media.mediaID, kind: .image,
                contentType: "image/png", byteCount: 4)], createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: [message]),
            sender: nil, userID: "current-user", roomID: "room-a", mediaDownloader: reader, mediaThumbnails: thumbnails)
        await store.refresh()
        let searchImage = await store.loadSearchMediaThumbnail(presentation: message.mediaPresentations[0], messageID: try .init(message.id))
        #expect(searchImage === pixel.image)
        await store.loadImagePreview(media, from: message)
        #expect(await reader.requestedSizes == [.thumbnail, .large])
        let dimensions = try #require(store.previewDimensions(for: media.mediaID))
        #expect(dimensions.height == dimensions.width * 2)
        #expect(await reader.requests().isEmpty)
        #expect(store.initialImagePreviews[media.mediaID]?.image === pixel.image)
        #expect(store.mediaDownloadState(for: media) == .notDownloaded)
        #expect(await store.originalImage(media, from: message) === pixel.image)
        #expect(await reader.requests() == [media])
        await reader.denyAccess()
        await store.downloadMedia(media, from: message)
        #expect(store.initialImagePreviews[media.mediaID] == nil)
        #expect(store.imagePreviewStates[media.mediaID] == .failed)
        #expect(store.mediaDownloadState(for: media) == .failed)
        await thumbnails.close(); try await files.close()
    }

    @Test func failedPreviewOnlyLoadsAnAuthorizedBoundedOriginalOnExplicitRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "original-fallback-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let files = try await makeResourceMediaTestDownloader(downloader: .init(targetResolver: PreviewWindowResolver(),
            byteTransfer: MediaByteTransferFake(downloadedData: Data([1, 2, 3, 4]))), directory: root)
        let reader = ConversationMediaDownloaderFake(result: .success(try await files.download(media)))
        let pixel = SendableImage(image: UIGraphicsImageRenderer(size: .init(width: 20, height: 40)).image { _ in })
        let thumbnails = LocalMediaThumbnailCache(directories: [root]) { _, size in
            #expect(size == 2560)
            return pixel
        }
        let roomID = RoomID(uuid: UUID())
        let id = MessageID(uuid: UUID())
        func row(size: Int64) throws -> ConversationMessageItem {
            .init(id: id.rawValue, revision: 1, text: "", media: [media], mediaPresentations: [
                try .init(mediaID: media.mediaID, kind: .image, contentType: "image/jpeg", byteCount: size)
            ], createdAt: .now, isOutgoing: false, isWithdrawn: false)
        }
        let message = try row(size: 4)
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        let store = makeConversationDetailStore(dataSource: source, sender: nil, userID: "current-user",
            roomID: roomID.rawValue, mediaDownloader: reader, mediaThumbnails: thumbnails)
        await store.refresh()
        await store.loadImagePreview(media, from: message)
        #expect(store.imagePreviewStates[media.mediaID] == .failed)
        #expect(await reader.requests().isEmpty)
        for size: Int64 in [0, 32 * 1_024 * 1_024 + 1] {
            let rejected = try row(size: size)
            #expect(await store.originalWithoutPreview(media, from: rejected) == nil)
        }
        #expect(await reader.requests().isEmpty)
        #expect(await store.originalWithoutPreview(media, from: message) === pixel.image)
        #expect(await reader.requests() == [media])
        #expect(await reader.lastMessageLocation == .init(roomID: roomID, messageID: id))
        await source.replaceMessages([])
        await store.refresh()
        #expect(await store.originalWithoutPreview(media, from: message) == nil)
        #expect(await reader.requests() == [media])
        await thumbnails.close()
        try await files.close()
    }

    private func indexLocalImage(_ media: MediaReference, at location: MediaMessageLocation,
                                 store: GRDBLocalSyncStore, original: Bool) async throws {
        let checksum = original ? "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a"
                                : String(repeating: "c", count: 64)
        let descriptor = try ResourceDescriptor(key: .init(home: .room(location.roomID), mediaID: media.mediaID),
            revision: 1, displayName: .init("photo.png"), contentType: "image/png", byteCount: 4,
            checksum: .init(value: checksum), state: .ready)
        try await store.indexResource(descriptor, reference: .message(location, ordinal: 0), businessRevision: 1)
    }

    @Test("重启后首屏异步复用本机预览或小图原件，撤回时不会发布迟到的图片",
          arguments: ["large", "thumbnail", "original", "withdrawn"])
    func initialLocalImageAfterRestart(source: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cold-image-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let location = MediaMessageLocation(roomID: .init(uuid: UUID()), messageID: .init(uuid: UUID()))
        let resolver = PreviewWindowResolver()
        let service = ClientMediaDownloadService(targetResolver: resolver,
            byteTransfer: ResourceMediaSeedBytes(Data([1, 2, 3, 4])))
        let first = try await makeResourceMediaTestDownloader(downloader: service, directory: root)
        try await indexLocalImage(media, at: location, store: first.store, original: source == "original")
        if source == "original" {
            _ = try await first.download(media, message: location)
        } else {
            _ = try await first.downloader.imagePreview(media, message: location, size: source == "thumbnail" ? .thumbnail : .large)
        }
        try await first.close()

        let reopened = try await makeResourceMediaTestDownloader(downloader: service, directory: root)
        let message = ConversationMessageItem(id: location.messageID.rawValue, revision: 1, text: "", media: [media],
            mediaPresentations: [try .init(mediaID: media.mediaID, kind: .image, contentType: "image/png", byteCount: 4)],
            createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let data = ConversationDataSourceFake(summaries: [], messages: [message])
        let decoded = FirstPreviewDecodeCount(), release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let image = SendableImage(image: UIImage())
        let thumbnails = LocalMediaThumbnailCache(directories: [root]) { _, size in
            #expect(size == 960)
            await decoded.record()
            for await _ in release.stream { break }
            return image
        }
        let store = makeConversationDetailStore(dataSource: data, sender: nil, userID: "current-user",
            roomID: location.roomID.rawValue, mediaDownloader: reopened.downloader, mediaThumbnails: thumbnails)
        await store.refresh()
        #expect(store.state == .loaded)
        #expect(store.messages == [message])
        #expect(store.initialImagePreviews.isEmpty)
        let deadline = ContinuousClock.now + .seconds(3)
        while await decoded.value == 0 { try #require(ContinuousClock.now < deadline); await Task.yield() }
        let row = Task { await store.loadImagePreview(media, from: message) }
        if source == "withdrawn" {
            await data.replaceMessages([.init(id: message.id, revision: 2, text: "", createdAt: .now,
                                              isOutgoing: false, isWithdrawn: true)])
            await store.refresh()
        }
        release.continuation.finish()
        await row.value
        if source == "withdrawn" {
            #expect(store.initialImagePreviews.isEmpty)
            #expect(store.imagePreviewStates.isEmpty)
        } else {
            #expect(store.initialImagePreviews[media.mediaID]?.image === image.image)
            guard case .downloaded = store.imagePreviewStates[media.mediaID] else {
                Issue.record("未恢复首屏图片")
                return
            }
            if source == "original" {
                #expect(store.mediaDownloadState(for: media) == store.imagePreviewStates[media.mediaID])
                let fromSearch = await store.loadSearchMediaThumbnail(presentation: message.mediaPresentations[0],
                    messageID: location.messageID)
                #expect(fromSearch === image.image)
            }
        }
        #expect(await decoded.value == 1)
        #expect(await resolver.previewCalls == (source == "original" ? 0 : 1))
        #expect(await resolver.originalCalls == (source == "original" ? 1 : 0))
        await thumbnails.close()
        try await reopened.close()
    }

    @Test("聊天气泡拉取高清大预览并按 960 解码，点开大图复用同一预览不重复下载且不自动下原图")
    func bubbleRequestsLargeRenditionOnlyInViewer() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bubble-viewer-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let resolver = PreviewWindowResolver()
        let files = try await makeResourceMediaTestDownloader(downloader: .init(targetResolver: resolver,
            byteTransfer: MediaByteTransferFake(downloadedData: Data([1, 2, 3, 4]))), directory: root)
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let location = MediaMessageLocation(roomID: .init(uuid: UUID()), messageID: .init(uuid: UUID()))
        try await indexLocalImage(media, at: location, store: files.store, original: false)
        let message = ConversationMessageItem(id: location.messageID.rawValue, revision: 1, text: "", media: [media],
            mediaPresentations: [try .init(mediaID: media.mediaID, kind: .image, contentType: "image/png", byteCount: 4)],
            createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let bubble = SendableImage(image: UIImage()), large = SendableImage(image: UIImage())
        let thumbnails = LocalMediaThumbnailCache(directories: [root]) { _, size in
            #expect(size == 960 || size == 1280)
            return size == 960 ? bubble : large
        }
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        let store = makeConversationDetailStore(dataSource: source, sender: nil, userID: "user",
            roomID: location.roomID.rawValue, mediaDownloader: files.downloader, mediaThumbnails: thumbnails)
        await store.refresh()
        await store.loadImagePreview(media, from: message)
        #expect(await resolver.sizes == [.large])
        #expect(store.initialImagePreviews[media.mediaID]?.image === bubble.image)
        for _ in 0..<2 {
            #expect(await store.expandedImage(media, from: message) === large.image)
            #expect(store.initialImagePreviews[media.mediaID]?.image === bubble.image)
        }
        #expect(await resolver.sizes == [.large])
        #expect(await resolver.originalCalls == 0)
        await source.replaceMessages([])
        await store.refresh()
        #expect(await store.expandedImage(media, from: message) == nil)
        await thumbnails.close()
        try await files.close()
    }

    @Test("点击查看原图后再次打开自动复用本机原图，原件被清理后回退预览并重新需要下载")
    func cachedOriginalReusedUntilCleanedUp() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cached-original-reuse-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let previewData = Data([1, 2, 3, 4])
        let originalData = Data([5, 6, 7, 8, 9])
        let previewChecksum = "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a"
        let originalChecksum = "761ca8fd7dd51248e00a7dc1c746bbde94e51cb06aa67194843c495a863e0106"
        actor DistinctResolver: ClientMediaDownloadTargetResolver {
            let previewChecksum: String
            let originalChecksum: String
            private(set) var previewCalls = 0
            private(set) var originalCalls = 0
            init(previewChecksum: String, originalChecksum: String) {
                self.previewChecksum = previewChecksum
                self.originalChecksum = originalChecksum
            }
            func resolveDownloadTarget(mediaID: MediaID, message: MediaMessageLocation?) throws -> ClientMediaTransferTarget {
                originalCalls += 1
                return try .init(downloadPlan: .init(mode: .httpGet, url: #require(URL(string: "https://media.invalid/original")),
                    expiresAt: .distantFuture, expectedByteCount: 5, checksum: .init(value: originalChecksum)))
            }
            func resolveImagePreviewTarget(mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) throws -> ClientMediaTransferTarget {
                previewCalls += 1
                let variant = try ResourceVariantDescriptor(
                    key: .init(resource: .init(home: .room(message.roomID), mediaID: mediaID),
                               rendition: .derived(id: .init(uuid: try #require(mediaID.uuidValue)), version: .init(1))),
                    checksum: .init(value: previewChecksum), byteCount: 4)
                return try .init(downloadPlan: .init(mode: .httpGet, url: #require(URL(string: "https://media.invalid/preview")),
                    expiresAt: .distantFuture, expectedByteCount: 4, checksum: .init(value: previewChecksum)), preview: variant)
            }
        }
        struct DistinctByteTransfer: ClientMediaByteTransfer {
            let previewData: Data
            let originalData: Data
            func upload(fileURL _: URL, target _: ClientMediaTransferTarget) async throws {
                throw MediaByteTransferFakeFailure.uploadIsUnexpected
            }
            func download(target: ClientMediaTransferTarget, destinationURL: URL) async throws {
                let data = target.url.path == "/original" ? originalData : previewData
                try data.write(to: destinationURL, options: .atomic)
            }
        }
        let resolver = DistinctResolver(previewChecksum: previewChecksum, originalChecksum: originalChecksum)
        let files = try await makeResourceMediaTestDownloader(
            downloader: .init(targetResolver: resolver, byteTransfer: DistinctByteTransfer(previewData: previewData, originalData: originalData)),
            directory: root
        )
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let location = MediaMessageLocation(roomID: .init(uuid: UUID()), messageID: .init(uuid: UUID()))
        let descriptor = try ResourceDescriptor(key: .init(home: .room(location.roomID), mediaID: media.mediaID),
            revision: 1, displayName: .init("photo.png"), contentType: "image/png", byteCount: 5,
            checksum: .init(value: originalChecksum), state: .ready)
        try await files.store.indexResource(descriptor, reference: .message(location, ordinal: 0), businessRevision: 1)
        let message = ConversationMessageItem(id: location.messageID.rawValue, revision: 1, text: "", media: [media],
            mediaPresentations: [try .init(mediaID: media.mediaID, kind: .image, contentType: "image/png", byteCount: 5)],
            createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let bubble = SendableImage(image: UIImage()), large = SendableImage(image: UIImage()), full = SendableImage(image: UIImage())
        let thumbnails = LocalMediaThumbnailCache(directories: [root]) { _, size in
            switch size {
            case 960: return bubble
            case 1280: return large
            case 2560: return full
            default:
                Issue.record("Unexpected decode size: \(size)")
                return nil
            }
        }
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: [message]),
            sender: nil, userID: "user", roomID: location.roomID.rawValue,
            mediaDownloader: files.downloader, mediaThumbnails: thumbnails)
        await store.refresh()
        await store.loadImagePreview(media, from: message)

        // 1. 从未点击查看原图前，本机原图检查返回 nil 且不触发原图下载。
        #expect(await store.cachedOriginalImage(media, from: message) == nil)
        #expect(await store.expandedImage(media, from: message) === large.image)
        #expect(await resolver.originalCalls == 0)

        // 2. 用户显式点击「查看原图」下载原件。
        #expect(await store.originalImage(media, from: message) === full.image)
        #expect(await resolver.originalCalls == 1)

        // 3. 再次打开图片详情，直接复用本机原图，不触发重复下载。
        #expect(await store.cachedOriginalImage(media, from: message) === full.image)
        #expect(await resolver.originalCalls == 1)

        // 4. 模拟本机原件被存储清理移除：再次打开自动回退 nil，不再误认为有原图，也不自动重下。
        if case .downloaded(let downloaded) = store.mediaDownloadState(for: media) {
            try FileManager.default.removeItem(at: downloaded.fileURL)
        }
        #expect(await store.cachedOriginalImage(media, from: message) == nil)
        #expect(store.mediaDownloadState(for: media) == .notDownloaded)
        #expect(await resolver.originalCalls == 1)

        await thumbnails.close()
        try await files.close()
    }

    @Test func fourImagePagesReleaseCacheGrantsAndCanBeReopened() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "preview-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let resolver = PreviewWindowResolver()
        let files = try await makeResourceMediaTestDownloader(downloader: .init(targetResolver: resolver,
            byteTransfer: MediaByteTransferFake(downloadedData: Data([1, 2, 3, 4]))), directory: root)
        let pixel = SendableImage(image: UIGraphicsImageRenderer(size: .init(width: 20, height: 40)).image { _ in })
        let thumbnails = LocalMediaThumbnailCache(directories: [root]) { _, _ in pixel }
        let rows = try (1...320).map { sequence -> ConversationMessageItem in
            let media = MediaReference(mediaID: .init(uuid: UUID()))
            return .init(id: MessageID(uuid: UUID()).rawValue, roomSequence: UInt64(sequence), revision: 1,
                text: "", media: [media], mediaPresentations: [try .init(mediaID: media.mediaID, kind: .image,
                    contentType: "image/jpeg", byteCount: 4)], createdAt: .now, isOutgoing: false, isWithdrawn: false)
        }
        let room = RoomID(uuid: UUID())
        let latest = try #require(rows.last)
        let media = try #require(latest.media.first)
        try await indexLocalImage(media, at: .init(roomID: room, messageID: MessageID(latest.id)), store: files.store, original: false)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: rows),
            sender: nil, userID: "current-user", roomID: room.rawValue,
            mediaDownloader: files.downloader, mediaThumbnails: thumbnails)
        await store.refresh()
        for page in 1...4 {
            if page > 1 { await store.loadOlderTimeline() }
            try #require(store.messages.count == page * 80)
            for row in store.messages.prefix(80).reversed() {
                let media = try #require(row.media.first)
                await store.loadImagePreview(media, from: row)
                guard case .downloaded = store.imagePreviewStates[media.mediaID] else {
                    Issue.record("Preview failed at sequence \(row.roomSequence)")
                    break
                }
            }
            #expect(store.imagePreviewStates.count <= 32)
        }
        #expect(store.imagePreviewStates[media.mediaID] == nil)
        await store.loadImagePreview(media, from: latest)
        let node = store.mediaStateNode(for: media.mediaID)
        store.releaseRowFiles(for: media.mediaID)
        #expect(store.imagePreviewStates[media.mediaID] == nil)
        guard case .downloaded = node.previewState else { Issue.record("Reopened visible row lost its own grant"); return }
        #expect(await resolver.previewCalls == 320)
        #expect(await resolver.originalCalls == 0)
        await thumbnails.close()
        try await files.close()
    }

    @Test func reopenedTimelinePublishesDecodedPreviewInItsFirstSnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "first-preview-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let target = try ClientMediaTransferTarget(downloadPlan: .init(mode: .httpGet,
            url: #require(URL(string: "https://media.invalid/fixture")), expiresAt: .distantFuture, expectedByteCount: 4,
            checksum: .init(value: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a")))
        let files = try await makeResourceMediaTestDownloader(downloader: .init(
            targetResolver: MediaDownloadTargetResolverFake(target: target), byteTransfer: MediaByteTransferFake(downloadedData: Data([1,2,3,4]))), directory: root)
        let file = try await files.download(media)
        let pixel = SendableImage(image: UIImage())
        let decodeCount = FirstPreviewDecodeCount()
        let thumbnails = LocalMediaThumbnailCache(directories: [root]) { _, _ in
            await decodeCount.record(); return pixel
        }
        let lease = try await file.borrowFile()
        _ = await thumbnails.thumbnail(fileURL: lease.fileURL, maximumPixelSize: 320)
        await lease.release()
        let reader = ConversationMediaDownloaderFake(result: .failure, cachedPreview: file)
        let message = ConversationMessageItem(id: UUID().uuidString, revision: 1, text: "", media: [media],
            mediaPresentations: [try .init(mediaID: media.mediaID, kind: .image, contentType: "image/png", byteCount: 4)],
            createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        await source.pauseHistoryRead()
        let store = makeConversationDetailStore(dataSource: source, sender: nil, userID: UUID().uuidString,
            roomID: UUID().uuidString, mediaDownloader: reader, mediaThumbnails: thumbnails)
        let refresh = Task { await store.refresh() }
        await source.waitForHistoryRead()
        #expect(store.state == .loaded)
        #expect(store.messages == [message])
        #expect(store.imagePreviewStates[media.mediaID] == .downloaded(file))
        #expect(store.initialImagePreviews[media.mediaID]?.image === pixel.image)
        #expect(await decodeCount.value == 1)
        #expect(await reader.previewRequests == 0)
        #expect(await reader.requests().isEmpty)
        await source.resumeHistoryRead(); await refresh.value
        await thumbnails.close(); try await files.close()
    }

    @Test func cancelledOldImageRowCannotEraseANewerPreviewResult() async throws {
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let message = ConversationMessageItem(id: UUID().uuidString, revision: 1, text: "", media: [media],
            mediaPresentations: [try .init(mediaID: media.mediaID, kind: .image, contentType: "image/png", byteCount: 4)],
            createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let reader = PreviewDemandGate(), thumbnails = LocalMediaThumbnailCache(directories: [])
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: [message]),
            sender: nil, userID: "user", roomID: "room", mediaDownloader: reader, mediaThumbnails: thumbnails)
        await store.refresh()
        let old = Task { await store.loadImagePreview(media, from: message) }
        let deadline = ContinuousClock.now + .seconds(2)
        while await reader.calls == 0 { try #require(ContinuousClock.now < deadline); await Task.yield() }
        old.cancel()
        await store.loadImagePreview(media, from: message)
        #expect(store.imagePreviewStates[media.mediaID] == .failed)
        await reader.releaseFirst()
        await old.value
        #expect(store.imagePreviewStates[media.mediaID] == .failed)
        await thumbnails.close()
    }

    @Test(arguments: [false, true])
    func restoresCachedMessageMediaWithoutStartingADownload(hit: Bool) async throws {
        let reference = MediaReference(mediaID: .init(uuid: UUID()))
        let message = ConversationMessageItem(id: UUID().uuidString, revision: 1, text: "cached photo",
            media: [reference], mediaPresentations: [try testPresentation(for: reference)], createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let file = DownloadedConversationMedia(mediaID: reference.mediaID, fileURL: URL(fileURLWithPath: "/tmp/opaque-cache-state-test"))
        let reader = ConversationMediaDownloaderFake(result: .failure, cached: hit ? file : nil)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: [message]),
            sender: nil, userID: "current-user", roomID: "room-a", mediaDownloader: reader)
        await store.refresh()
        await store.restoreCachedMedia(reference, from: message)
        #expect(store.mediaDownloadState(for: reference) == (hit ? .downloaded(file) : .notDownloaded))
        #expect(await reader.requests().isEmpty)
        #expect(store.messageActionFeedback == nil)
    }

    @Test("本机原件的消息来源尚未确认时，滑过消息不触发授权或正文下载")
    func passiveUnconfirmedOriginalNeedsExplicitAuthorization() async throws {
        let reference = MediaReference(mediaID: .init(uuid: UUID()))
        let message = ConversationMessageItem(id: UUID().uuidString, revision: 1, text: "cached photo",
            media: [reference], mediaPresentations: [try testPresentation(for: reference)], createdAt: .now,
            isOutgoing: false, isWithdrawn: false)
        let file = DownloadedConversationMedia(mediaID: reference.mediaID, fileURL: URL(fileURLWithPath: "/tmp/expired"))
        let reader = ConversationMediaDownloaderFake(result: .success(file), cached: file, presence: .needsAuthorization)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: [message]),
            sender: nil, userID: "current-user", roomID: "room-a", mediaDownloader: reader)
        await store.refresh()
        let node = store.mediaStateNode(for: reference.mediaID)
        for _ in 0..<20 { await store.restoreCachedMedia(reference, from: message) }
        #expect(node.needsAuthorization)
        #expect(node.downloadState == .notDownloaded)
        #expect(await reader.cacheLookups == 0)
        #expect(await reader.requests().isEmpty)
        await store.downloadMedia(reference, from: message)
        #expect(await reader.requests() == [reference])
        #expect(node.downloadState == .downloaded(file))
        #expect(!node.needsAuthorization)
    }

    @Test("视频转场中收到拒绝时仅关闭对应附件的查看器")
    func deniedPlaybackDuringZoomClosesOnlyItsCover() async throws {
        guard #available(iOS 18, *) else { return }
        let reader = ConversationMediaDownloaderFake(result: .failure)
        let media = MediaReference(mediaID: .init(uuid: UUID()))
        let video = try MediaPresentation(mediaID: media.mediaID, kind: .video, contentType: "video/mp4", byteCount: 512)
        let message = ConversationMessageItem(id: "message-a", revision: 1, text: "", media: [media],
            mediaPresentations: [video], createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: [message]),
            sender: nil, userID: "current-user", roomID: "room-a", mediaDownloader: reader)
        await store.refresh()
        await reader.denyAccess()
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; previous?.makeKey() }
        let owner = UIViewController()
        let poster = UIView(frame: CGRect(x: 50, y: 160, width: 160, height: 100))
        owner.view.addSubview(poster)
        window.rootViewController = owner
        window.makeKeyAndVisible()
        let presenter = MessageZoomPresenter()
        presenter.owner = owner
        presenter.source = { _ in poster }
        let other = UUID()
        var invalidatedOther = false
        store.beginMediaCover(id: other, mediaID: .init(uuid: UUID())) { invalidatedOther = true }
        defer { store.setMediaPresented(false, id: other) }
        let key = MessageZoomID(roomID: "room-a", rowID: "message-message-a", mediaID: media.mediaID)
        presenter.present(key, store: store) { close in
            LocalMediaPlayerSheet(downloaded: nil, kind: .video, contentType: video.contentType,
                accessibilityIdentifier: "test.video", onUnavailable: store.mediaFileUnavailable,
                stream: { try await store.openPlayback(media, from: message) }, onClose: close)
        }
        #expect(store.coveringMedia.count == 2)
        let deadline = ContinuousClock.now + .seconds(5)
        while owner.presentedViewController != nil || store.coveringMedia.count > 1 {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(store.mediaDownloadState(for: media) == .failed)
        #expect(!invalidatedOther)
        #expect(store.coveringMedia == [other])
    }

    @Test("多个查看器逐一退出后才恢复已读上报")
    func multipleMediaPresentationsSuppressReadReports() {
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, userID: "current-user", roomID: "room-a")
        let first = UUID(), second = UUID()
        store.setMediaPresented(true, id: first)
        store.setMediaPresented(true, id: second)
        store.setMediaPresented(false, id: first)
        store.setMediaPresented(false, id: first)
        #expect(store.coveringMedia == [second])
        store.setMediaPresented(false, id: second)
        #expect(store.coveringMedia.isEmpty)
    }

    @Test("a normalized photo enters the real chat draft without a provider or normalization file")
    func stagesNormalizedPhotoDirectlyIntoChatDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "chat-normalized-photo-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await OriginalResourceTestFixture(root: root)
        let data = UIGraphicsImageRenderer(size: .init(width: 8, height: 8)).jpegData(withCompressionQuality: 0.9) { context in
            UIColor.blue.setFill(); context.fill(.init(x: 0, y: 0, width: 8, height: 8))
        }
        let photo = NormalizedPhoto(data: data, format: .jpeg)
        let room = RoomID(uuid: UUID())
        let page = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, userID: fixture.scope.accountID.rawValue, roomID: room.rawValue, attachmentStager: fixture.stager)
        await page.composer.stageAttachment(photo: photo)
        let draft = try #require(page.composer.attachments.first)
        #expect(page.composer.attachments.count == 1 && draft.state == .staged)
        #expect(draft.attachment.displayName == "照片.jpg" && draft.attachment.contentType == "image/jpeg")
        #expect(try await fixture.stager.selectedAttachments(purpose: .messageDraft(room)).map(\.id) == [draft.id])
        let lease = try await page.composer.borrowAttachment(id: draft.id)
        #expect(try Data(contentsOf: lease.fileURL) == data)
        await lease.release()
        #expect(try await fixture.resources.storageSnapshot().transferReservedBytes == 0)
        await page.composer.removeAttachment(id: draft.id)
        #expect(page.composer.attachments.isEmpty)
        let cleanup = try await fixture.resources.planCleanup()
        #expect(try await fixture.resources.commitCleanup(cleanup).deletedCount == 1)
        try await fixture.close()
    }

    @Test("a reconstructed chat restores only its own durable original selections without duplicates")
    func restoresOriginalDraftAfterColdAccountOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "chat-original-restore-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "draft.txt"); try Data("saved attachment".utf8).write(to: source)
        let fixture = try await OriginalResourceTestFixture(root: root)
        let room = RoomID(uuid: UUID()), otherRoom = RoomID(uuid: UUID())
        let draft = try await fixture.stager.stageImportedFile(at: source, purpose: .messageDraft(room))
        _ = try await fixture.stager.stageImportedFile(at: source, purpose: .messageDraft(otherRoom))
        try await fixture.close()
        let restored = try await OriginalResourceTestFixture(root: root, scope: fixture.scope)
        let page = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, userID: fixture.scope.accountID.rawValue, roomID: room.rawValue, attachmentStager: restored.stager)
        async let first = page.composer.restoreDraft()
        async let second = page.composer.restoreDraft()
        _ = await (first, second)
        #expect(page.composer.attachments.map(\.id) == [draft.id])
        #expect(page.composer.attachments.first?.state == .staged)
        let lease = try await page.composer.borrowAttachment(id: draft.id)
        #expect(try Data(contentsOf: lease.fileURL) == Data("saved attachment".utf8))
        await lease.release()
        await page.composer.removeAttachment(id: draft.id)
        await page.refresh()
        #expect(page.composer.attachments.isEmpty)
        #expect(try await restored.stager.selectedAttachments(purpose: .messageDraft(room)).isEmpty)
        #expect(try await restored.stager.selectedAttachments(purpose: .messageDraft(otherRoom)).count == 1)
        try await restored.close()
    }

    @Test func identicalTimelineRefreshDoesNotAdvanceRevisionAndMetadataRefreshSkipsTimelineRead() async {
        let message = ConversationMessageItem(id: "stable-message", roomSequence: 1, revision: 1,
            text: "hello", createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        let store = makeConversationDetailStore(dataSource: source, sender: nil, userID: "current-user", roomID: "room-a")
        await store.refresh()
        let firstRevision = store.timelineRevision
        let readsAfterInitialLoad = await source.messageRequestCount()

        await store.refresh(scopes: .conversationTimeline)
        #expect(store.timelineRevision == firstRevision)
        #expect(await source.messageRequestCount() == readsAfterInitialLoad + 1)

        let readsBeforeMetadata = await source.messageRequestCount()
        await store.refresh(scopes: .conversationMetadata)
        #expect(await source.messageRequestCount() == readsBeforeMetadata)
        #expect(store.timelineRevision == firstRevision)
    }

    @Test func conversationSnapshotMetricRequiresAnActualAppliedListRead() async {
        let source = ConversationDataSourceFake(summaries: [
            .init(id: "metric-room", title: "Room", preview: "Message", lastActivity: .now, isOutgoing: false, kind: .unknown)
        ], messages: [])
        let store = makeConversationListStore(dataSource: source, userID: "current-user")
        let diagnostics = NetworkDiagnostics()
        await store.refresh()
        #expect(diagnostics.snapshot().projections.isEmpty)
        let stamp = ConversationCommitMeasurement(committedAt: .now, diagnostics: diagnostics)
        await ProjectionVisibilityScope.$conversationCommit.withValue(stamp) { await store.refresh() }
        #expect(store.items.map(\.id) == ["metric-room"])
        #expect(diagnostics.snapshot().projections.count == 1)
        #expect(diagnostics.snapshot().projections.first?.phase == .didCommitToConversationSnapshot)
        await ProjectionVisibilityScope.$conversationCommit.withValue(stamp) { await store.refresh() }
        #expect(diagnostics.snapshot().projections.count == 1)
    }

    @Test func conversationRefreshFailureKeepsLoadedContent() async {
        let source = ConversationDataSourceFake(summaries: [
            .init(id: "retained-room", title: "Room", preview: "Message", lastActivity: .now, isOutgoing: false, kind: .unknown)
        ], messages: [])
        let store = makeConversationListStore(dataSource: source, userID: "current-user")
        await store.refresh()
        let original = store.items
        await source.failNextSummaryRead()
        await store.refresh()
        #expect(store.state == .loaded)
        #expect(store.items == original)
        #expect(store.conversationRefreshFeedback != nil)
    }

    @Test func privacyRefreshFailureKeepsLoadedForm() async {
        let reader = SequencedStrangerMessagePreferenceReader()
        let store = PrivacySettingsStore(reader: reader, updater: StrangerMessagePreferenceUpdaterFake(result: .accepted))
        let first = Task { await store.refresh() }
        await reader.waitUntilRequestCount(1)
        await reader.completeRequest(at: 0, with: false)
        await first.value
        let refresh = Task { await store.refresh() }
        await reader.waitUntilRequestCount(2)
        #expect(store.state == .loaded)
        await reader.failRequest(at: 1)
        await refresh.value
        #expect(store.state == .loaded)
        #expect(!store.allowsStrangerMessages)
        #expect(store.feedback != nil)
    }

    @Test func conversationListShowsAnEmptyDirectRoomWithItsAuthorizedIdentity() throws {
        let roomID: RoomID = try .init("00000000-0000-0000-0000-000000000e02")
        let identity = try PublicIdentity(
            userID: .init("00000000-0000-0000-0000-000000000e03"),
            handle: .init("empty_direct"),
            displayName: "尚未聊天的用户",
            accountKind: .regular
        )
        let updatedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let items = GRDBConversationDataSource.mergingEmptyProjectionItems(
            messageItems: [],
            profiles: [],
            directIdentities: [.init(roomID: roomID, publicIdentity: identity, updatedAt: updatedAt.addingTimeInterval(3600), roomCreatedAt: updatedAt)]
        )

        #expect(items == [
            .init(id: roomID.rawValue, title: "尚未聊天的用户", preview: "暂无消息", lastActivity: updatedAt, isOutgoing: false, kind: .direct(accountKind: .regular), presentationKey: .init(userID: identity.userID, context: .directConversation))
        ])
    }

    @Test func emptyConversationKeepsItsDurablePinnedArchiveAndMuteState() throws {
        let roomID: RoomID = try .init("00000000-0000-0000-0000-000000000e12")
        let identity = try PublicIdentity(
            userID: .init("00000000-0000-0000-0000-000000000e13"),
            handle: .init("empty_state"),
            displayName: "空会话",
            accountKind: .regular
        )
        let updatedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let muteUntil = updatedAt.addingTimeInterval(3_600)
        let state = ClientConversationState(
            roomID: roomID,
            isPinned: true,
            isArchived: true,
            muteUntil: muteUntil,
            updatedAt: updatedAt,
            revision: .init(rawValue: 1)!
        )

        let items = GRDBConversationDataSource.mergingEmptyProjectionItems(
            messageItems: [],
            profiles: [],
            directIdentities: [.init(roomID: roomID, publicIdentity: identity, updatedAt: updatedAt.addingTimeInterval(3600), roomCreatedAt: updatedAt)],
            conversationStates: [roomID: state]
        )

        #expect(items == [
            .init(id: roomID.rawValue, title: "空会话", preview: "暂无消息", lastActivity: updatedAt, isOutgoing: false, kind: .direct(accountKind: .regular), isPinned: true, isArchived: true, muteUntil: muteUntil, presentationKey: .init(userID: identity.userID, context: .directConversation))
        ])
    }

    @Test("message authors use the known room kind and peer, never a row's outgoing flag", arguments: [ConversationKind.group, .direct(accountKind: .regular), .unknown])
    func authorContextFollowsConversation(kind: ConversationKind) {
        let actor = UserID(uuid: UUID()), peer = UserID(uuid: UUID()), stranger = UserID(uuid: UUID())
        let room = RoomID(uuid: UUID())
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let store = ConversationDetailStore(
            environment: .init(userID: actor.rawValue, projections: .init(dataSource: source)),
            context: .init(roomID: room.rawValue, kind: kind, presentationKey: .init(userID: peer, context: .directConversation)))
        #expect(store.ownAvatarKey == .init(userID: actor, context: .relationship))
        for user in [actor, peer, stranger] {
            for outgoing in [false, true] {
                let message = ConversationMessageItem(id: "author-context", revision: 1, text: "", createdAt: .now,
                    isOutgoing: outgoing, isWithdrawn: false, senderUserID: user)
                let expected: ProfileViewLookupKey?
                switch kind {
                case .group: expected = .init(userID: user, context: .room(room))
                case .direct:
                    if user == actor || user == peer { expected = .init(userID: user, context: .room(room)) }
                    else { expected = nil }
                case .unknown: expected = nil
                }
                #expect(store.authorPresentationKey(for: message) == expected)
                if let expected {
                    let avatar = store.avatarKey(forAuthor: expected)
                    if case .direct = kind, user == peer {
                        #expect(avatar == store.presentationKey)
                    } else {
                        #expect(avatar == expected)
                    }
                }
            }
        }
        if case .direct = kind {
            #expect(store.presentationKey == .init(userID: peer, context: .directConversation))
        } else { #expect(store.presentationKey == nil) }
        if case .unknown = kind { #expect(store.authorPresentationContext == nil) }
    }

    @Test("missing or mismatched private identity cannot select a display context")
    func directAuthorRequiresPeerIdentity() {
        let actor = UserID(uuid: UUID()), peer = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let invalidKeys: [ProfileViewLookupKey?] = [nil, .init(userID: actor, context: .directConversation),
            .init(userID: peer, context: .relationship), .init(userID: peer, context: .room(room))]
        for key in invalidKeys {
            let store = ConversationDetailStore(
                environment: .init(userID: actor.rawValue, projections: .init(dataSource: source)),
                context: .init(roomID: room.rawValue, kind: .direct(accountKind: .regular), presentationKey: key))
            #expect(store.presentationKey == nil)
            #expect(store.authorPresentationContext == nil)
        }
    }

    @Test func detailStoreExposesGroupControlsOnlyForKnownGroupRooms() async {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let source = ConversationDataSourceFake(
            summaries: [
                .init(id: "room-direct", title: "私聊", preview: "你好", lastActivity: date, isOutgoing: false, kind: .direct(accountKind: .regular)),
                .init(id: "room-group", title: "项目群", preview: "大家好", lastActivity: date, isOutgoing: false, kind: .group)
            ],
            messages: []
        )
        let store = makeConversationListStore(dataSource: source, userID: "current-user")
        await store.refresh()

        #expect(!store.detailStore(for: "room-direct").isGroupConversation)
        #expect(store.detailStore(for: "room-group").isGroupConversation)
    }

    @Test func listRefreshUsesOnlyTheConversationDataSource() async {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let source = ConversationDataSourceFake(
            summaries: [
                .init(id: "room-a", title: "会话 room-a", preview: "你好", lastActivity: date, isOutgoing: false, kind: .unknown)
            ],
            messages: []
        )
        let store = makeConversationListStore(dataSource: source, userID: "current-user")

        await store.refresh()

        #expect(store.state == .loaded)
        #expect(store.items.map(\.id) == ["room-a"])
        #expect(store.items.first?.preview == "你好")
    }

    @Test func listRefreshIgnoresAResponseSupersededByANewerRefresh() async {
        let source = SequencedConversationDataSource()
        let store = makeConversationListStore(dataSource: source, userID: "current-user")
        let staleItem = ConversationListItem(id: "room-stale", title: "旧会话", preview: "旧消息", lastActivity: .now, isOutgoing: false, kind: .unknown)
        let currentItem = ConversationListItem(id: "room-current", title: "新会话", preview: "新消息", lastActivity: .now, isOutgoing: false, kind: .unknown)

        let firstRefresh = Task { await store.refresh() }
        await source.waitUntilSummaryRequestCount(1)
        let secondRefresh = Task { await store.refresh() }
        await source.waitUntilSummaryRequestCount(2)

        await source.completeSummaryRequest(at: 1, with: [currentItem])
        await secondRefresh.value
        await source.completeSummaryRequest(at: 0, with: [staleItem])
        await firstRefresh.value

        #expect(store.state == .loaded)
        #expect(store.items == [currentItem])
    }

    @Test func messageRefreshIgnoresAResponseSupersededByANewerRefresh() async {
        let source = SequencedConversationDataSource()
        let store = makeConversationDetailStore(dataSource: source, sender: nil, userID: "current-user", roomID: "room-a")
        let staleMessage = ConversationMessageItem(id: "message-stale", revision: 1, text: "旧消息", createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let currentMessage = ConversationMessageItem(id: "message-current", revision: 1, text: "新消息", createdAt: .now, isOutgoing: false, isWithdrawn: false)

        let firstRefresh = Task { await store.refresh() }
        await source.waitUntilMessageRequestCount(1)
        let secondRefresh = Task { await store.refresh() }
        await source.waitUntilMessageRequestCount(2)

        await source.completeMessageRequest(at: 1, with: [currentMessage])
        await secondRefresh.value
        await source.completeMessageRequest(at: 0, with: [staleMessage])
        await firstRefresh.value

        #expect(store.state == .loaded)
        #expect(store.messages == [currentMessage])
    }

    @Test func messageRefreshIgnoresAFailureSupersededByANewerRefresh() async {
        let source = SequencedConversationDataSource()
        let store = makeConversationDetailStore(dataSource: source, sender: nil, userID: "current-user", roomID: "room-a")
        let currentMessage = ConversationMessageItem(id: "message-current", revision: 1, text: "新消息", createdAt: .now, isOutgoing: false, isWithdrawn: false)

        let firstRefresh = Task { await store.refresh() }
        await source.waitUntilMessageRequestCount(1)
        let secondRefresh = Task { await store.refresh() }
        await source.waitUntilMessageRequestCount(2)

        await source.completeMessageRequest(at: 1, with: [currentMessage])
        await secondRefresh.value
        await source.failMessageRequest(at: 0)
        await firstRefresh.value

        #expect(store.state == .loaded)
        #expect(store.messages == [currentMessage])
    }

    @Test func longConversationUsesABoundedSlidingWindowAndCanReturnToLatest() async {
        let history = (1 ... 1_000).map { sequence in
            ConversationMessageItem(
                id: String(format: "message-%04d", sequence),
                roomSequence: UInt64(sequence),
                revision: 1,
                text: "message \(sequence)",
                createdAt: Date(timeIntervalSince1970: TimeInterval(sequence)),
                isOutgoing: false,
                isWithdrawn: false
            )
        }
        let source = ConversationDataSourceFake(summaries: [], messages: history)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-a"
        )

        await store.refresh()
        #expect(store.messages.map(\.roomSequence) == Array(921 ... 1_000).map(UInt64.init))

        for _ in 0..<10 { await store.loadOlderTimeline() }
        #expect(store.messages.count == 800)
        #expect(store.messages.first?.roomSequence == 121)
        #expect(store.messages.last?.roomSequence == 920)
        #expect(store.isBrowsingHistoricalTimeline)

        await store.returnToLatestTimeline()
        #expect(store.messages.count == 800)
        #expect(store.messages.first?.roomSequence == 201)
        #expect(store.messages.last?.roomSequence == 1_000)
        #expect(!store.isBrowsingHistoricalTimeline)
    }

    @Test("deep search jumps use one window read and can move to newer history")
    func directTimelineLocation() async {
        let source = ConversationDataSourceFake(summaries: [], messages: Self.locationHistory())
        let store = makeConversationDetailStore(dataSource: source, sender: nil, userID: "current-user", roomID: "room-a")
        await store.refresh()
        await store.loadTimeline(containing: "location-5")
        #expect(store.messages.first?.roomSequence == 1 && store.messages.last?.roomSequence == 44)
        #expect(await source.messageRequestCount() == 2)
        #expect(store.isBrowsingHistoricalTimeline && !store.canLoadOlderTimeline)
        await store.loadTimeline(containing: "location-4500")
        #expect(store.messages.first?.roomSequence == 4460 && store.messages.last?.roomSequence == 4539)
        #expect(store.timeline.count == 80 && store.canLoadOlderTimeline)
        #expect(await source.messageRequestCount() == 3)
        await store.returnToLatestTimeline()
        #expect(store.messages.last?.roomSequence == 5000 && !store.isBrowsingHistoricalTimeline)
    }

    @Test("a later navigation owns the window even when the old read ignores cancellation")
    func supersededTimelineLocation() async {
        let source = ConversationDataSourceFake(summaries: [], messages: Self.locationHistory())
        let gate = ListWindowReadGate()
        let store = makeConversationDetailStore(dataSource: GatedTimelineLocations(source: source, gate: gate), sender: nil, userID: "current-user", roomID: "room-a")
        await store.refresh()
        await gate.arm()
        let old = Task { await store.loadTimeline(containing: "location-5") }
        await gate.waitForRead()
        await store.loadTimeline(containing: "location-4500")
        let current = store.timeline
        await gate.release()
        await old.value
        #expect(store.timeline == current && store.messages.contains { $0.id == "location-4500" })
        await store.refresh()
        #expect(store.timeline == current)
    }

    @Test("refresh during location is deferred, and cancellation releases the location owner")
    func refreshDuringTimelineLocation() async {
        let source = ConversationDataSourceFake(summaries: [], messages: Self.locationHistory())
        let gate = ListWindowReadGate()
        let store = makeConversationDetailStore(dataSource: GatedTimelineLocations(source: source, gate: gate), sender: nil, userID: "current-user", roomID: "room-a")
        await store.refresh()
        await gate.arm()
        let locating = Task { await store.loadTimeline(containing: "location-500") }
        await gate.waitForRead()
        await store.refresh()
        #expect(await source.messageRequestCount() == 2)
        await gate.release()
        await locating.value
        #expect(await source.messageRequestCount() == 3)
        #expect(store.messages.first?.roomSequence == 460 && store.messages.last?.roomSequence == 539)
        let current = store.timeline
        await gate.arm()
        let cancelled = Task { await store.loadTimeline(containing: "location-5") }
        await gate.waitForRead()
        cancelled.cancel()
        await gate.release()
        await cancelled.value
        #expect(store.timeline == current && store.messageActionFeedback == nil)
        await store.loadTimeline(containing: "location-4500")
        #expect(store.messages.first?.roomSequence == 4460)
    }

    @Test("missing and withdrawn search results retain the current window with explicit feedback")
    func unavailableTimelineLocation() async {
        let history = Self.locationHistory()
        let source = ConversationDataSourceFake(summaries: [], messages: history)
        let store = makeConversationDetailStore(dataSource: source, sender: nil, userID: "current-user", roomID: "room-a")
        await store.refresh()
        let current = store.timeline
        await store.loadTimeline(containing: "missing")
        #expect(store.timeline == current && store.messageActionFeedback != nil)
        let withdrawn = ConversationMessageItem(id: "withdrawn", roomSequence: 1, revision: 2, text: "", createdAt: .now, isOutgoing: false, isWithdrawn: true)
        let other = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: [withdrawn]), sender: nil, userID: "current-user", roomID: "room-a")
        await other.loadTimeline(containing: "withdrawn")
        #expect(other.state == .failed && other.messageActionFeedback != nil)
    }

    @Test("production SQLite and App rendering directly locate mixed history beyond 800 items")
    func productionTimelineLocation() async throws {
        let user = UserID(uuid: UUID()), room = RoomID(uuid: UUID())
        let directory = FileManager.default.temporaryDirectory.appending(path: "app-timeline-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = try await LocalStoreBootstrapper(bindingStore: RuntimeInstallationBindingStoreFake()).open(databaseURL: directory.appending(path: "local.sqlite"), userID: user)
        func messageID(_ n: Int) -> String { String(format: "00000000-0000-0000-0003-%012d", n) }
        let records: [ClientSyncRecord] = try (1...1_000).map { n in
            let activity = n.isMultiple(of: 5)
            var payload: [String: Any] = ["event_type": activity ? "direct_message_restricted" : "message.accepted", "room_id": room.rawValue, "timeline_sequence": n, "server_created_at_ms": 1_750_000_000_000 + n]
            if !activity {
                payload["message_id"] = messageID(n); payload["room_sequence"] = n; payload["message_revision"] = 1
                payload["sender_user_id"] = user.rawValue; payload["text"] = "message \(n)"
            }
            let encoded = activity ? try testPersonalSyncPayloadData(projectionKind: "timeline_activity", payload) : try testRoomEventPayloadData(payload)
            return try .init(sequence: UInt64(n), sourceEventID: .init(String(format: "00000000-0000-0000-0004-%012d", n)), projectionKind: activity ? "timeline_activity" : "message", payload: encoded)
        }
        let activities = try records.filter { $0.projectionKind == "timeline_activity" }.enumerated().map { index, record in
            try ClientSyncRecord(sequence: UInt64(index + 1), sourceEventID: record.sourceEventID,
                projectionKind: record.projectionKind, payload: record.payload)
        }
        _ = try await local.apply(.init(generation: 1, records: activities, nextSyncToken: .init("location-token"),
            receipt: .init("location-receipt"), hasMore: false, capabilityProfile: "base"))
        let messages = try records.filter { $0.projectionKind == "message" }.map { record in
            try ClientGroupEvent(sourceEventID: record.sourceEventID, roomSequence: record.sequence,
                projectionKind: record.projectionKind, payload: record.payload)
        }
        _ = try await local.applyGroupEventPage(.init(roomID: room, events: messages, nextRoomSequence: 1_000, hasMore: false))
        let store = makeConversationDetailStore(dataSource: GRDBConversationDataSource(localStore: local, requestLatestVisible: { _ in }), sender: nil, userID: user.rawValue, roomID: room.rawValue)
        await store.refresh()
        await store.loadTimeline(containing: messageID(1))
        #expect(store.timeline.map(\.timelineSequence) == (1...40).map(UInt64.init))
        #expect(store.messages.contains { $0.id == messageID(1) })
        await store.loadTimeline(containing: messageID(501))
        #expect(store.timeline.map(\.timelineSequence) == (461...540).map(UInt64.init))
        let historical = store.timeline
        await store.refresh()
        #expect(store.timeline == historical)
        await store.loadOlderTimeline()
        #expect(store.timeline.count == 160 && store.timeline.first?.timelineSequence == 381)
        await store.returnToLatestTimeline()
        #expect(store.timeline.last?.timelineSequence == 1000 && !store.isBrowsingHistoricalTimeline)
        try await local.close()
    }

    @Test("真实消息列表上滚时保留未读，滚回底部后才上报新消息")
    func actualViewportOnlyReadsNewMessagesAfterScrollingBack() async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let rows = Array(Self.locationHistory().prefix(61))
        let source = ConversationDataSourceFake(summaries: [], messages: Array(rows.prefix(60)))
        let reporter = ConversationReadReporterFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(dataSource: source, sender: nil,
            readReceiptReporter: reporter, userID: "current-user", roomID: "room-a")
        await store.refresh()
        let host = UIHostingController(rootView: NavigationStack {
            ConversationDetailView(store: store)
        }.environment(\.scenePhase, .active))
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func collection(in view: UIView) -> UICollectionView? {
            if let collection = view as? UICollectionView, collection.accessibilityIdentifier == "im.message.list" { return collection }
            for child in view.subviews { if let match = collection(in: child) { return match } }
            return nil
        }
        func waitUntil(_ stage: String, _ condition: @MainActor () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await condition()) {
                try #require(ContinuousClock.now < deadline, "等待\(stage)，当前可见位置 \(String(describing: store.visibleRead))，时间线版本 \(store.timelineRevision)")
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await waitUntil("首屏已读") { await reporter.requests().last?.roomSequence == 60 }
        let list = try #require(collection(in: host.view))
        list.delegate?.scrollViewWillBeginDragging?(list)
        list.scrollToItem(at: IndexPath(item: 25, section: 1), at: .centeredVertically, animated: false)
        list.delegate?.scrollViewDidEndDragging?(list, willDecelerate: false)
        try await waitUntil("上滚") { store.visibleRead != nil && store.visibleRead?.messageID != "location-60" }
        await source.replaceMessages(rows)
        await source.setReadCheckpoint(.init(knownHead: 61, appliedRoomSequence: 61, latestMessageSequence: 61))
        await store.refresh()
        try await waitUntil("新消息刷新") { store.visibleRead?.timelineRevision == store.timelineRevision }
        #expect(store.visibleRead?.messageID != "location-61")
        #expect(await reporter.requests().last?.roomSequence == 60)
        list.scrollToItem(at: IndexPath(item: 60, section: 1), at: .bottom, animated: false)
        try await waitUntil("滚回最新") { await reporter.requests().last?.roomSequence == 61 }
    }

    @Test("the actual detail ScrollView moves to the loaded search target")
    func actualTimelineSearchScroll() async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let source = ConversationDataSourceFake(summaries: [], messages: Self.locationHistory())
        let store = makeConversationDetailStore(dataSource: source, sender: nil, userID: "current-user", roomID: "room-a")
        await store.refresh()
        let host = UIHostingController(rootView: NavigationStack { ConversationDetailView(store: store, initiallyFocusedMessageID: "location-4500") })
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func timelineScroll(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, !(scroll is UITextView), scroll.contentSize.height > 2000 { return scroll }
            for child in view.subviews { if let scroll = timelineScroll(in: child) { return scroll } }
            return nil
        }
        var moved = false
        for _ in 0..<250 {
            host.view.layoutIfNeeded()
            if store.messages.first?.roomSequence == 4460, let scroll = timelineScroll(in: host.view) {
                let visibleCenter = (scroll.contentOffset.y + scroll.bounds.height / 2) / scroll.contentSize.height
                if scroll.contentOffset.y > 1000 && (0.35...0.65).contains(visibleCenter) { moved = true; break }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(moved, "The loaded middle target must move the real ScrollView away from its initial top position")
    }

    private static func locationHistory() -> [ConversationMessageItem] {
        (1...5_000).map { ConversationMessageItem(id: "location-\($0)", roomSequence: UInt64($0), revision: 1, text: "history", createdAt: .distantPast, isOutgoing: false, isWithdrawn: false) }
    }

    @Test func detailRefreshesItsLocalProjectionAfterASynchronizedUpdate() async {
        let source = SequencedConversationDataSource()
        let notifier = ProjectionChangeNotifier()
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-a",
            projectionChangeNotifier: notifier
        )
        let initialMessage = ConversationMessageItem(
            id: "message-initial",
            revision: 1,
            text: "同步前消息",
            createdAt: .now,
            isOutgoing: false,
            isWithdrawn: false
        )
        let synchronizedMessage = ConversationMessageItem(
            id: "message-synchronized",
            revision: 1,
            text: "同步后消息",
            createdAt: .now,
            isOutgoing: false,
            isWithdrawn: false
        )

        func waitForMessages(_ expected: [ConversationMessageItem]) async {
            for _ in 0..<1_000 {
                if store.messages == expected { return }
                await Task.yield()
            }
            #expect(store.messages == expected)
        }
        let observer = Task { await store.observeProjectionChanges() }
        await source.waitUntilMessageRequestCount(1)
        await source.completeMessageRequest(at: 0, with: [initialMessage])
        await waitForMessages([initialMessage])
        await notifier.publish()
        await source.waitUntilMessageRequestCount(2)
        await source.completeMessageRequest(at: 1, with: [initialMessage, synchronizedMessage])
        await waitForMessages([initialMessage, synchronizedMessage])
        await notifier.publish()
        await source.waitUntilMessageRequestCount(3)

        #expect(store.messages == [initialMessage, synchronizedMessage])

        await source.completeMessageRequest(at: 2, with: [initialMessage, synchronizedMessage])
        await Task.yield()
        observer.cancel()
        await observer.value
    }

    @Test func messageRefreshPreservesOnlyOpaqueAttachmentReferences() async throws {
        let reference = MediaReference(mediaID: try .init("00000000-0000-0000-0000-000000000501"))
        let message = ConversationMessageItem(
            id: "message-with-attachment",
            revision: 1,
            text: "附件说明",
            media: [reference],
            mediaPresentations: [try testPresentation(for: reference)],
            createdAt: .now,
            isOutgoing: false,
            isWithdrawn: false
        )
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-a"
        )

        await store.refresh()

        #expect(store.messages == [message])
        #expect(store.messages.first?.media == [reference])
    }

    @Test func mediaDownloadRevalidatesThroughInjectedBoundaryBeforeExposingLocalShareFile() async throws {
        let reference = MediaReference(mediaID: try .init("00000000-0000-0000-0000-000000000511"))
        let message = ConversationMessageItem(
            id: "message-with-download",
            revision: 1,
            text: "附件说明",
            media: [reference],
            mediaPresentations: [try testPresentation(for: reference)],
            createdAt: .now,
            isOutgoing: false,
            isWithdrawn: false
        )
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        let downloaded = DownloadedConversationMedia(
            mediaID: reference.mediaID,
            fileURL: URL(fileURLWithPath: "/tmp/opaque-local-media")
        )
        let downloader = ConversationMediaDownloaderFake(result: .success(downloaded))
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-a",
            mediaDownloader: downloader
        )
        await store.refresh()

        await store.downloadMedia(reference, from: message)

        #expect(await downloader.requests() == [reference])
        #expect(await downloader.lastMessageLocation == (try MediaMessageLocation(roomID: .init("room-a"), messageID: .init(message.id))))
        #expect(store.mediaDownloadState(for: reference) == .downloaded(downloaded))
        #expect(store.messageActionFeedback == nil)
    }

    @Test func mediaDownloadFailureDoesNotExposeAFileToTheMessageView() async throws {
        let reference = MediaReference(mediaID: try .init("00000000-0000-0000-0000-000000000512"))
        let message = ConversationMessageItem(
            id: "message-download-failure",
            revision: 1,
            text: "附件说明",
            media: [reference],
            mediaPresentations: [try testPresentation(for: reference)],
            createdAt: .now,
            isOutgoing: false,
            isWithdrawn: false
        )
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        let downloader = ConversationMediaDownloaderFake(result: .failure)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-a",
            mediaDownloader: downloader
        )
        await store.refresh()

        await store.downloadMedia(reference, from: message)

        #expect(store.mediaDownloadState(for: reference) == .failed)
        #expect(store.messageActionFeedback == ResourceFailure.message(ConversationMediaDownloadFailure.failed))
    }

    @Test func refreshedRedactionInvalidatesEveryAttachmentFromTheFormerMessage() async throws {
        let firstReference = MediaReference(mediaID: try .init("00000000-0000-0000-0000-000000000513"))
        let secondReference = MediaReference(mediaID: try .init("00000000-0000-0000-0000-000000000514"))
        let visible = ConversationMessageItem(
            id: UUID().uuidString,
            revision: 1,
            text: "带有两个附件的消息",
            media: [firstReference, secondReference],
            mediaPresentations: [try testPresentation(for: firstReference), try testPresentation(for: secondReference)],
            createdAt: .now,
            isOutgoing: false,
            isWithdrawn: false
        )
        let redacted = ConversationMessageItem(
            id: visible.id,
            revision: 2,
            text: "消息已撤回",
            createdAt: visible.createdAt,
            isOutgoing: false,
            isWithdrawn: true
        )
        let source = SequencedConversationDataSource()
        let downloader = ConversationMediaCacheDiscardingFake()
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: UUID().uuidString,
            mediaDownloader: downloader
        )

        let initialRefresh = Task { await store.refresh() }
        await source.waitUntilMessageRequestCount(1)
        await source.completeMessageRequest(at: 0, with: [visible])
        await initialRefresh.value

        let redactionRefresh = Task { await store.refresh() }
        await source.waitUntilMessageRequestCount(2)
        await source.completeMessageRequest(at: 1, with: [redacted])
        await redactionRefresh.value

        #expect(store.messages == [redacted])
        #expect(await downloader.discardedReferences() == [firstReference, secondReference])
    }

    @Test func cancelledPageDoesNotOfferCommittedDraftForResend() async {
        let sender = SuspendingConversationSender(result: .queuedForRetry)
        let tracked = TrackedSender(base: sender)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: tracked, userID: "current-user", roomID: "room-a")
        store.composer.draft = "这条消息已经入队"
        let sending = Task { await store.sendDraft() }
        await sender.waitUntilSending()
        sending.cancel()
        await sender.complete()
        await sending.value
        #expect(store.composer.draft.isEmpty)
        #expect(store.composer.trackedSendIntentID == tracked.id)
        #expect(await sender.sentMessages().count == 1)
    }

    @Test func oversizedMessagePreservesDraftBeforeEnqueue() async {
        let sender = ConversationSenderFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: sender, userID: "current-user", roomID: "room-a")
        let boundary = String(repeating: "中", count: 1_365) + "a"
        let draft = "  \(boundary)b  "
        store.composer.draft = draft
        await store.sendDraft()
        #expect(store.composer.draft == draft)
        #expect(store.composer.sendFeedback?.contains("4096") == true)
        #expect(await sender.sentMessages().isEmpty)

        store.composer.draft = "  \(boundary)  "
        await store.sendDraft()
        #expect(await sender.sentMessages() == [.init(text: boundary, roomID: "room-a")])
        #expect(store.composer.draft.isEmpty)
    }

    @Test func messageSendClearsDraftAndReportsDurableRetry() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = ConversationSenderFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-a"
        )
        store.composer.draft = "  离线消息  "

        await store.sendDraft()

        #expect(store.composer.draft.isEmpty)
        #expect(store.composer.sendFeedback == "已安全保存，连接恢复后会重试。")
        #expect(await sender.sentMessages() == [.init(text: "离线消息", roomID: "room-a")])
    }

    @Test func fileImportBlocksSendAndPreservesTheImportedDraft() async throws {
        let stager = SuspendingFileImportStager()
        let sender = ConversationSenderFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: sender, userID: "current-user", roomID: "room-a", attachmentStager: stager)
        store.composer.draft = "File description"
        let importing = Task { await store.composer.stageAttachment(from: URL(fileURLWithPath: "/tmp/import.pdf")) }
        await stager.waitUntilStarted()
        await store.sendDraft()
        #expect(await sender.sentMessages().isEmpty)
        #expect(store.composer.draft == "File description")
        await stager.complete()
        #expect(await importing.value)
        #expect(store.composer.attachments.count == 1)
        #expect(store.composer.attachmentImportsInFlight == 0)
        #expect(await stager.discarded == 0)
    }

    @Test func sendRechecksImportAfterWaitingForDraftRestoration() async {
        let stager = SuspendingFileImportStager(suspendsFirstSelection: true)
        let sender = ConversationSenderFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: sender, userID: "current-user", roomID: "room-a", attachmentStager: stager)
        store.composer.draft = "File description"
        let sending = Task { await store.sendDraft() }
        await stager.waitUntilSelectionStarted()
        let importing = Task { await store.composer.stageAttachment(from: URL(fileURLWithPath: "/tmp/import.pdf")) }
        await stager.waitUntilStarted()
        await stager.completeSelection()
        await sending.value
        #expect(await sender.sentMessages().isEmpty)
        #expect(store.composer.draft == "File description")
        #expect(!store.composer.isSending)
        await stager.complete()
        #expect(await importing.value)
        #expect(store.composer.attachments.count == 1)
        #expect(store.composer.attachmentImportsInFlight == 0)
        #expect(await stager.discarded == 0)
    }

    @Test func sendingCapabilityFailurePreservesTimelineAndConfirmedRestriction() async {
        let source = FailingSendingCapabilityDataSource()
        let store = makeConversationDetailStore(dataSource: source, sender: nil,
            userID: "current-user", roomID: "room-a")
        await store.refresh()
        #expect(store.composer.canSendInDirectConversation == false)
        await source.failCapabilityRead()
        await store.refresh()
        #expect(store.state == .loaded)
        #expect(store.composer.canSendInDirectConversation == false)
        #expect(store.composer.availabilityFeedback != nil)
        #expect(store.composer.sendFeedback == nil)
        #expect(store.messageActionFeedback == nil)
    }

    @Test func sendKeepsReplyFrozenDuringMentionResolution() async throws {
        let resolver = CancellationIgnoringConversationPublicIdentityResolver()
        let sender = ConversationSenderFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: sender, userID: "current-user", roomID: "room-group", kind: .group,
            publicIdentityResolver: resolver)
        let reply = ConversationMessageItem(id: UUID().uuidString, revision: 1, text: "Original",
            createdAt: Date(), isOutgoing: false, isWithdrawn: false)
        store.composer.beginReply(to: reply)
        store.composer.draft = "Reply"
        store.composer.mentionHandlesText = "@other_user"
        let sending = Task { await store.sendDraft() }
        await resolver.waitUntilResolving()
        store.composer.cancelReply()
        await resolver.completeResolution()
        await sending.value
        let messages = await sender.sentMessages()
        #expect(messages.count == 1)
        #expect(messages.first?.replyTo?.messageID.rawValue == reply.id)
    }

    @Test func messageSendAllowsOnlyOneDurableSubmissionAtATime() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = SuspendingConversationSender()
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-a"
        )
        store.composer.draft = "只发送一次"

        let firstSubmission = Task { await store.sendDraft() }
        await sender.waitUntilSending()
        await store.sendDraft()

        #expect(store.composer.isSending)
        #expect(await sender.sentMessages() == [.init(text: "只发送一次", roomID: "room-a")])
        await sender.complete()
        await firstSubmission.value

        #expect(!store.composer.isSending)
        #expect(store.composer.draft.isEmpty)
    }

    @Test("saving a message preserves text edited while the keyboard stays active",
          arguments: [ConversationSendOutcome.accepted, .queuedForRetry], ["下一条消息", "原消息"])
    func messageSendPreservesNewDraft(outcome: ConversationSendOutcome, nextDraft: String) async {
        let sender = SuspendingConversationSender(result: outcome)
        let store = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: sender, userID: "current-user", roomID: "room-a")
        store.composer.draft = "原消息"
        let sending = Task { await store.sendDraft() }
        await sender.waitUntilSending()
        // Clearing and retyping the same text is also a new draft.
        store.composer.draft = ""
        store.composer.draft = nextDraft
        await sender.complete()
        await sending.value
        #expect(store.composer.draft == nextDraft)
        #expect(await sender.sentMessages() == [.init(text: "原消息", roomID: "room-a")])
        #expect(!store.composer.isSending)
    }

    @Test func messageSendIgnoresLateSuccessAfterCancellation() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = SuspendingConversationSender()
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-a"
        )
        store.composer.draft = "保留草稿"

        let submission = Task { await store.sendDraft() }
        await sender.waitUntilSending()
        submission.cancel()
        await sender.complete()
        await submission.value

        #expect(!store.composer.isSending)
        #expect(store.composer.draft == "保留草稿")
        #expect(store.composer.sendFeedback == nil)
    }

    @Test("message send keeps the draft and explains a policy rejection", arguments: [
        ("RATE_LIMITED", "发送失败：发送频率已达上限，请稍后再试。", "稍后再发"),
        ("FORBIDDEN", "当前无法向此会话发送消息。", "陌生消息"),
    ])
    func messageSendKeepsDraftAndExplainsFeedback(
        code: String, feedback: String, draft: String
    ) async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = ConversationSenderFake(result: .rejected(code: code))
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-a"
        )
        store.composer.draft = draft

        await store.sendDraft()

        #expect(store.composer.draft == draft)
        #expect(store.composer.sendFeedback == feedback)
        #expect(await sender.sentMessages() == [.init(text: draft, roomID: "room-a")])
    }

    @Test func attachmentOnlyMessageFreezesIntentAndTransfersFileOwnership() async throws {
        let staged = StagedConversationAttachment(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000601")!,
            displayName: "diagram.png",
            contentType: "image/png",
            byteCount: 42
        )
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = ConversationSenderFake(result: .queuedForRetry)
        let stager = ConversationAttachmentStagerFake(result: .success(staged))
        let uploader = ConversationResourceSenderFake(result: .success(()))
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-a",
            attachmentStager: stager,
            resourceSender: uploader
        )

        await store.composer.stageAttachment(from: URL(fileURLWithPath: "/tmp/imported-diagram.png"))
        await store.sendDraft()

        #expect(await uploader.uploadedAttachments() == [staged])
        #expect(await sender.sentMessages().isEmpty)
        #expect(await uploader.frozenRooms() == [try RoomID("room-a")])
        #expect(await stager.discardedAttachments().isEmpty)
        #expect(store.composer.attachments.isEmpty)
        #expect(store.composer.sendFeedback == nil)
    }

    @Test(arguments: [false, true])
    func failedResourceIntentRetainsTheDraftAndFiles(senderUnavailable: Bool) async {
        let staged = StagedConversationAttachment(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000611")!,
            displayName: "document.pdf",
            contentType: "application/pdf",
            byteCount: 42
        )
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = ConversationSenderFake(result: .accepted)
        let stager = ConversationAttachmentStagerFake(result: .success(staged))
        let uploader = ConversationResourceSenderFake(result: .failure(AttachmentUploadFailure.failed))
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-a",
            attachmentStager: stager,
            resourceSender: senderUnavailable ? nil : uploader
        )
        store.composer.draft = "附件说明"

        await store.composer.stageAttachment(from: URL(fileURLWithPath: "/tmp/imported-document.pdf"))
        await store.sendDraft()

        #expect(await sender.sentMessages().isEmpty)
        #expect(store.composer.draft == "附件说明")
        #expect(store.composer.attachments.count == 1)
        #expect(store.composer.attachments.first?.state == .staged)
        #expect(store.composer.sendFeedback == (senderUnavailable ? "附件发送暂不可用。" : "无法保存待发送消息。"))
        #expect(await uploader.uploadedAttachments() == (senderUnavailable ? [] : [staged]))
        #expect(await stager.discardedAttachments().isEmpty)
    }

    @Test func invalidMentionDoesNotUploadOrScanStagedAttachments() async throws {
        let staged = StagedConversationAttachment(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000612")!,
            displayName: "document.pdf",
            contentType: "application/pdf",
            byteCount: 42
        )
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = ConversationSenderFake(result: .accepted)
        let stager = ConversationAttachmentStagerFake(result: .success(staged))
        let uploader = ConversationResourceSenderFake(result: .success(()))
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            attachmentStager: stager,
            resourceSender: uploader
        )
        store.composer.draft = "附件说明"
        store.composer.mentionHandlesText = "@member_a"

        await store.composer.stageAttachment(from: URL(fileURLWithPath: "/tmp/imported-document.pdf"))
        await store.sendDraft()

        #expect(await uploader.uploadedAttachments().isEmpty)
        #expect(await sender.sentMessages().isEmpty)
        #expect(store.composer.attachments.count == 1)
        #expect(store.composer.draft == "附件说明")
        #expect(store.composer.mentionHandlesText == "@member_a")
        #expect(store.composer.sendFeedback == "身份目录暂不可用，无法解析提及对象。")
        #expect(await stager.discardedAttachments().isEmpty)
    }

    @Test func groupMessageResolvesPublicHandlesAndSendsBoundedMentionTargets() async throws {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = ConversationSenderFake(result: .accepted)
        let resolver = ConversationPublicIdentityResolverFake(values: ["member_a": "member-a"])
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            publicIdentityResolver: resolver
        )
        store.composer.draft = "请关注"
        store.composer.mentionHandlesText = "@member_a, @all"
        let expectedMentions: [MentionTarget] = [.user(try .init("member-a")), .everyone]

        await store.sendDraft()

        #expect(await sender.sentMessages() == [
            .init(text: "请关注", roomID: "room-group", mentions: expectedMentions)
        ])
        #expect(store.composer.mentionHandlesText.isEmpty)
        #expect(store.composer.sendFeedback == nil)
    }

    @Test func groupMessageSendsEveryoneMentionWhenTheIdentityDirectoryIsUnavailable() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = ConversationSenderFake(result: .accepted)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-group",
            kind: .group
        )
        store.composer.draft = "全体注意"
        store.composer.mentionHandlesText = "@all"

        await store.sendDraft()

        #expect(await sender.sentMessages() == [
            .init(text: "全体注意", roomID: "room-group", mentions: [.everyone])
        ])
        #expect(store.composer.mentionHandlesText.isEmpty)
        #expect(store.composer.sendFeedback == nil)
    }

    @Test func groupMessageDoesNotSendDuplicateMentionTargets() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let sender = ConversationSenderFake(result: .accepted)
        let resolver = ConversationPublicIdentityResolverFake(values: ["member_a": "member-a"])
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: sender,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            publicIdentityResolver: resolver
        )
        store.composer.draft = "请关注"
        store.composer.mentionHandlesText = "@member_a, @member_a"

        await store.sendDraft()

        #expect(await sender.sentMessages().isEmpty)
        #expect(store.composer.draft == "请关注")
        #expect(store.composer.sendFeedback == "提及对象不能重复。")
    }

    @Test func attachmentStagerImportsABorrowableOriginalAndCleanupNeverDeletesTheCallerSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "original-copy-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "imported-note.txt")
        try Data("private attachment bytes".utf8).write(to: source)
        let fixture = try await OriginalResourceTestFixture(root: root)
        let staged = try await fixture.stager.stageImportedFile(at: source, purpose: .messageDraft(.init(uuid: UUID())))
        let lease = try await fixture.stager.borrow(.selection(staged.localAssetID))
        let file = lease.fileURL
        #expect(file != source && file.deletingLastPathComponent().lastPathComponent == "files")
        #expect(try Data(contentsOf: file) == Data(contentsOf: source))
        #expect(staged.displayName == "imported-note.txt")
        #expect(staged.byteCount == Int64("private attachment bytes".utf8.count))
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try fixture.scope.resourceFilesDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        await fixture.stager.discard(staged)
        #expect(try await fixture.resources.planCleanup().fileIDs.isEmpty)
        await lease.release()
        let plan = try await fixture.resources.planCleanup()
        #expect(try await fixture.resources.commitCleanup(plan).deletedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: source.path))
        try await fixture.close()
    }

    @Test func resourceMaintenanceNeverDeletesUnownedImports() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "original-unowned-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let callerFile = root.appending(path: "keep.txt"), unrelated = root.appending(path: "not-a-managed-partial")
        try Data("keep".utf8).write(to: callerFile); try Data("external".utf8).write(to: unrelated)
        let fixture = try await OriginalResourceTestFixture(root: root)
        try await fixture.resources.maintainCache()
        #expect(FileManager.default.fileExists(atPath: callerFile.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        try await fixture.close()
    }

    @Test func originalAdmissionUsesTheSharedPhysicalBudgetAndNeverEvictsAnActiveDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "original-budget-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oversized = root.appending(path: "oversized.bin"), first = root.appending(path: "first.bin"), second = root.appending(path: "second.bin")
        try Data(repeating: 1, count: 9).write(to: oversized)
        try Data(repeating: 2, count: 6).write(to: first); try Data(repeating: 3, count: 6).write(to: second)
        let facts = try first.resourceValues(forKeys: [.totalFileAllocatedSizeKey,.fileAllocatedSizeKey])
        let allocation = Int64(try #require(facts.totalFileAllocatedSize ?? facts.fileAllocatedSize))
        let fixture = try await OriginalResourceTestFixture(root: root, policy: .init(maximumFileBytes: 8, maximumFileCount: 2), byteBudget: max(allocation,6) + 5)
        await #expect(throws: ConversationAttachmentStagingError.fileTooLarge) { try await fixture.stager.stageImportedFile(at: oversized, purpose: .messageDraft(.init(uuid: UUID()))) }
        let staged = try await fixture.stager.stageImportedFile(at: first, purpose: .messageDraft(.init(uuid: UUID())))
        await #expect(throws: ConversationAttachmentStagingError.stagingQuotaExceeded) { try await fixture.stager.stageImportedFile(at: second, purpose: .messageDraft(.init(uuid: UUID()))) }
        #expect(try await fixture.read(.selection(staged.localAssetID)) == Data(repeating: 2, count: 6))
        #expect(try await fixture.resources.storageSnapshot().files.count == 1)
        try await fixture.close()
    }

    @Test func foregroundMediaDownloaderUsesFreshAuthorizedTransferAndOpaqueCacheFilename() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("media-cache-" + UUID().uuidString, isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }
        // Media IDs are deliberately URL-path-safe. The cache name must still
        // be opaque rather than exposing even a valid identifier.
        let reference = MediaReference(mediaID: try .init("media-identifier-must-not-be-a-path"))
        let target = try ClientMediaTransferTarget(downloadPlan: .init(mode: .httpGet,
            url: #require(URL(string: "https://media.invalid/object")), expiresAt: .distantFuture,
            expectedByteCount: 4, checksum: .init(value: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a")))
        let resolver = MediaDownloadTargetResolverFake(target: target)
        let transfer = MediaByteTransferFake(downloadedData: Data([1, 2, 3, 4]))
        let client = ClientMediaDownloadService(targetResolver: resolver, byteTransfer: transfer)
        let downloader = try await makeResourceMediaTestDownloader(
            downloader: client,
            directory: root
        )

        let downloaded = try await downloader.download(reference)

        #expect(await resolver.requests() == [reference.mediaID])
        let stableTemporary = try #require(await transfer.downloadDestinations().first)
        #expect(stableTemporary.deletingLastPathComponent().lastPathComponent == "transfers")
        #expect(UUID(uuidString: stableTemporary.lastPathComponent) != nil)
        #expect(!stableTemporary.lastPathComponent.contains(reference.mediaID.rawValue))
        #expect(try Data(contentsOf: downloaded.fileURL) == Data([1, 2, 3, 4]))
        #expect(!downloaded.fileURL.lastPathComponent.contains(reference.mediaID.rawValue))
        #expect(downloaded.fileURL.deletingLastPathComponent().lastPathComponent == "files")

        try Data([9, 9, 9, 9]).write(to: downloaded.fileURL)
        let replaced = try await downloader.download(reference)
        #expect(replaced.fileURL != downloaded.fileURL)
        // Stale files are retired by an independent, coalesced sweep.
        try await downloader.performMaintenance()
        #expect(!fileManager.fileExists(atPath: downloaded.fileURL.path))
        #expect(try Data(contentsOf: replaced.fileURL) == Data([1, 2, 3, 4]))
        #expect(await transfer.downloadDestinations().count == 2)
        #expect(!fileManager.fileExists(atPath: stableTemporary.path))
        try await downloader.close()
    }

    @Test func resourceMaintenanceDoesNotDeleteUnownedFiles() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("media-cache-cleanup-" + UUID().uuidString, isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }
        let target = try ClientMediaTransferTarget(downloadPlan: .init(mode: .httpGet,
            url: #require(URL(string: "https://media.invalid/object")), expiresAt: .distantFuture,
            expectedByteCount: 0, checksum: .init(value: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")))
        let downloader = try await makeResourceMediaTestDownloader(
            downloader: .init(
                targetResolver: MediaDownloadTargetResolverFake(target: target),
                byteTransfer: MediaByteTransferFake(downloadedData: Data())
            ),
            directory: root
        )
        let orphan = root.appendingPathComponent(".interrupted.partial", isDirectory: false)
        let retained = root.appendingPathComponent("existing.media", isDirectory: false)
        try Data("partial".utf8).write(to: orphan)
        try Data("retained".utf8).write(to: retained)

        try await downloader.performMaintenance()

        #expect(fileManager.fileExists(atPath: orphan.path))
        #expect(fileManager.fileExists(atPath: retained.path))
        try await downloader.close()
    }

    @Test func resourceMediaSharesOnePhysicalFileAcrossEquivalentIdentifiers() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("media-cache-capacity-" + UUID().uuidString, isDirectory: true)
        defer { try? fileManager.removeItem(at: root) }
        let target = try ClientMediaTransferTarget(downloadPlan: .init(mode: .httpGet,
            url: #require(URL(string: "https://media.invalid/object")), expiresAt: .distantFuture,
            expectedByteCount: 4, checksum: .init(value: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a")))
        let downloader = try await makeResourceMediaTestDownloader(
            downloader: .init(
                targetResolver: MediaDownloadTargetResolverFake(target: target),
                byteTransfer: MediaByteTransferFake(downloadedData: Data([1, 2, 3, 4]))
            ),
            directory: root,
            cachePolicy: .init(maximumByteCount: 1_048_576, maximumEntryCount: 1, maximumAge: 3_600)
        )
        let first = try await downloader.download(.init(mediaID: .init("cache-first")))
        let second = try await downloader.download(.init(mediaID: .init("cache-second")))

        #expect(first.fileURL == second.fileURL)
        #expect(fileManager.fileExists(atPath: second.fileURL.path))
        #expect(try fileManager.contentsOfDirectory(at: second.fileURL.deletingLastPathComponent(), includingPropertiesForKeys: nil).count == 1)
        try await downloader.close()
    }

    @Test func messageWithdrawalUsesProjectionRevisionAndRefreshesAfterAcknowledgement() async {
        let message = ConversationMessageItem(
            id: "message-a",
            revision: 4,
            text: "需要撤回",
            createdAt: .now,
            isOutgoing: true,
            isWithdrawn: false
        )
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        let withdrawer = MessageWithdrawerFake(result: .accepted)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            messageWithdrawer: withdrawer,
            userID: "current-user",
            roomID: "room-a"
        )

        await store.withdrawMessage(message)

        #expect(await withdrawer.requests() == [.init(messageID: "message-a", roomID: "room-a", expectedMessageRevision: 4)])
        #expect(await source.messageRequestCount() == 1)
        #expect(store.messageActionFeedback == nil)
    }

    @Test func messageWithdrawalAllowsOnlyOneInFlightActionPerMessage() async throws {
        let message = ConversationMessageItem(
            id: UUID().uuidString,
            revision: 4,
            text: "需要撤回",
            createdAt: .now,
            isOutgoing: true,
            isWithdrawn: false
        )
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        let withdrawer = SuspendingMessageWithdrawer(result: .accepted)
        let pinner = SuspendingGroupMessagePinner()
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            messageWithdrawer: withdrawer,
            groupMessagePinner: pinner,
            userID: "current-user",
            roomID: UUID().uuidString,
            kind: .group
        )

        let firstWithdrawal = Task { await store.withdrawMessage(message) }
        await withdrawer.waitUntilRequested()
        await store.withdrawMessage(message)
        await store.groupManagement.pinInGroup(message)

        #expect(store.isMessageActionInFlight(message))
        #expect(!store.canWithdrawMessage(message))
        #expect(!store.canEditMessage(message))
        #expect(await withdrawer.requests().count == 1)
        #expect(await pinner.requestCount == 0)

        await withdrawer.complete()
        await firstWithdrawal.value

        #expect(!store.isMessageActionInFlight(message))
        #expect(await withdrawer.requests().count == 1)

        let pin = Task { await store.groupManagement.pinInGroup(message) }
        await pinner.waitUntilRequested()
        await store.withdrawMessage(message)
        #expect(!store.canWithdrawMessage(message))
        #expect(!store.canEditMessage(message))
        #expect(await withdrawer.requests().count == 1)
        await pinner.complete()
        await pin.value
        #expect(!store.isMessageActionInFlight(message))
        #expect(try #require(store.groupManagement.pendingPinBaseline).messageID == MessageID(message.id))
    }

    @Test func messageWithdrawalIsNotAvailableForIncomingOrWithdrawnMessages() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let withdrawer = MessageWithdrawerFake(result: .accepted)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            messageWithdrawer: withdrawer,
            userID: "current-user",
            roomID: "room-a"
        )
        let incoming = ConversationMessageItem(id: "message-in", revision: 1, text: "收到", createdAt: .now, isOutgoing: false, isWithdrawn: false)
        let withdrawn = ConversationMessageItem(id: "message-old", revision: 2, text: "消息已撤回", createdAt: .now, isOutgoing: true, isWithdrawn: true)

        await store.withdrawMessage(incoming)
        await store.withdrawMessage(withdrawn)

        #expect(!store.canWithdrawMessage(incoming))
        #expect(!store.canWithdrawMessage(withdrawn))
        #expect(await withdrawer.requests().isEmpty)
    }

    @Test func messageEditUsesProjectionRevisionAndRefreshesAfterAcknowledgement() async {
        let message = ConversationMessageItem(id: "message-a", revision: 5, text: "原文", createdAt: .now, isOutgoing: true, isWithdrawn: false)
        let source = ConversationDataSourceFake(summaries: [], messages: [message])
        let editor = MessageEditorFake(result: .accepted)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            messageEditor: editor,
            userID: "current-user",
            roomID: "room-a"
        )

        let shouldDismissEditor = await store.editMessage(message, text: "  新文本  ")

        #expect(shouldDismissEditor)
        #expect(await editor.requests() == [.init(messageID: "message-a", roomID: "room-a", expectedMessageRevision: 5, text: "新文本")])
        #expect(await source.messageRequestCount() == 1)
        #expect(store.messageActionFeedback == nil)
    }

    @Test func oversizedMessageEditKeepsEditorOpenBeforeEnqueue() async {
        let message = ConversationMessageItem(id: "message-a", revision: 5, text: "原文", createdAt: .now, isOutgoing: true, isWithdrawn: false)
        let editor = MessageEditorFake(result: .accepted)
        let store = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: [message]),
            sender: nil, messageEditor: editor, userID: "current-user", roomID: "room-a")
        let shouldDismiss = await store.editMessage(message, text: String(repeating: "中", count: 1_366))
        #expect(!shouldDismiss)
        #expect(await editor.requests().isEmpty)
        #expect(store.messageActionFeedback?.contains("4096") == true)
    }

    @Test func messageEditKeepsEditorOpenAfterTerminalRejection() async {
        let message = ConversationMessageItem(id: "message-a", revision: 5, text: "原文", createdAt: .now, isOutgoing: true, isWithdrawn: false)
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let editor = MessageEditorFake(result: .rejected(code: "REVISION_CONFLICT"))
        let store = makeConversationDetailStore(dataSource: source, sender: nil, messageEditor: editor, userID: "current-user", roomID: "room-a")

        let shouldDismissEditor = await store.editMessage(message, text: "新文本")

        #expect(!shouldDismissEditor)
        #expect(await editor.requests().count == 1)
        #expect(store.messageActionFeedback == "这条消息已更新，请查看最新内容后再编辑。")
    }

    @Test func messageMutationUnknownKeepsSavedDraftAndRequiresExplicitContinuation() async throws {
        let f=try AppMessageWorkFixture();defer { f.remove() }
        let messageID=MessageID(uuid:UUID())
        let id=try await f.mutation.enqueueEdit(roomID:f.room,messageID:messageID,expectedRevision:1,text:"已保存草稿")
        let work=try #require(try await f.store.operationWork(id:id))
        let claim=try await f.claim(work)
        try await f.store.deferOperationWork(claim,until:Date(),code:"RESPONSE_LOST",scheduling:.needsAttention)
        let message=ConversationMessageItem(id:messageID.rawValue,revision:1,text:"原文",createdAt:.now,isOutgoing:true,isWithdrawn:false)
        let detail=makeConversationDetailStore(dataSource:ConversationDataSourceFake(summaries:[],messages:[]),sender:nil,messageEditor:OperationMessageEditor(service:f.mutation),userID:f.account.rawValue,roomID:f.room.rawValue)
        let observer=Task { await detail.observeMessageMutations() }
        let deadline=ContinuousClock.now + .seconds(3)
        while detail.messageMutations.isEmpty { try #require(ContinuousClock.now<deadline);await Task.yield() }
        #expect(!(await detail.editMessage(message,text:"修改后的草稿")))
        #expect(detail.messageActionFeedback?.contains("尚未确认") == true)
        #expect(try await f.store.operationWork(id:id)?.scheduling == .needsAttention)
        guard case .edit(let frozen)=try await f.store.messageMutationPayload(workID:id) else { Issue.record("missing draft");return }
        #expect(frozen.text == "已保存草稿")
        observer.cancel();await observer.value
        #expect(try await f.store.operationWork(id:id)?.scheduling == .needsAttention)
        let secondObserver=Task { await detail.observeMessageMutations() }
        await detail.resumeMessageMutation(id)
        #expect(try await f.store.operationWork(id:id)?.nextAction == .reconcile)
        #expect(try await f.store.messageMutationPayload(workID:id) == .edit(frozen))
        #expect(await f.remote.calls == 0)
        secondObserver.cancel();await secondObserver.value
        try await f.store.close()
    }

    @Test func readSyncRequiresExplicitUserContinuation() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path:"read-sync-ui-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:directory) }
        let user = UserID(uuid:UUID()), room = RoomID(uuid:UUID())
        let local = try GRDBLocalSyncStore(databaseURL:directory.appending(path:"state.sqlite"),installationBinding:.init(value:UUID()),userID:user)
        let service = ReadReceiptOperationService(accountID:user,store:local,client:ReadSyncAttentionClient())
        _ = try await service.enqueue(roomID:room,readThrough:3)
        _ = try await local.prepareNextReadReceiptIntent(accountID:user)
        let first = try #require(try await local.dueOperationWork(now:.now,kinds:[.readReceipt]).first)
        for _ in 0..<2 {
            let work = try #require(try await local.operationWork(id:first.id))
            guard case .claimed(let claim) = try await local.claimOperationWork(id:work.id,ownerID:UUID(),action:work.nextAction,now:work.nextActionAt) else { Issue.record("expected claim"); return }
            try await service.execute(claim)
        }
        let reporter = OperationConversationReadReporter(service:service)
        let detail = makeConversationDetailStore(dataSource:ConversationDataSourceFake(summaries:[],messages:[]),sender:nil,readReceiptReporter:reporter,userID:user.rawValue,roomID:room.rawValue)
        let observation = Task { await detail.observeReadSync() }
        let deadline = ContinuousClock.now + .seconds(3)
        while !detail.readSyncNeedsAttention { try #require(ContinuousClock.now < deadline); await Task.yield() }
        _ = try await reporter.recordReadThrough(roomID:room.rawValue,roomSequence:8)
        await detail.refresh()
        #expect(try await local.operationWork(id:first.id)?.scheduling == .needsAttention)
        #expect(try await local.roomReadWatermark(roomID:room) == 8)
        await detail.resumeReadSync()
        while detail.readSyncNeedsAttention { try #require(ContinuousClock.now < deadline); await Task.yield() }
        #expect(try await local.operationWork(id:first.id)?.nextAction == .reconcile)
        observation.cancel(); await observation.value
        try await local.close()
    }

    @Test func visibleMessageReportsTheNewestVisibleRoomSequence() async throws {
        let source = ConversationDataSourceFake(summaries: [], messages: [
            .init(id: "message-a", roomSequence: 4, revision: 1, text: "较早", createdAt: .now, isOutgoing: false, isWithdrawn: false),
            .init(id: "message-b", roomSequence: 9, revision: 1, text: "最新", createdAt: .now, isOutgoing: true, isWithdrawn: false)
        ])
        let reporter = ConversationReadReporterFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(dataSource: source, sender: nil, readReceiptReporter: reporter, userID: "current-user", roomID: "room-a")

        await store.refresh()
        await store.reportVisibleMessage(.init(roomID: store.roomID, timelineRevision: store.timelineRevision, messageID: "message-b"))

        #expect(store.state == .loaded)
        #expect(await reporter.requests() == [.init(roomID: "room-a", roomSequence: 9)])
    }

    @Test func roomEntryAdvancesTheReadLineToTheKnownHeadBeyondTheLastMessage() async {
        // 看到了最后一条消息后，允许跨过其后的纯元数据事件。
        let source = ConversationDataSourceFake(summaries: [], messages: [
            .init(id: "message-a", roomSequence: 10, revision: 1, text: "最新消息", createdAt: .now, isOutgoing: false, isWithdrawn: false)
        ])
        await source.setReadCheckpoint(.init(knownHead: 11, appliedRoomSequence: 11, latestMessageSequence: 10))
        let reporter = ConversationReadReporterFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(dataSource: source, sender: nil, readReceiptReporter: reporter, userID: "current-user", roomID: "room-a")

        await store.refresh()
        #expect(await reporter.requests().isEmpty)
        await store.reportVisibleMessage(.init(roomID: store.roomID, timelineRevision: store.timelineRevision, messageID: "message-a"))
        #expect(await reporter.requests() == [.init(roomID: "room-a", roomSequence: 11)])

        let revision = store.timelineRevision
        await source.setReadCheckpoint(.init(knownHead: 12, appliedRoomSequence: 12, latestMessageSequence: 10))
        await store.refresh(scopes: .conversationTimeline)
        #expect(store.timelineRevision == revision)
        await source.setReadCheckpoint(.init(knownHead: 13, appliedRoomSequence: 13, latestMessageSequence: 10))
        await store.refresh(scopes: .conversationMetadata)
        #expect(store.timelineRevision == revision)
        #expect(await reporter.requests().map(\.roomSequence) == [11, 12, 13])
    }

    @Test func roomEntryOnlyAdvancesToWhatTheDeviceAlreadyApplied() async {
        // 本地还落后于房间头（还有没收到的事件）：只上报真实已应用位置，不虚报。
        let source = ConversationDataSourceFake(summaries: [], messages: [
            .init(id: "message-a", roomSequence: 10, revision: 1, text: "最新消息", createdAt: .now, isOutgoing: false, isWithdrawn: false)
        ])
        await source.setReadCheckpoint(.init(knownHead: 14, appliedRoomSequence: 12, latestMessageSequence: 10))
        let reporter = ConversationReadReporterFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(dataSource: source, sender: nil, readReceiptReporter: reporter, userID: "current-user", roomID: "room-a")

        await store.refresh()
        #expect(await reporter.requests().isEmpty)
        await store.reportVisibleMessage(.init(roomID: store.roomID, timelineRevision: store.timelineRevision, messageID: "message-a"))
        #expect(await reporter.requests() == [.init(roomID: "room-a", roomSequence: 12)])
    }

    @Test func emptyWindowNeverAdvancesToAnAppliedSequence() async {

        let source = ConversationDataSourceFake(summaries: [], messages: [])
        await source.setReadCheckpoint(.init(knownHead: nil, appliedRoomSequence: 6))
        let reporter = ConversationReadReporterFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(dataSource: source, sender: nil, readReceiptReporter: reporter, userID: "current-user", roomID: "room-a")

        await store.refresh()
        #expect(await reporter.requests().isEmpty)
        await store.reportVisibleMessage(.init(roomID: store.roomID, timelineRevision: store.timelineRevision, messageID: "message-a"))
        #expect(await reporter.requests().isEmpty)
    }

    @Test func readingHistoryRequiresAVisibleTailInTheCurrentForegroundWindow() async {
        let rows = [40, 60, 61].map { sequence in
            ConversationMessageItem(id: "m-\(sequence)", roomSequence: UInt64(sequence), revision: 1,
                                    text: "阅读", createdAt: .now, isOutgoing: false, isWithdrawn: false)
        }
        let source = ConversationDataSourceFake(summaries: [], messages: Array(rows.prefix(2)))
        let reporter = ConversationReadReporterFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(dataSource: source, sender: nil, readReceiptReporter: reporter, userID: "current-user", roomID: "room-a")
        await store.refresh()
        let previous = store.timelineRevision
        await store.reportVisibleMessage(.init(roomID: store.roomID, timelineRevision: previous, messageID: "m-40"))
        await source.setReadCheckpoint(.init(knownHead: 61, appliedRoomSequence: 61, latestMessageSequence: 61))
        await store.reportVisibleMessage(.init(roomID: store.roomID, timelineRevision: previous, messageID: "m-60"))
        #expect(await reporter.requests().map(\.roomSequence) == [40, 60])
        await source.replaceMessages(rows)
        await store.refresh()
        await store.reportVisibleMessage(.init(roomID: store.roomID, timelineRevision: previous, messageID: "m-61"))
        await store.reportVisibleMessage(.init(roomID: "other", timelineRevision: store.timelineRevision, messageID: "m-61"))
        await store.reportVisibleMessage(.init(roomID: store.roomID, timelineRevision: store.timelineRevision, messageID: "m-40"))
        #expect(await reporter.requests().map(\.roomSequence) == [40, 60])
        let tail = VisibleConversationMessage(roomID: store.roomID, timelineRevision: store.timelineRevision, messageID: "m-61")
        await source.pauseHistoryRead()
        let inFlight = Task { await store.reportVisibleMessage(tail) }
        await source.waitForHistoryRead()
        store.stopReportingVisibleMessages()
        await source.resumeHistoryRead()
        await inFlight.value
        #expect(await reporter.requests().map(\.roomSequence) == [40, 60])
        await store.reportVisibleMessage(tail)
        #expect(await reporter.requests().map(\.roomSequence) == [40, 60, 61])
    }

    @Test func roomEntryWithoutAnyLocalEvidenceNeverInventsAReadPosition() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [
            .init(id: "message-a", roomSequence: 10, revision: 1, text: "最新消息", createdAt: .now, isOutgoing: false, isWithdrawn: false)
        ])
        await source.setReadCheckpoint(.init(knownHead: 11, appliedRoomSequence: nil))
        let reporter = ConversationReadReporterFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(dataSource: source, sender: nil, readReceiptReporter: reporter, userID: "current-user", roomID: "room-a")

        await store.refresh()

        #expect(await reporter.requests().isEmpty)
    }

    @Test func browsingHistoricalTimelineDoesNotAdvanceTheReadLine() async {
        // 跳到历史位置时把已读线推到最新端会谎报"已经读完"。
        let history = (1...45).map { sequence in
            ConversationMessageItem(
                id: "message-\(sequence)",
                roomSequence: UInt64(sequence),
                revision: 1,
                text: "消息 \(sequence)",
                createdAt: .now,
                isOutgoing: false,
                isWithdrawn: false
            )
        }
        let source = ConversationDataSourceFake(summaries: [], messages: history)
        await source.setReadCheckpoint(.init(knownHead: 45, appliedRoomSequence: 45))
        let reporter = ConversationReadReporterFake(result: .queuedForRetry)
        let store = makeConversationDetailStore(dataSource: source, sender: nil, readReceiptReporter: reporter, userID: "current-user", roomID: "room-a")

        await store.loadTimeline(containing: "message-1")
        await store.refresh()

        #expect(store.isBrowsingHistoricalTimeline)
        #expect(await reporter.requests().isEmpty)
    }

    @Test func visibleRoomPollSubscribesForADirectConversation() async {
        // 私聊默认已是读模型房间：按会话类型过滤会让私聊打开时不补齐未读尾部。
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let synchronizer = ActiveHybridGroupSynchronizerFake(outcomes: [.notHybridRoom])
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-direct",
            kind: .direct(accountKind: .regular),
            activeHybridGroupSynchronizer: synchronizer
        )

        await store.pollVisibleHybridGroupEvents()

        #expect(await synchronizer.subscriptionRequests() == ["room-direct"])
    }

    @Test func profileConversationRegistersIdentityBeforeItsListProjectionArrives() async throws {
        let peer = try PublicIdentity(userID: .init(uuid: UUID()), handle: .init("profile_peer"),
            displayName: "Profile peer", accountKind: .regular)
        let room = RoomID(uuid: UUID()).rawValue
        let opener = DirectConversationOpenerFake(roomID: room)
        let store = makeConversationListStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            userID: UserID(uuid: UUID()).rawValue, directConversationOpener: opener)
        #expect(await store.openDirectConversation(with: peer) == room)
        #expect(store.items.isEmpty)
        let detail = store.detailStore(for: room)
        #expect(detail.kind == .direct(accountKind: .regular))
        #expect(detail.presentationKey == .init(userID: peer.userID, context: .directConversation))
        #expect(detail.authorPresentationContext != nil)
        #expect(await opener.targets() == [peer.userID.rawValue])
    }

    @Test func profileConversationReusesExistingDirectRoomWithoutOpeningAgain() async throws {
        let peer = try PublicIdentity(userID: .init(uuid: UUID()), handle: .init("existing_peer"),
            displayName: "Existing peer", accountKind: .regular)
        let room = RoomID(uuid: UUID()).rawValue
        let source = ConversationDataSourceFake(summaries: [
            .init(id: room, title: "", preview: "Message", lastActivity: .now, isOutgoing: false,
                kind: .direct(accountKind: .regular), presentationKey: .init(userID: peer.userID, context: .directConversation))
        ], messages: [])
        let opener = DirectConversationOpenerFake(roomID: RoomID(uuid: UUID()).rawValue)
        let store = makeConversationListStore(dataSource: source, userID: UserID(uuid: UUID()).rawValue,
            directConversationOpener: opener)
        await store.refresh()
        #expect(await store.openDirectConversation(with: peer) == room)
        #expect(await opener.targets().isEmpty)
    }

    @Test func concurrentProfileAndNewChatRequestsDoNotOpenTwice() async throws {
        let peer = try PublicIdentity(userID: .init(uuid: UUID()), handle: .init("busy_peer"),
            displayName: "Busy peer", accountKind: .regular)
        let room = RoomID(uuid: UUID()).rawValue
        let opener = SuspendingDirectConversationOpener(roomID: room)
        let store = makeConversationListStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            userID: UserID(uuid: UUID()).rawValue, directConversationOpener: opener)
        let opening = Task { await store.openDirectConversation(with: peer) }
        await opener.waitUntilOpening()
        #expect(await store.openDirectConversation(with: peer) == nil)
        #expect(await opener.openingCount() == 1)
        await opener.complete()
        #expect(await opening.value == room)
    }

    @Test func directConversationTrimsInputAndReturnsOpenedRoom() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let opener = DirectConversationOpenerFake(roomID: "room-direct")
        let resolver = ConversationPublicIdentityResolverFake(values: ["other_user": "other-user"])
        let store = makeConversationListStore(
            dataSource: source,
            userID: "current-user",
            directConversationOpener: opener,
            publicIdentityResolver: resolver
        )

        let roomID = await store.openDirectConversation(handle: "  @other_user  ")

        #expect(roomID == "room-direct")
        #expect(await opener.targets() == ["other-user"])
        #expect(store.directConversationFeedback == nil)
        let detail = store.detailStore(for: "room-direct")
        #expect(detail.presentationKey?.userID.rawValue == "other-user")
        #expect(detail.presentationKey?.context == .directConversation)
        #expect(detail.authorPresentationContext != nil)
    }

    @Test func directConversationRejectsBlankTargetBeforeNetwork() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let opener = DirectConversationOpenerFake(roomID: "room-direct")
        let store = makeConversationListStore(
            dataSource: source,
            userID: "current-user",
            directConversationOpener: opener
        )

        let roomID = await store.openDirectConversation(handle: " \n ")

        #expect(roomID == nil)
        #expect(store.directConversationFeedback == "请输入对方的公开 ID。")
        #expect(await opener.targets().isEmpty)
    }

    @Test func cancellingDirectConversationResolutionDoesNotOpenARoom() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let opener = DirectConversationOpenerFake(roomID: "room-direct")
        let resolver = SuspendingConversationPublicIdentityResolver()
        let store = makeConversationListStore(
            dataSource: source,
            userID: "current-user",
            directConversationOpener: opener,
            publicIdentityResolver: resolver
        )

        let operation = Task { await store.openDirectConversation(handle: "@other_user") }
        await resolver.waitUntilResolving()
        operation.cancel()

        #expect(await operation.value == nil)
        #expect(await opener.targets().isEmpty)
        #expect(store.directConversationFeedback == nil)
    }

    @Test func cancellingDirectConversationAfterAnUncooperativeResolutionDoesNotOpenARoom() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let opener = DirectConversationOpenerFake(roomID: "room-direct")
        let resolver = CancellationIgnoringConversationPublicIdentityResolver()
        let store = makeConversationListStore(
            dataSource: source,
            userID: "current-user",
            directConversationOpener: opener,
            publicIdentityResolver: resolver
        )

        let operation = Task { await store.openDirectConversation(handle: "@other_user") }
        await resolver.waitUntilResolving()
        operation.cancel()
        await resolver.completeResolution()

        #expect(await operation.value == nil)
        #expect(await opener.targets().isEmpty)
        #expect(store.directConversationFeedback == nil)
    }

    @Test func cancellingDirectConversationAfterLateOpenDoesNotReturnARoom() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let opener = SuspendingDirectConversationOpener(roomID: "room-direct")
        let resolver = ConversationPublicIdentityResolverFake(values: ["other_user": "other-user"])
        let store = makeConversationListStore(
            dataSource: source,
            userID: "current-user",
            directConversationOpener: opener,
            publicIdentityResolver: resolver
        )

        let operation = Task { await store.openDirectConversation(handle: "@other_user") }
        await opener.waitUntilOpening()
        operation.cancel()
        await opener.complete()

        #expect(await operation.value == nil)
        #expect(store.directConversationFeedback == nil)
    }

    @Test func directConversationAllowsOnlyOneInFlightOpen() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let opener = SuspendingDirectConversationOpener(roomID: "room-direct")
        let resolver = ConversationPublicIdentityResolverFake(values: ["other_user": "other-user"])
        let store = makeConversationListStore(
            dataSource: source,
            userID: "current-user",
            directConversationOpener: opener,
            publicIdentityResolver: resolver
        )

        let firstOpen = Task { await store.openDirectConversation(handle: "@other_user") }
        await opener.waitUntilOpening()
        let duplicateResult = await store.openDirectConversation(handle: "@other_user")

        #expect(duplicateResult == nil)
        #expect(store.isOpeningDirectConversation)
        #expect(await opener.openingCount() == 1)
        await opener.complete()
        #expect(await firstOpen.value == "room-direct")
        #expect(!store.isOpeningDirectConversation)
    }

    @Test func cancellingGroupCreationAfterAnUncooperativeResolutionDoesNotCreateARoom() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let creator = GroupConversationCreatorFake(result: .created(roomID: "room-group"))
        let resolver = CancellationIgnoringConversationPublicIdentityResolver()
        let store = makeConversationListStore(
            dataSource: source,
            userID: "current-user",
            publicIdentityResolver: resolver,
            groupConversationCreator: creator
        )

        let operation = Task { await store.createGroupConversation(title: "项目群", memberHandlesText: "@other_user") }
        await resolver.waitUntilResolving()
        operation.cancel()
        await resolver.completeResolution()

        #expect(await operation.value == nil)
        #expect(await creator.requests().isEmpty)
        #expect(store.groupConversationFeedback == nil)
    }

    @Test func groupConversationSplitsCanonicalMemberInputAndReturnsRoom() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let creator = GroupConversationCreatorFake(result: .created(roomID: "room-group"))
        let resolver = ConversationPublicIdentityResolverFake(values: ["user_a": "user-a", "user_b": "user-b"])
        let store = makeConversationListStore(dataSource: source, userID: "current-user", publicIdentityResolver: resolver, groupConversationCreator: creator)

        let roomID = await store.createGroupConversation(title: " 项目群 ", memberHandlesText: " @user_a,\n@user_b ")

        #expect(roomID == "room-group")
        #expect(await creator.requests() == [.init(title: " 项目群 ", memberUserIDs: ["user-a", "user-b"])])
        #expect(store.detailStore(for: "room-group").isGroupConversation)
    }

    @Test func directoryGroupOutsideInboxRetainsItsGroupCapabilitiesAndTitle() throws {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let store = makeConversationListStore(dataSource: source, userID: "current-user")
        let group = try ClientGroupDirectoryItem(roomID: .init("archived-group"), title: "归档群", isArchived: true)
        store.prepareGroupConversation(group)
        let detail = store.detailStore(for: group.roomID.rawValue)
        #expect(detail.isGroupConversation)
        #expect(detail.title == "归档群")
        #expect(store.items.isEmpty)
    }

    @Test func queuedGroupCreationCompletionIsMatchedToItsOriginalOperation() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let creator = GroupConversationCreatorFake(result: .queuedForRetry(operationID: "original-group-operation"))
        let store = makeConversationListStore(dataSource: source, userID: "current-user", groupConversationCreator: creator)
        #expect(await store.createGroupConversation(title: "群", memberHandlesText: "") == nil)
        #expect(store.completedGroupCreation == nil)
        #expect(await store.createGroupConversation(title: "重复提交", memberHandlesText: "") == nil)
        #expect(await creator.requests().count == 1)
        await creator.setRestoredStatus(.finalizing(operationID: "original-group-operation"))
        await store.refresh()
        #expect(store.activeGroupCreationOperationID == "original-group-operation")
        #expect(store.pendingGroupConversationOperationID == nil)
        await creator.setRestoredStatus(.created(roomID: "created-group"))
        await store.refresh()
        #expect(store.completedGroupCreation == .init(operationID: "original-group-operation", roomID: "created-group"))
        #expect(store.detailStore(for: "created-group").isGroupConversation)
        #expect(store.detailStore(for: "created-group").title == "群")
        #expect(store.pendingGroupConversationOperationID == nil)
    }

    @Test func groupConversationKeepsDurableRetryVisible() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let creator = GroupConversationCreatorFake(result: .queuedForRetry(operationID: "group-operation-1"))
        let store = makeConversationListStore(dataSource: source, userID: "current-user", groupConversationCreator: creator)

        let roomID = await store.createGroupConversation(title: "项目群", memberHandlesText: "")

        #expect(roomID == nil)
        #expect(store.groupConversationFeedback == "建群请求已安全保存；取消结果由服务器确认。")
        #expect(store.pendingGroupConversationOperationID == "group-operation-1")

        await store.cancelPendingGroupConversationCreation()

        #expect(await creator.cancelledOperationIDs() == ["group-operation-1"])
        #expect(store.pendingGroupConversationOperationID == nil)
        #expect(store.groupConversationFeedback == "正在核对取消结果；若创建已开始，将继续确认原结果。")
    }

    @Test func groupConversationRestoresDurableFinalizingStatusAfterUIRecreation() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let creator = GroupConversationCreatorFake(
            result: .queuedForRetry(operationID: "unused"),
            restoredStatus: .finalizing(operationID: "group-operation-2")
        )
        let store = makeConversationListStore(dataSource: source, userID: "current-user", groupConversationCreator: creator)

        await store.refresh()

        #expect(store.pendingGroupConversationOperationID == nil)
        #expect(store.groupConversationFeedback == "群聊已进入创建阶段，无法取消；完成后会显示在会话列表。")
    }

    @Test func groupConversationAllowsOnlyOneInFlightCreation() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let creator = SuspendingGroupConversationCreator(result: .created(roomID: "room-group"))
        let store = makeConversationListStore(
            dataSource: source,
            userID: "current-user",
            groupConversationCreator: creator
        )

        let firstCreation = Task {
            await store.createGroupConversation(title: "项目群", memberHandlesText: "")
        }
        await creator.waitUntilCreating()
        let duplicateResult = await store.createGroupConversation(title: "项目群", memberHandlesText: "")

        #expect(duplicateResult == nil)
        #expect(store.isCreatingGroupConversation)
        #expect(await creator.creationCount() == 1)
        await creator.complete()
        #expect(await firstCreation.value == "room-group")
        #expect(!store.isCreatingGroupConversation)
    }

    @Test(arguments: [false, true])
    func ordinaryMemberRefreshKeepsDisplayWithoutGrantingManagement(authorityChanged: Bool) async {
        let page = GroupMemberPage(membershipRevision: 3, actorRole: "管理员",
            members: [.init(id: "member-a", role: "成员")], nextCursor: nil)
        let reader = ScriptedGroupMemberDirectory(results: [.success(page),
            .failure(.server(code: "UNAVAILABLE", retryable: true, retryAfterSeconds: 0, currentRevision: nil)), .success(page)])
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, userID: "current-user", roomID: "room-group", kind: .group, groupMemberDirectory: reader)
        await store.groupManagement.loadGroupMembers(reset: true)
        #expect(store.groupManagement.canAddGroupMembers)
        await store.groupManagement.loadGroupMembers(reset: true, reason: authorityChanged ? .authorizationChanged : .userInitiated)
        #expect(store.groupManagement.groupMembers.count == (authorityChanged ? 0 : 1))
        #expect(store.groupManagement.groupMemberDirectoryIsStale)
        #expect(store.groupManagement.groupActorRole == nil)
        #expect(!store.groupManagement.canAddGroupMembers)
        #expect(!store.groupManagement.canRemoveGroupMember(page.members[0]))
        #expect(store.groupManagement.groupMemberFeedback != nil)
        await store.groupManagement.loadGroupMembers(reset: true)
        #expect(store.groupManagement.groupMembers.map(\.id) == ["member-a"])
        #expect(!store.groupManagement.groupMemberDirectoryIsStale)
        #expect(store.groupManagement.canAddGroupMembers)
        #expect(store.groupManagement.groupMemberFeedback == nil)
        #expect(await reader.requestedCursors() == [nil, nil, nil])
    }

    @Test func groupMemberDirectoryPaginatesThroughAnInjectableReader() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let reader = GroupMemberDirectoryFake(pages: [
            nil: .init(
                membershipRevision: 3,
                actorRole: "成员",
                members: [
                    .init(id: "owner", role: "群主"),
                    .init(id: "member-a", role: "成员")
                ],
                nextCursor: "member-a"
            ),
            "member-a": .init(
                membershipRevision: 3,
                actorRole: "成员",
                members: [.init(id: "member-b", role: "成员")],
                nextCursor: nil
            )
        ])
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader
        )

        await store.groupManagement.loadGroupMembers(reset: true)
        await store.groupManagement.loadGroupMembers()

        #expect(store.groupManagement.groupMembers.map(\.id) == ["owner", "member-a", "member-b"])
        #expect(store.groupManagement.groupMembers.first?.role == "群主")
        #expect(store.groupManagement.groupMemberRevision == 3)
        #expect(!store.groupManagement.canLoadMoreGroupMembers)
        #expect(store.groupManagement.groupMemberFeedback == nil)
        #expect(await reader.requestedCursors() == [nil, "member-a"])
    }

    @Test func groupMemberLoadAllowsOnlyOneInFlightDirectoryRequest() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let reader = SuspendingGroupMemberDirectory(page: .init(
            membershipRevision: 3,
            actorRole: "成员",
            members: [.init(id: "owner", role: "群主")],
            nextCursor: nil
        ))
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader
        )

        let firstLoad = Task { await store.groupManagement.loadGroupMembers(reset: true) }
        await reader.waitUntilRequested()
        await store.groupManagement.loadGroupMembers(reset: true)

        #expect(store.groupManagement.isLoadingGroupMembers)
        #expect(await reader.requestedCursors() == [nil])
        await reader.complete()
        await firstLoad.value

        #expect(!store.groupManagement.isLoadingGroupMembers)
        #expect(store.groupManagement.groupMembers.map(\.id) == ["owner"])
        #expect(store.groupManagement.groupMemberFeedback == nil)
    }

    @Test func groupMemberDirectoryRestartsWhenMembershipChangesBetweenPages() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let reader = ScriptedGroupMemberDirectory(results: [
            .success(.init(
                membershipRevision: 3,
                actorRole: "群主",
                members: [.init(id: "old-owner", role: "群主")],
                nextCursor: "opaque-revision-3"
            )),
            .failure(.server(code: "REVISION_CONFLICT", retryable: false, retryAfterSeconds: 0, currentRevision: 4)),
            .success(.init(
                membershipRevision: 4,
                actorRole: "群主",
                members: [
                    .init(id: "current-owner", role: "群主"),
                    .init(id: "current-member", role: "成员")
                ],
                nextCursor: nil
            ))
        ])
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader
        )

        await store.groupManagement.loadGroupMembers(reset: true)
        await store.groupManagement.loadGroupMembers()

        #expect(await reader.requestedCursors() == [nil, "opaque-revision-3", nil])
        #expect(store.groupManagement.groupMembers.map(\.id) == ["current-owner", "current-member"])
        #expect(store.groupManagement.groupMemberRevision == 4)
        #expect(!store.groupManagement.canLoadMoreGroupMembers)
        #expect(store.groupManagement.groupMemberFeedback == nil)
    }

    @Test(arguments: ["conflict", "changed-page", "FORBIDDEN", "NOT_FOUND", "reset", "network"])
    func groupMemberInvalidationClearsOldManagementState(scenario: String) async {
        let first = GroupMemberPage(membershipRevision: 3, actorRole: "管理员",
            members: [.init(id: "member-a", role: "成员")],
            nextCursor: "revision-3")
        var results: [Result<GroupMemberPage, RealtimeTransportError>] = [.success(first)]
        if scenario == "conflict" {
            results.append(.failure(.server(code: "REVISION_CONFLICT", retryable: false, retryAfterSeconds: 0, currentRevision: 4)))
        } else if scenario == "changed-page" {
            results.append(.success(.init(membershipRevision: 4, actorRole: "成员", members: [], nextCursor: nil)))
        }
        results.append(.failure(.server(code: ["FORBIDDEN", "NOT_FOUND"].contains(scenario) ? scenario : "UNAVAILABLE",
            retryable: true, retryAfterSeconds: 0, currentRevision: nil)))
        let reader = ScriptedGroupMemberDirectory(results: results)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, userID: "current-user", roomID: "room-group", kind: .group, groupMemberDirectory: reader)
        await store.groupManagement.loadGroupMembers(reset: true)
        #expect(store.groupManagement.canAddGroupMembers)
        await store.groupManagement.loadGroupMembers(reset: scenario == "reset", reason: .authorizationChanged)
        if scenario == "network" {
            #expect(store.groupManagement.groupMembers.map(\.id) == ["member-a"])
            #expect(store.groupManagement.groupMemberRevision == 3)
            #expect(store.groupManagement.canLoadMoreGroupMembers)
        } else {
            #expect(store.groupManagement.groupMembers.isEmpty)
            #expect(store.groupManagement.groupActorRole == nil)
            #expect(store.groupManagement.groupMemberRevision == nil)
            #expect(!store.groupManagement.canAddGroupMembers)
            #expect(!store.groupManagement.canLoadMoreGroupMembers)
        }
        #expect(!store.groupManagement.isLoadingGroupMembers)
        #expect(store.groupManagement.groupMemberFeedback != nil)
    }

    @Test func groupMemberRefreshDiscardsLateRoleAndKeepsOneRequestOwner() async {
        let reader = SuspendingGroupMemberDirectory(page: .init(membershipRevision: 3, actorRole: "管理员",
            members: [.init(id: "old-member", role: "管理员")], nextCursor: "old"),
            refreshedPage: .init(membershipRevision: 4, actorRole: "成员", members: [], nextCursor: nil))
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, userID: "current-user", roomID: "room-group", kind: .group, groupMemberDirectory: reader)
        let request = Task { await store.groupManagement.loadGroupMembers(reset: true) }
        await reader.waitUntilRequested()
        await store.groupManagement.loadGroupMembers(reset: true)
        #expect(await reader.requestedCursors() == [nil])
        #expect(!store.groupManagement.canAddGroupMembers)
        await reader.complete()
        await request.value
        #expect(await reader.requestedCursors() == [nil, nil])
        #expect(store.groupManagement.groupMembers.isEmpty)
        #expect(store.groupManagement.groupMemberRevision == 4)
        #expect(store.groupManagement.groupActorRole == "成员")
        #expect(!store.groupManagement.canAddGroupMembers)
        #expect(!store.groupManagement.isLoadingGroupMembers)
    }

    @Test func groupMemberDirectoryAdvancesAcrossHiddenMemberPage() async {
        let reader = ScriptedGroupMemberDirectory(results: [
            .success(.init(membershipRevision: 3, actorRole: "成员", members: [], nextCursor: "hidden-scanned")),
            .success(.init(membershipRevision: 3, actorRole: "成员", members: [
                .init(id: "member-b", role: "成员")], nextCursor: nil))
        ])
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, userID: "current-user", roomID: "room-group", kind: .group, groupMemberDirectory: reader)
        await store.groupManagement.loadGroupMembers(reset: true)
        #expect(store.groupManagement.groupMembers.isEmpty && store.groupManagement.canLoadMoreGroupMembers)
        #expect(store.groupManagement.groupMemberFeedback == nil)
        await store.groupManagement.loadGroupMembers()
        #expect(await reader.requestedCursors() == [nil, "hidden-scanned"])
        #expect(store.groupManagement.groupMembers.map(\.id) == ["member-b"])
        #expect(!store.groupManagement.canLoadMoreGroupMembers)
    }

    @Test(arguments: ["duplicate", "stalled"])
    func groupMemberInvalidPageDoesNotLeavePartialRoster(scenario: String) async {
        let member = GroupMemberItem(id: "member-a", role: "成员")
        let next = GroupMemberItem(id: "member-b", role: "成员")
        let reader = ScriptedGroupMemberDirectory(results: [
            .success(.init(membershipRevision: 3, actorRole: "管理员", members: [member], nextCursor: "first")),
            .success(.init(membershipRevision: 3, actorRole: "管理员",
                members: scenario == "duplicate" ? [member] : [next],
                nextCursor: scenario == "stalled" ? "first" : "second"))
        ])
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, userID: "current-user", roomID: "room-group", kind: .group, groupMemberDirectory: reader)
        await store.groupManagement.loadGroupMembers(reset: true)
        await store.groupManagement.loadGroupMembers()
        #expect(store.groupManagement.groupMembers.isEmpty)
        #expect(store.groupManagement.groupMemberRevision == nil)
        #expect(store.groupManagement.groupActorRole == nil)
        #expect(!store.groupManagement.canLoadMoreGroupMembers)
        #expect(store.groupManagement.groupMemberFeedback != nil)
    }

    @Test func groupMembershipChangeUsesTheDirectoryRevisionAndRefreshes() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let page = GroupMemberPage(
            membershipRevision: 8,
            actorRole: "群主",
            members: [.init(id: "member-a", role: "成员")],
            nextCursor: nil
        )
        let reader = GroupMemberDirectoryFake(pages: [nil: page])
        let changer = GroupMembershipChangerFake(result: .accepted)
        let resolver = ConversationPublicIdentityResolverFake(values: ["member_b": "member-b"])
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader,
            groupMembershipChanger: changer,
            publicIdentityResolver: resolver
        )

        await store.groupManagement.loadGroupMembers(reset: true)
        await store.groupManagement.changeGroupMembership(targetUserID: "@member_b", action: .add)

        #expect(store.groupManagement.canAddGroupMembers)
        #expect(await changer.requests() == [.init(roomID: "room-group", targetUserID: "member-b", action: .add, expectedMembershipRevision: 8)])
        #expect(await reader.requestedCursors() == [nil, nil])
        #expect(store.groupManagement.groupMemberFeedback == nil)
    }

    @Test(arguments: ["成员", "管理员", "群主"])
    func selfExitUsesAccountIdentityWithoutRequiringOwnPagedRow(role: String) async {
        let reader = GroupMemberDirectoryFake(pages: [nil: .init(membershipRevision: 8,
            actorRole: role, members: [.init(id: "member-a", role: "成员")], nextCursor: nil)])
        let changer = GroupMembershipChangerFake(result: .accepted)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, userID: "current-user", roomID: "room-group", kind: .group,
            groupMemberDirectory: reader, groupMembershipChanger: changer)
        await store.groupManagement.loadGroupMembers(reset: true)
        #expect(store.groupManagement.canLeaveGroup == (role != "群主"))
        let saved = await store.groupManagement.leaveGroup()
        #expect(saved == (role != "群主"))
        let requests = await changer.requests()
        if role == "群主" { #expect(requests.isEmpty) }
        else {
            #expect(requests == [.init(roomID: "room-group", targetUserID: "current-user", action: .remove, expectedMembershipRevision: 8)])
            #expect(!store.groupManagement.canLeaveGroup)
            #expect(store.groupManagement.groupMemberFeedback == "已退出群聊。")
        }
    }

    @Test func groupMembershipChangeAllowsOnlyOneInFlightCommand() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let page = GroupMemberPage(
            membershipRevision: 8,
            actorRole: "群主",
            members: [.init(id: "member-a", role: "成员")],
            nextCursor: nil
        )
        let reader = GroupMemberDirectoryFake(pages: [nil: page])
        let changer = SuspendingGroupMembershipChanger(result: .queuedForRetry)
        let resolver = ConversationPublicIdentityResolverFake(values: ["member_b": "member-b"])
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader,
            groupMembershipChanger: changer,
            publicIdentityResolver: resolver
        )
        await store.groupManagement.loadGroupMembers(reset: true)

        let firstChange = Task { await store.groupManagement.changeGroupMembership(targetUserID: "@member_b", action: .add) }
        await changer.waitUntilRequested()
        await store.groupManagement.changeGroupMembership(targetUserID: "member-a", action: .remove)

        #expect(store.groupManagement.isChangingGroupMembership)
        #expect(await changer.requests() == [.init(roomID: "room-group", targetUserID: "member-b", action: .add, expectedMembershipRevision: 8)])
        await changer.complete()
        await firstChange.value

        #expect(!store.groupManagement.isChangingGroupMembership)
        #expect(store.groupManagement.groupMemberFeedback == "成员确认已保存；两分钟窗口内核对权限，超时需重新确认。")
    }

    @Test func groupMembershipChangeIgnoresLateSuccessAfterCancellation() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let page = GroupMemberPage(
            membershipRevision: 8,
            actorRole: "群主",
            members: [.init(id: "member-a", role: "成员")],
            nextCursor: nil
        )
        let reader = GroupMemberDirectoryFake(pages: [nil: page])
        let changer = SuspendingGroupMembershipChanger(result: .accepted)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader,
            groupMembershipChanger: changer
        )
        await store.groupManagement.loadGroupMembers(reset: true)

        let change = Task { await store.groupManagement.changeGroupMembership(targetUserID: "member-a", action: .remove) }
        await changer.waitUntilRequested()
        change.cancel()
        await changer.complete()
        await change.value

        #expect(!store.groupManagement.isChangingGroupMembership)
        #expect(store.groupManagement.groupMemberFeedback == nil)
        #expect(await reader.requestedCursors() == [nil])
    }

    @Test func cancellingMemberAdditionAfterAnUncooperativeIdentityResolutionDoesNotChangeMembership() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let page = GroupMemberPage(
            membershipRevision: 8,
            actorRole: "群主",
            members: [.init(id: "member-a", role: "成员")],
            nextCursor: nil
        )
        let reader = GroupMemberDirectoryFake(pages: [nil: page])
        let changer = GroupMembershipChangerFake(result: .accepted)
        let resolver = CancellationIgnoringConversationPublicIdentityResolver()
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader,
            groupMembershipChanger: changer,
            publicIdentityResolver: resolver
        )
        await store.groupManagement.loadGroupMembers(reset: true)

        let change = Task { await store.groupManagement.changeGroupMembership(targetUserID: "@member_b", action: .add) }
        await resolver.waitUntilResolving()
        change.cancel()
        await resolver.completeResolution()
        await change.value

        #expect(await changer.requests().isEmpty)
        #expect(!store.groupManagement.isChangingGroupMembership)
        #expect(store.groupManagement.groupMemberFeedback == nil)
    }

    @Test func groupMuteUsesItsOwnDurableModerationBoundary() async throws {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let page = GroupMemberPage(
            membershipRevision: 8,
            actorRole: "管理员",
            members: [.init(id: "member-a", role: "成员")],
            nextCursor: nil
        )
        let reader = GroupMemberDirectoryFake(pages: [nil: page])
        let muter = GroupMemberMuterFake(result: .accepted)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader,
            groupMemberMuter: muter
        )

        await store.groupManagement.loadGroupMembers(reset: true)
        await store.groupManagement.muteGroupMember(try #require(store.groupManagement.groupMembers.first))

        let request = try #require(await muter.requests().first)
        #expect(request.roomID == "room-group")
        #expect(request.targetUserID == "member-a")
        #expect(request.reasonCode == "ADMIN_ACTION")
        #expect(request.muteUntil.timeIntervalSinceNow > 3_500)
        #expect(store.groupManagement.groupMemberFeedback == "禁言已提交，正在同步。")
        #expect(!store.groupManagement.isApplyingGroupModeration)
    }

    @Test func moderatedRemovalUsesItsOwnAuditedBoundaryAndRefreshesTheRoster() async throws {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let page = GroupMemberPage(
            membershipRevision: 8,
            actorRole: "群主",
            members: [.init(id: "member-a", role: "成员")],
            nextCursor: nil
        )
        let reader = GroupMemberDirectoryFake(pages: [nil: page])
        let remover = ModeratedGroupMemberRemoverFake(result: .accepted)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader,
            moderatedGroupMemberRemover: remover
        )

        await store.groupManagement.loadGroupMembers(reset: true)
        await store.groupManagement.removeGroupMemberByModerator(try #require(store.groupManagement.groupMembers.first))

        #expect(await remover.requests() == [.init(roomID: "room-group", targetUserID: "member-a", reasonCode: "ADMIN_ACTION")])
        #expect(await reader.requestedCursors() == [nil, nil])
        #expect(store.groupManagement.groupMemberFeedback == nil)
        #expect(!store.groupManagement.isApplyingGroupModeration)
    }

    @Test func groupMembershipChangeWaitsForInFlightModeratedRemoval() async throws {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let page = GroupMemberPage(
            membershipRevision: 8,
            actorRole: "群主",
            members: [.init(id: "member-a", role: "成员")],
            nextCursor: nil
        )
        let reader = GroupMemberDirectoryFake(pages: [nil: page])
        let remover = SuspendingModeratedGroupMemberRemover(result: .accepted)
        let changer = GroupMembershipChangerFake(result: .accepted)
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader,
            groupMembershipChanger: changer,
            moderatedGroupMemberRemover: remover
        )

        await store.groupManagement.loadGroupMembers(reset: true)
        let member = try #require(store.groupManagement.groupMembers.first)
        let removal = Task { await store.groupManagement.removeGroupMemberByModerator(member) }
        await remover.waitUntilRequested()

        await store.groupManagement.changeGroupMembership(targetUserID: "member-b", action: .add)

        #expect(store.groupManagement.isApplyingGroupModeration)
        #expect(!store.groupManagement.isChangingGroupMembership)
        #expect(await changer.requests().isEmpty)
        await remover.complete()
        await removal.value
        #expect(!store.groupManagement.isApplyingGroupModeration)
    }

    @Test func rejectedGroupModerationKeepsTheServerReasonOpaque() async throws {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let page = GroupMemberPage(
            membershipRevision: 8,
            actorRole: "管理员",
            members: [.init(id: "member-a", role: "成员")],
            nextCursor: nil
        )
        let reader = GroupMemberDirectoryFake(pages: [nil: page])
        let muter = GroupMemberMuterFake(result: .rejected(code: "TARGET_POLICY"))
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-group",
            kind: .group,
            groupMemberDirectory: reader,
            groupMemberMuter: muter
        )

        await store.groupManagement.loadGroupMembers(reset: true)
        await store.groupManagement.muteGroupMember(try #require(store.groupManagement.groupMembers.first))

        #expect(store.groupManagement.groupMemberFeedback == "无法完成群管理操作。")
    }

    @Test func strangerMessagePreferenceKeepsDurableQueuedIntentVisible() async {
        let reader = StrangerMessagePreferenceReaderFake(value: false)
        let updater = StrangerMessagePreferenceUpdaterFake(result: .queuedForRetry)
        let store = PrivacySettingsStore(reader: reader, updater: updater)

        await store.refresh()
        await store.setAllowsStrangerMessages(true)

        #expect(store.state == .loaded)
        // A queued allow intent does not widen the authoritative privacy setting.
        #expect(!store.allowsStrangerMessages)
        #expect(store.feedback == "设置已安全保存，连接恢复后会同步。")
        #expect(await updater.requestedValues() == [true])
    }

    @Test func userAddPreferenceKeepsDurableQueuedIntentVisible() async {
        let reader = StrangerMessagePreferenceReaderFake(value: true)
        let updater = StrangerMessagePreferenceUpdaterFake(result: .accepted)
        let userAddReader = UserAddPreferenceReaderFake(value: true)
        let userAddUpdater = UserAddPreferenceUpdaterFake(result: .queuedForRetry)
        let store = PrivacySettingsStore(reader: reader, updater: updater, userAddReader: userAddReader, userAddUpdater: userAddUpdater)

        await store.refresh()
        await store.setAllowsBeingAdded(false)

        #expect(store.state == .loaded)
        #expect(!store.allowsBeingAdded)
        #expect(store.feedback == "设置已安全保存，连接恢复后会同步。")
        #expect(await userAddUpdater.requestedValues() == [false])
    }

    @Test func liveActivityPreferencesRefreshAndPersistBothValuesAtomically() async {
        let reader = StrangerMessagePreferenceReaderFake(value: true)
        let updater = StrangerMessagePreferenceUpdaterFake(result: .accepted)
        let liveActivityReader = LiveActivityPreferenceReaderFake(
            value: .init(allowsOnlinePresence: false, allowsTypingIndicators: true, updatedAt: .now)
        )
        let liveActivityUpdater = LiveActivityPreferenceUpdaterFake(result: .accepted)
        let store = PrivacySettingsStore(
            reader: reader,
            updater: updater,
            liveActivityUpdater: liveActivityUpdater,
            liveActivityReader: liveActivityReader
        )

        await store.refresh()
        await store.setLiveActivityPermission(typing: false)

        #expect(store.state == .loaded)
        #expect(!store.allowsOnlinePresence)
        #expect(!store.allowsTypingIndicators)
        #expect(store.feedback == "已更新在线与输入状态设置。")
        #expect(await liveActivityUpdater.requests() == [.init(online: false, typing: false)])
    }

    @Test func rejectedLiveActivityPreferenceKeepsTheLastProjectedValues() async {
        let reader = StrangerMessagePreferenceReaderFake(value: true)
        let updater = StrangerMessagePreferenceUpdaterFake(result: .accepted)
        let liveActivityReader = LiveActivityPreferenceReaderFake(
            value: .init(allowsOnlinePresence: true, allowsTypingIndicators: false, updatedAt: .now)
        )
        let liveActivityUpdater = LiveActivityPreferenceUpdaterFake(result: .rejected(code: "FORBIDDEN"))
        let store = PrivacySettingsStore(
            reader: reader,
            updater: updater,
            liveActivityUpdater: liveActivityUpdater,
            liveActivityReader: liveActivityReader
        )

        await store.refresh()
        await store.setLiveActivityPermission(online: false)

        #expect(store.allowsOnlinePresence)
        #expect(!store.allowsTypingIndicators)
        #expect(store.feedback == "设置被拒绝（FORBIDDEN）。")
        #expect(await liveActivityUpdater.requests() == [.init(online: false, typing: false)])
    }

    @Test func cancelledLiveActivityPreferenceIgnoresALateSuccess() async {
        let reader = StrangerMessagePreferenceReaderFake(value: true)
        let updater = StrangerMessagePreferenceUpdaterFake(result: .accepted)
        let liveActivityReader = LiveActivityPreferenceReaderFake(
            value: .init(allowsOnlinePresence: true, allowsTypingIndicators: true, updatedAt: .now)
        )
        let liveActivityUpdater = LateLiveActivityPreferenceUpdater()
        let store = PrivacySettingsStore(
            reader: reader,
            updater: updater,
            liveActivityUpdater: liveActivityUpdater,
            liveActivityReader: liveActivityReader
        )

        await store.refresh()
        let update = Task { await store.setLiveActivityPermission(online: false) }
        await liveActivityUpdater.waitUntilResponseIsPending()
        update.cancel()
        await liveActivityUpdater.resumeAccepted()
        await update.value

        #expect(store.allowsOnlinePresence)
        #expect(store.allowsTypingIndicators)
        #expect(store.feedback == nil)
        #expect(!store.isSaving)
    }

    @Test func strangerMessagePreferenceRefreshIgnoresAFailureSupersededByANewerRefresh() async {
        let reader = SequencedStrangerMessagePreferenceReader()
        let updater = StrangerMessagePreferenceUpdaterFake(result: .accepted)
        let store = PrivacySettingsStore(reader: reader, updater: updater)

        let firstRefresh = Task { await store.refresh() }
        await reader.waitUntilRequestCount(1)
        let secondRefresh = Task { await store.refresh() }
        await reader.waitUntilRequestCount(2)

        await reader.completeRequest(at: 1, with: false)
        await secondRefresh.value
        await reader.failRequest(at: 0)
        await firstRefresh.value

        #expect(store.state == .loaded)
        #expect(!store.allowsStrangerMessages)
    }

    @Test func strangerMessagePreferenceDoesNotChangeOnTerminalRejection() async {
        let reader = StrangerMessagePreferenceReaderFake(value: true)
        let updater = StrangerMessagePreferenceUpdaterFake(result: .rejected(code: "FORBIDDEN"))
        let store = PrivacySettingsStore(reader: reader, updater: updater)

        await store.refresh()
        await store.setAllowsStrangerMessages(false)

        #expect(store.allowsStrangerMessages)
        #expect(store.feedback == "设置被拒绝（FORBIDDEN）。")
    }

    @Test func strangerMessagePreferenceCancellationRestoresTheSavingState() async {
        let reader = StrangerMessagePreferenceReaderFake(value: true)
        let updater = StrangerMessagePreferenceUpdaterFake(error: CancellationError())
        let store = PrivacySettingsStore(reader: reader, updater: updater)

        await store.refresh()
        await store.setAllowsStrangerMessages(false)

        #expect(store.state == .loaded)
        #expect(store.allowsStrangerMessages)
        #expect(!store.isSaving)
        #expect(store.feedback == nil)
        #expect(await updater.requestedValues() == [false])
    }

    @Test func strangerMessagePreferenceIgnoresLateSuccessAfterCancellation() async {
        let reader = StrangerMessagePreferenceReaderFake(value: true)
        let updater = LateStrangerMessagePreferenceUpdater()
        let store = PrivacySettingsStore(reader: reader, updater: updater)

        await store.refresh()
        let update = Task { await store.setAllowsStrangerMessages(false) }
        await updater.waitUntilResponseIsPending()
        update.cancel()
        await updater.resumeAccepted()
        await update.value

        #expect(store.allowsStrangerMessages)
        #expect(!store.isSaving)
        #expect(store.feedback == nil)
    }

    @Test func userBlockResolvesAPublicHandleThenPersistsTheDurableCommand() async throws {
        let targetID = "00000000-0000-0000-0000-000000000e03"
        let target = try UserID(targetID)
        let account = try UserID("00000000-0000-0000-0000-000000000e02")
        let resolver = UserBlockPublicIdentityResolverFake(values: ["blocked_user": targetID])
        let manager = SocialOperationManagerFake(accountID: account)
        let store = UserBlockSettingsStore(resolver: resolver, socialOperations: manager, currentUserID: account)

        await store.changeBlock(handle: "  @BLOCKED_USER  ", action: .block)

        #expect(await resolver.requestedHandles() == ["@BLOCKED_USER"])
        #expect(await manager.proposals() == [.init(action: .userBlock(.block), target: target)])
        #expect(await manager.actions().isEmpty)
        #expect(store.socialConfirmation?.snapshot.targetUserID == target)
        await store.confirmSocialOperation()
        #expect(await manager.actions() == [.userBlock(.block)])
        #expect(store.feedback == "原屏蔽操作已保存，正在核对。")
        #expect(!store.isChanging)
    }

    @Test func userBlockRejectsSelfBeforeWritingACommand() async throws {
        let currentUserID = "00000000-0000-0000-0000-000000000e02"
        let account = try UserID(currentUserID)
        let resolver = UserBlockPublicIdentityResolverFake(values: ["self_user": currentUserID])
        let manager = SocialOperationManagerFake(accountID: account)
        let store = UserBlockSettingsStore(resolver: resolver, socialOperations: manager, currentUserID: account)

        await store.changeBlock(handle: "@self_user", action: .block)

        #expect(await manager.proposals().isEmpty)
        #expect(await manager.actions().isEmpty)
        #expect(store.feedback == "不能屏蔽自己。")
        #expect(!store.isChanging)
    }

    @Test func userBlockDoesNotExposeTheServerRejectionCode() async throws {
        let account = try UserID("00000000-0000-0000-0000-000000000e02")
        let resolver = UserBlockPublicIdentityResolverFake(values: ["blocked_user": "00000000-0000-0000-0000-000000000e03"])
        let manager = SocialOperationManagerFake(accountID: account) { _ in
            throw HTTPFailure(kind: .httpStatus, service: "accountAPI", statusCode: 403)
        }
        let store = UserBlockSettingsStore(resolver: resolver, socialOperations: manager, currentUserID: account)

        await store.changeBlock(handle: "@blocked_user", action: .unblock)

        #expect(store.feedback == "无法解析公开 ID 或保存设置，请稍后重试。")
        #expect(store.socialConfirmation == nil)
        #expect(await manager.actions().isEmpty)
        #expect(!store.isChanging)
    }

    @Test func userBlockIgnoresLateSuccessAfterCancellation() async throws {
        let account = try UserID("00000000-0000-0000-0000-000000000e02")
        let resolver = UserBlockPublicIdentityResolverFake(values: ["blocked_user": "00000000-0000-0000-0000-000000000e03"])
        let gate = UserBlockBaselineGate()
        let manager = SocialOperationManagerFake(accountID: account) { target in
            await gate.waitForResponse()
            return try .init(actorUserID: account, targetUserID: target, relationshipState: .none,
                             requestedByUserID: nil, relationshipRevision: 0, isBlocked: false, blockRevision: 0)
        }
        let store = UserBlockSettingsStore(resolver: resolver, socialOperations: manager, currentUserID: account)

        let change = Task { await store.changeBlock(handle: "@blocked_user", action: .block) }
        await gate.waitUntilResponseIsPending()
        change.cancel()
        await gate.resume()
        await change.value

        #expect(!store.isChanging)
        #expect(store.feedback == nil)
        #expect(store.socialConfirmation == nil)
        #expect(await manager.actions().isEmpty)
    }

    @Test func visibleHybridGroupPollStopsForANonHybridRoomWithoutNetworkLoop() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let synchronizer = ActiveHybridGroupSynchronizerFake(outcomes: [.notHybridRoom])
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-standard",
            kind: .group,
            activeHybridGroupSynchronizer: synchronizer
        )

        await store.pollVisibleHybridGroupEvents()

        #expect(await synchronizer.subscriptionRequests() == ["room-standard"])
    }

    @Test func visibleHybridGroupUsesATLSWakeBeforeTheNextCursorPullAndUnsubscribesOnExit() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let synchronizer = SubscribedHybridGroupSynchronizerFake()
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-hybrid",
            kind: .group,
            activeHybridGroupSynchronizer: synchronizer
        )

        let task = Task { await store.pollVisibleHybridGroupEvents() }
        await synchronizer.waitForSynchronizationCount(1)
        await synchronizer.waitForWakeCount(1)
        await synchronizer.emitWake(.init(roomID: "room-hybrid", highWatermark: 8))
        await synchronizer.waitForSynchronizationCount(2)
        await synchronizer.waitForWakeCount(2)

        task.cancel()
        await synchronizer.emitWake(.init(roomID: "room-hybrid", highWatermark: 8))
        await task.value

        #expect(await synchronizer.subscribedRoomIDs() == ["room-hybrid"])
        #expect(await synchronizer.unsubscribedRoomIDs() == ["room-hybrid"])
    }

    @Test func failedInitialRoomPullRetriesWithoutAnotherNotification() async throws {
        let synchronizer = SubscribedHybridGroupSynchronizerFake(failsFirstPull: true)
        let store = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil,
            userID: "current-user", roomID: "room-first-pull-retry", kind: .group,
            activeHybridGroupSynchronizer: synchronizer)
        let task = Task { await store.pollVisibleHybridGroupEvents() }
        defer { task.cancel() }
        // The first failed pull owns its retry. Observe that retry and its next
        // wake wait instead of imposing a scheduler-speed assertion on the suite.
        await synchronizer.waitForSynchronizationCount(2)
        await synchronizer.waitForWakeCount(1)
        #expect(await synchronizer.synchronizations() == 2)
        task.cancel()
        await task.value
        #expect(await synchronizer.unsubscribedRoomIDs() == ["room-first-pull-retry"])
    }

    @Test func metadataWakeDoesNotPullWhenAContiguousLiveBatchArrivesWithinGrace() async throws {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let synchronizer = SubscribedHybridGroupSynchronizerFake(
            appliesLiveEvents: true
        )
        let store = makeConversationDetailStore(
            dataSource: source,
            sender: nil,
            userID: "current-user",
            roomID: "room-hybrid-grace",
            kind: .group,
            activeHybridGroupSynchronizer: synchronizer
        )
        let event = try ClientGroupEvent(
            sourceEventID: try .init("00000000-0000-0000-0000-000000000e81"),
            roomSequence: 8,
            projectionKind: "message",
            payload: Data([1])
        )

        let task = Task { await store.pollVisibleHybridGroupEvents() }
        await synchronizer.waitForSynchronizationCount(1)
        await synchronizer.waitForWakeCount(1)
        await synchronizer.emitWake(.init(
            roomID: "room-hybrid-grace",
            highWatermark: 8
        ))
        await synchronizer.waitForWakeCount(2)
        await synchronizer.emitWake(.init(
            roomID: "room-hybrid-grace",
            highWatermark: 8,
            liveEvents: [event]
        ))
        await synchronizer.waitForWakeCount(3)

        #expect(await synchronizer.synchronizations() == 1)
        task.cancel()
        await synchronizer.emitWake(.init(
            roomID: "room-hybrid-grace",
            highWatermark: 8
        ))
        await task.value
    }

    @Test(.timeLimit(.minutes(1))) func sharedRoomPageReceivesPayloadAfterGraceTimeoutAndReconnect() async throws {
        let wire = AppSubscriptionWire()
        let owner = makeAppSubscriptionOwner(wire)
        let room = try RoomID("page-reconnect-room")
        let synchronizer = SubscribedHybridGroupSynchronizerFake(appliesLiveEvents: true)
        let store = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil,
            userID: "current-user", roomID: room.rawValue, kind: .group,
            activeHybridGroupSynchronizer: synchronizer, roomSubscriptions: owner
        )
        let page = Task { await store.pollVisibleHybridGroupEvents() }
        let firstRun = Task { try await owner.run(connectionID: UUID()) }
        // Initial pull plus subscribe acknowledgement recovery expires its
        // 100 ms grace. The next wake must still reach the same page lease.
        await synchronizer.waitForSynchronizationCount(2)
        await wire.emitGroup(room: room, watermark: 8, events: [try appSubscriptionEvent(8)])
        try await waitForSubscriptionPage { await synchronizer.liveApplications() == 1 }
        #expect(await synchronizer.synchronizations() == 2)
        let secondRun = Task { try await owner.run(connectionID: UUID()) }
        _ = await firstRun.result
        await synchronizer.waitForSynchronizationCount(3)
        await wire.emitGroup(room: room, watermark: 9, events: [try appSubscriptionEvent(9)])
        try await waitForSubscriptionPage { await synchronizer.liveApplications() == 2 }
        #expect(await wire.count("subscribe-room") == 2)
        // The base adapter never owns a wire subscription in the new path.
        #expect(await synchronizer.subscribedRoomIDs().isEmpty)
        page.cancel()
        await page.value
        await wire.waitFor("unsubscribe-room", count: 1)
        secondRun.cancel()
        _ = await secondRun.result
    }

    @Test(.timeLimit(.minutes(1))) func sharedActivityRoutesRoomsAndSurvivesOneSceneClosing() async throws {
        let wire = AppSubscriptionWire()
        let owner = makeAppSubscriptionOwner(wire)
        let room = try RoomID("activity-room")
        func makeStore(_ id: String) -> ConversationDetailStore {
            makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
                                        sender: nil, userID: "current-user", roomID: id, roomSubscriptions: owner)
        }
        let first = makeStore(room.rawValue)
        let second = makeStore(room.rawValue)
        let other = makeStore("other-room")
        let firstPage = Task { await first.liveActivity.observe() }
        let secondPage = Task { await second.liveActivity.observe() }
        let otherPage = Task { await other.liveActivity.observe() }
        let firstRun = Task { try await owner.run(connectionID: UUID()) }
        try await waitForSubscriptionPage { first.liveActivity.peerPresence != nil && second.liveActivity.peerPresence != nil && other.liveActivity.peerPresence != nil }
        try await wire.emitTyping(room: room)
        try await waitForSubscriptionPage { !first.liveActivity.typingUserIDs.isEmpty && !second.liveActivity.typingUserIDs.isEmpty }
        #expect(other.liveActivity.typingUserIDs.isEmpty)
        #expect(await wire.count("subscribe-typing") == 2)
        firstPage.cancel()
        await firstPage.value
        #expect(await wire.count("unsubscribe-typing") == 0)
        second.composer.draft = "typing before reconnect"
        second.liveActivity.updateTyping(for: second.composer.draft)
        await wire.waitFor("set-typing", count: 1)
        firstRun.cancel()
        _ = await firstRun.result
        try await waitForSubscriptionPage { second.liveActivity.typingUserIDs.isEmpty && second.liveActivity.peerPresence == nil && other.liveActivity.peerPresence == nil }
        let secondRun = Task { try await owner.run(connectionID: UUID()) }
        try await waitForSubscriptionPage { second.liveActivity.peerPresence != nil && other.liveActivity.peerPresence != nil }
        try await wire.emitTyping(room: room)
        try await waitForSubscriptionPage { !second.liveActivity.typingUserIDs.isEmpty }
        #expect(first.liveActivity.typingUserIDs.isEmpty && first.liveActivity.peerPresence == nil)
        #expect(await wire.count("subscribe-typing") == 4)
        #expect(await wire.count("set-typing") == 1)
        second.composer.draft += " with a new keystroke"
        second.liveActivity.updateTyping(for: second.composer.draft)
        await wire.waitFor("set-typing", count: 2)
        secondPage.cancel()
        otherPage.cancel()
        await secondPage.value
        await otherPage.value
        await wire.waitFor("unsubscribe-typing", count: 2)
        secondRun.cancel()
        _ = await secondRun.result
    }

    private func waitForSubscriptionPage(_ predicate: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !(await predicate()), clock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        #expect(await predicate())
    }

    @Test func messageSearchStorePublishesHitsAndPreservesTheNextPageCursor() async throws {
        let roomID: RoomID = try .init("00000000-0000-0000-0000-000000000f01")
        let messageID: MessageID = try .init("00000000-0000-0000-0000-000000000f02")
        let senderID: UserID = try .init("00000000-0000-0000-0000-000000000f03")
        let hit = MessageSearchHit(
            messageID: messageID,
            roomID: roomID,
            roomSequence: 9,
            senderUserID: senderID,
            text: "你好，搜索结果",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let searcher = MessageSearchFake(result: .success(.init(hits: [hit], nextCursor: nil)))
        let store = ConversationSearchStore(searcher: searcher)
        store.query = "你好"

        await store.search()

        #expect(store.state == .loaded)
        #expect(store.hits == [hit])
        #expect(!store.canLoadMore)
        #expect(await searcher.requests().map(\.query) == ["你好"])
    }

    @Test func messageSearchStorePassesTheSelectedSenderFilter() async throws {
        let senderID: UserID = try .init("00000000-0000-0000-0000-000000000f04")
        let searcher = MessageSearchFake(result: .success(.init(hits: [], nextCursor: nil)))
        let store = ConversationSearchStore(searcher: searcher)
        store.query = "你好"
        store.filterToSender(senderID)

        await store.search()

        #expect(await searcher.requests().map(\.senderUserID) == [senderID])
    }

    @Test func typingStateExpiresAndAnOlderLeaseCannotClearANewerOne() throws {
        let roomID: RoomID = try .init("00000000-0000-0000-0000-000000000f05")
        let peerID: UserID = try .init("00000000-0000-0000-0000-000000000f06")
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil,
            userID: "current-user",
            roomID: roomID.rawValue
        )
        let firstExpiry = now.addingTimeInterval(3)
        let secondExpiry = now.addingTimeInterval(6)

        store.liveActivity.applyTypingState(.init(roomID: roomID, userID: peerID, isTyping: true, expiresAt: firstExpiry), now: now)
        store.liveActivity.applyTypingState(.init(roomID: roomID, userID: peerID, isTyping: true, expiresAt: secondExpiry), now: now)
        store.liveActivity.expireTypingState(for: peerID, expectedExpiry: firstExpiry)
        #expect(store.liveActivity.typingUserIDs == [peerID])

        store.liveActivity.expireTypingState(for: peerID, expectedExpiry: secondExpiry)
        #expect(store.liveActivity.typingUserIDs.isEmpty)
    }

    @Test func conversationListSeparatesArchivedItemsFromTheInbox() async {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let source = ConversationDataSourceFake(
            summaries: [
                .init(id: "inbox", title: "收件箱", preview: "消息", lastActivity: date, isOutgoing: false, kind: .unknown),
                .init(id: "archive", title: "归档", preview: "消息", lastActivity: date, isOutgoing: false, kind: .unknown, isArchived: true)
            ],
            messages: []
        )
        let store = makeConversationListStore(dataSource: source, userID: "current-user")

        await store.refresh()
        #expect(store.visibleItems.map(\.id) == ["inbox"])
        await store.toggleArchivedConversations()
        #expect(store.visibleItems.map(\.id) == ["archive"])
    }

    @Test func conversationListLoadsAllSummariesWithoutDuplicates() async {
        let summaries = (1 ... 51).map { index in
            ConversationListItem(
                id: String(format: "00000000-0000-0000-0000-%012d", index),
                title: "Room \(index)",
                preview: "Message",
                lastActivity: Date(timeIntervalSince1970: TimeInterval(1_750_000_000 + index)),
                isOutgoing: false,
                kind: .unknown
            )
        }
        let source = ConversationDataSourceFake(summaries: summaries, messages: [])
        let store = makeConversationListStore(dataSource: source, userID: "current-user")

        await store.refresh()
        #expect(store.items.count == 51)
        #expect(Set(store.items.map(\.id)).count == 51)
        await store.refresh()
        #expect(store.items.count == 51)
    }

    @Test func conversationRefreshRetainsFullListWhileReading() async {
        let summaries = (1...151).map { index in
            ConversationListItem(id: String(format: "00000000-0000-0000-0000-%012d", index), title: "Room \(index)", preview: "Message",
                lastActivity: Date(timeIntervalSince1970: Double(index)), isOutgoing: false, kind: .unknown)
        }
        let source = ConversationDataSourceFake(summaries: summaries, messages: [])
        let store = makeConversationListStore(dataSource: source, userID: "current-user")
        await store.refresh()
        let loadedIDs = store.items.map(\.id)
        #expect(loadedIDs.count == 151)
        await source.pauseNextSummaryRead()
        let refreshing = Task { await store.refresh() }
        await source.waitForPausedSummaryRead()
        #expect(store.state == .loaded)
        #expect(store.items.map(\.id) == loadedIDs)
        await source.resumeSummaryRead()
        await refreshing.value
        #expect(store.items.map(\.id) == loadedIDs)
        await source.removeSummary(id: loadedIDs[75])
        await store.refresh()
        #expect(store.items.count == 150)
        #expect(!store.items.contains { $0.id == loadedIDs[75] })
        await store.refresh(resetWindow: true)
        #expect(store.items.count == 150)
    }

    @Test func oldConversationRefreshCannotOverwriteNewerSnapshot() async {
        let source = ConversationDataSourceFake(summaries: [
            .init(id: "room", title: "Room", preview: "Message", lastActivity: .now, isOutgoing: false, kind: .unknown)
        ], messages: [])
        let store = makeConversationListStore(dataSource: source, userID: "current-user")
        await store.refresh()
        await source.pauseNextSummaryRead()
        let oldRefresh = Task { await store.refresh() }
        await source.waitForPausedSummaryRead()
        await source.removeSummary(id: "room")
        await store.refresh()
        await source.resumeSummaryRead()
        await oldRefresh.value
        #expect(store.items.isEmpty)
        #expect(store.state == .loaded)
    }

    @Test func messageSearchStoreShowsIndexingUntilTheBackgroundBuildCompletes() async {
        let searcher = MessageSearchFake(result: .failure(.indexUnavailable(.building)))
        let store = ConversationSearchStore(searcher: searcher)
        store.query = "你好"

        await store.search()

        #expect(store.state == .indexing)
        #expect(store.hits.isEmpty)
    }

    @Test func currentConversationMessageSearchUsesTheRoomScope() async throws {
        let roomID: RoomID = try .init("00000000-0000-0000-0000-000000000f11")
        let searcher = MessageSearchFake(result: .success(.init(hits: [], nextCursor: nil)))
        let detail = makeConversationDetailStore(
            dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            messageSearcher: searcher,
            sender: nil,
            userID: "current-user",
            roomID: roomID.rawValue
        )
        let store = try #require(detail.messageSearchStore())
        store.query = "你好"

        await store.search()

        #expect(await searcher.requests().map(\.scope) == [.room(roomID)])
    }

    @Test func forbiddenGroupSubscriptionPersistsRevokedAccessWithoutErasingCapacityClass() async throws {
        let roomID = try RoomID("00000000-0000-0000-0000-000000000f21")
        let databaseURL = FileManager.default.temporaryDirectory
            .appending(path: "im-group-access-\(UUID().uuidString).sqlite")
        let localStore = try await LocalStoreBootstrapper(
            bindingStore: RuntimeInstallationBindingStoreFake(),
            makeBinding: {
                .init(value: UUID(uuidString: "00000000-0000-0000-0000-000000000f22")!)
            }
        ).open(
            databaseURL: databaseURL
        )
        let profile = try ClientSyncRecord(
            sequence: 1,
            sourceEventID: .init("00000000-0000-0000-0000-000000000f23"),
            projectionKind: "membership",
            payload: testPersonalSyncPayloadData(projectionKind: "membership", [
                "event_type": "membership_changed",
                "room_id": roomID.rawValue,
                "title": "已撤销事件权限的普通群",
                "owner_user_id": "00000000-0000-0000-0000-000000000f24",
                "target_user_id": "00000000-0000-0000-0000-000000000f25",
                "action": "remove",
                "membership_revision": 2,
                "capacity_class": "standard",

                "created_at_ms": 1_750_000_000_000,
                "server_created_at_ms": 1_750_000_001_000,
            ])
        )
        _ = try await localStore.apply(.init(
            generation: 1,
            records: [profile],
            nextSyncToken: .init("runtime-access-token"),
            receipt: .init("runtime-access-receipt"),
            hasMore: false,
            capabilityProfile: "base"
        ))

        let eventTransport = UnusedGroupEventTransportFake()
        let subscriptionTransport = ForbiddenGroupEventSubscriptionTransportFake()
        let synchronizer = RealtimeActiveHybridGroupSynchronizer(
            groupEventSync: .init(transport: eventTransport, store: localStore),
            localStore: localStore,
            subscriptionTransport: subscriptionTransport,
            wakeSource: UnusedGroupEventWakeSourceFake()
        )

        #expect(try await synchronizer.subscribe(roomID: roomID.rawValue) == .notHybridRoom)
        #expect(try await localStore.groupEventAccess(roomID: roomID) == .init(
            isAuthorized: false
        ))

        // A second foreground attempt observes durable local revocation and
        // never enters a FORBIDDEN network loop.
        #expect(try await synchronizer.subscribe(roomID: roomID.rawValue) == .notHybridRoom)
        #expect(await subscriptionTransport.requestCount() == 1)
    }

    @Test func contiguousHybridLiveBatchCommitsInOneDurableCursorStep() async throws {
        let roomID = try RoomID("00000000-0000-0000-0000-000000000f31")
        let databaseURL = FileManager.default.temporaryDirectory
            .appending(path: "im-live-batch-\(UUID().uuidString).sqlite")
        let localStore = try await LocalStoreBootstrapper(
            bindingStore: RuntimeInstallationBindingStoreFake(),
            makeBinding: {
                .init(value: UUID(uuidString: "00000000-0000-0000-0000-000000000f32")!)
            }
        ).open(databaseURL: databaseURL)
        let membership = try ClientSyncRecord(
            sequence: 1,
            sourceEventID: .init("00000000-0000-0000-0000-000000000f33"),
            projectionKind: "membership",
            payload: testPersonalSyncPayloadData(projectionKind: "membership", [
                "event_type": "membership_changed",
                "room_id": roomID.rawValue,
                "title": "批量实时事件大群",
                "owner_user_id": "00000000-0000-0000-0000-000000000f34",
                "target_user_id": "00000000-0000-0000-0000-000000000f35",
                "action": "add",
                "membership_revision": 2,
                "capacity_class": "large",

                "created_at_ms": 1_750_000_000_000,
                "server_created_at_ms": 1_750_000_001_000,
            ])
        )
        _ = try await localStore.apply(.init(
            generation: 1,
            records: [membership],
            nextSyncToken: .init("live-batch-token"),
            receipt: .init("live-batch-receipt"),
            hasMore: false,
            capabilityProfile: "base"
        ))

        let events = try (UInt64(1) ... 2).map { sequence in
            try ClientGroupEvent(
                sourceEventID: try .init(
                    String(format: "00000000-0000-0000-0000-%012llu", 0xf40 + sequence)
                ),
                roomSequence: sequence,
                projectionKind: "message",
                payload: try testRoomEventPayloadData([
                    "event_type": "message.accepted",
                    "message_id": String(
                        format: "00000000-0000-0000-0000-%012llu",
                        0xf50 + sequence
                    ),
                    "room_id": roomID.rawValue,
                    "room_sequence": sequence,
                    "message_revision": 1,
                    "sender_user_id": "00000000-0000-0000-0000-000000000f36",
                    "text": "live-\(sequence)",
                    "mention_user_ids": [],
                    "mentions_everyone": false,
                    "server_created_at_ms": 1_750_000_002_000 + sequence,
                ])
            )
        }
        let eventTransport = UnusedGroupEventTransportFake()
        let synchronizer = RealtimeActiveHybridGroupSynchronizer(
            groupEventSync: .init(transport: eventTransport, store: localStore),
            localStore: localStore,
            subscriptionTransport: ForbiddenGroupEventSubscriptionTransportFake(),
            wakeSource: UnusedGroupEventWakeSourceFake()
        )

        #expect(try await synchronizer.applyLiveEvent(.init(
            roomID: roomID.rawValue,
            highWatermark: 2,
            liveEvents: events
        )))
        #expect(try await localStore.groupEventCursor(roomID: roomID) == 2)
        #expect(try await localStore.messages(in: roomID).map(\.text) == ["live-1", "live-2"])
    }
}

@MainActor
extension ConversationStoreTests {
    @Test("清除公告提交空正文和当前版本，清除后保留版本用于再次发布")
    func clearAnnouncementKeepsRevision() async throws {
        let room = RoomID(uuid: UUID())
        let access = AnnouncementAccessFake(value: .init(roomID: room, body: "existing", revision: 7, updatedAt: .now))
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let store = makeConversationDetailStore(dataSource: source,
            sender: nil, groupAnnouncementReader: access, groupAnnouncementManager: access,
            userID: "current-user", roomID: room.rawValue, kind: .group)
        await store.refresh()
        #expect(await store.groupManagement.clearGroupAnnouncement())
        #expect(await access.lastBody == "")
        #expect(await access.lastExpectedRevision == 7)
        #expect(store.groupManagement.groupAnnouncement?.body == "" && store.groupManagement.groupAnnouncement?.revision == 8)
        #expect(await store.groupManagement.saveGroupAnnouncement("replacement"))
        #expect(await access.lastExpectedRevision == 8)
        #expect(store.groupManagement.groupAnnouncement?.body == "replacement")
        #expect(!(await store.groupManagement.saveGroupAnnouncement(" \n ")))
        #expect(await source.messageRequestCount() == 1)
    }

    @Test("receipt reset waits for a cancelled transport and cannot publish the old page", arguments: [false, true])
    func readReceiptResetFencesOldPage(sameMessage: Bool) async throws {
        let room = RoomID(uuid: UUID()), gate = ReceiptPageTestGate()
        let reader = ReceiptPageTestReader(gate: gate)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, groupReadReceiptReader: reader, userID: "current-user", roomID: room.rawValue, kind: .group)
        let firstMessage = receiptTestMessage(), secondMessage = sameMessage ? firstMessage : receiptTestMessage()
        let first = Task { await store.groupReadReceipts.loadReaders(for: firstMessage, reset: true) }
        await gate.entered()
        let second = Task { await store.groupReadReceipts.loadReaders(for: secondMessage, reset: true) }
        await gate.cancelled()
        #expect(store.groupReadReceipts.page == nil)
        #expect(await reader.calls == 1)
        #expect(store.groupReadReceipts.isLoading)
        await gate.release()
        await first.value; await second.value
        #expect(await reader.calls == 2)
        #expect(store.groupReadReceipts.page?.messageID.rawValue == secondMessage.id)
        #expect(store.groupReadReceipts.page?.readers == [.init(userID: reader.currentUser)])
        #expect(!store.groupReadReceipts.isLoading)
        #expect(store.groupReadReceipts.feedback == nil)
    }

    @Test("closing a receipt sheet drains its non-cooperative read and discards its result")
    func readReceiptCancellationDrains() async throws {
        let gate = ReceiptPageTestGate(), reader = ReceiptPageTestReader(gate: gate)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, groupReadReceiptReader: reader, userID: "current-user", roomID: UUID().uuidString, kind: .group)
        let load = Task { await store.groupReadReceipts.loadReaders(for: receiptTestMessage(), reset: true) }
        await gate.entered()
        load.cancel()
        await gate.cancelled()
        #expect(store.groupReadReceipts.isLoading)
        await gate.release()
        await load.value
        #expect(!store.groupReadReceipts.isLoading)
        #expect(store.groupReadReceipts.page == nil)
        #expect(store.groupReadReceipts.feedback == nil)
    }

    @Test("reader retention is bounded and returning to the first page resets the window")
    func readReceiptWindowIsBounded() async throws {
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, groupReadReceiptReader: ReceiptWindowTestReader(), userID: "current-user",
            roomID: UUID().uuidString, kind: .group)
        let message = receiptTestMessage()
        for index in 0..<11 { await store.groupReadReceipts.loadReaders(for: message, reset: index == 0) }
        #expect(store.groupReadReceipts.page?.readers.count == 1_000)
        #expect(store.groupReadReceipts.hasEarlierReaders)
        #expect(store.groupReadReceipts.page?.readers.first?.userID.rawValue.hasSuffix("000000000101") == true)
        #expect(store.groupReadReceipts.page?.nextCursor == nil)
        await store.groupReadReceipts.loadReaders(for: message, reset: true)
        #expect(store.groupReadReceipts.page?.readers.count == 100)
        #expect(!store.groupReadReceipts.hasEarlierReaders)
        #expect(store.groupReadReceipts.page?.readers.first?.userID.rawValue.hasSuffix("000000000001") == true)
    }

    @Test("directory IDs produce only a group-scoped profile lookup")
    func groupDirectoryProfileKey() throws {
        let room = RoomID(uuid: UUID()), target = UserID(uuid: UUID())
        for kind in [ConversationKind.group, .direct(accountKind: .regular), .unknown] {
            let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
                sender: nil, userID: "current-user", roomID: room.rawValue, kind: kind)
            #expect(store.groupManagement.groupPresentationKey(for: target) == (kind == .group ? .init(userID: target, context: .room(room)) : nil))
            #expect(store.groupReadReceipts.presentationKey(for: target) == store.groupManagement.groupPresentationKey(for: target))
        }
    }

    private func receiptTestMessage() -> ConversationMessageItem {
        .init(id: UUID().uuidString, revision: 1, text: "Message", createdAt: .now, isOutgoing: true, isWithdrawn: false)
    }
}

private actor ReceiptPageTestGate {
    private let starts = AsyncStream<Void>.makeStream(), cancellations = AsyncStream<Void>.makeStream()
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation = $0; starts.continuation.yield(()) }
        } onCancel: { cancellations.continuation.yield(()) }
    }
    func entered() async { var iterator = starts.stream.makeAsyncIterator(); _ = await iterator.next() }
    func cancelled() async { var iterator = cancellations.stream.makeAsyncIterator(); _ = await iterator.next() }
    func release() { continuation?.resume(); continuation = nil }
}

private actor ReceiptPageTestReader: GroupReadReceiptReading {
    let currentUser = UserID(uuid: UUID()), oldUser = UserID(uuid: UUID())
    let gate: ReceiptPageTestGate
    private(set) var calls = 0
    init(gate: ReceiptPageTestGate) { self.gate = gate }
    func readers(roomID: String, messageID: String, cursor: String?) async throws -> ReadReceiptReadersPage {
        calls += 1
        let first = calls == 1
        if first { await gate.wait() }
        return try .init(roomID: .init(roomID), messageID: .init(messageID),
            readers: [.init(userID: first ? oldUser : currentUser)], nextCursor: nil)
    }
}

private struct ReceiptWindowTestReader: GroupReadReceiptReading {
    func readers(roomID: String, messageID: String, cursor: String?) throws -> ReadReceiptReadersPage {
        let offset = cursor.flatMap(Int.init) ?? 0
        return try .init(roomID: .init(roomID), messageID: .init(messageID), readers: (1...100).map { index in
            .init(userID: try .init(String(format: "00000000-0000-0000-0000-%012d", offset + index)))
        }, nextCursor: offset < 1_000 ? String(offset + 100) : nil)
    }
}

/// Test-only composition helpers keep individual tests focused on the one
/// capability they replace while production uses the grouped feature
/// environment directly.
@MainActor
private func makeConversationDetailStore(
    dataSource: any ConversationDataSource,
    messageSearcher: (any ConversationMessageSearching)? = nil,
    sender: (any ConversationSending)?,
    messageWithdrawer: (any MessageWithdrawing)? = nil,
    messageEditor: (any MessageEditing)? = nil,
    messageModerator: MessageModerationOperationService? = nil,
    readReceiptReporter: (any ConversationReadReporting)? = nil,
    favoriteSnapshots: FavoriteSnapshotService? = nil,
    groupMessagePinner: (any GroupMessagePinning)? = nil,
    messageForwarder: (any MessageForwarding)? = nil,
    forwardTargets: [ConversationForwardTarget] = [],
    groupAnnouncementReader: (any GroupAnnouncementReading)? = nil,
    groupAnnouncementManager: (any GroupAnnouncementManaging)? = nil,
    groupMemberRoleChanger: (any GroupMemberRoleChanging)? = nil,
    groupRolePolicyReader: (any GroupRolePolicyAccessing)? = PolicyRecoveryAccessFake(state: .init(policies: [], recovery: .ready)),
    groupRolePolicyChanger: (any GroupRolePolicyChanging)? = nil,
    groupReadReceiptReader: (any GroupReadReceiptReading)? = nil,
    conversationLiveActivity: (any ConversationLiveActivityManaging)? = nil,
    userID: String,
    roomID: String,
    title: String = "会话",
    kind: ConversationKind = .direct(accountKind: .regular),
    groupMemberDirectory: (any GroupMemberDirectoryReading)? = nil,
    groupMembershipChanger: (any GroupMembershipChanging)? = nil,
    groupMemberMuter: (any GroupMemberMuting)? = nil,
    moderatedGroupMemberRemover: (any ModeratedGroupMemberRemoving)? = nil,
    publicIdentityResolver: (any ConversationPublicIdentityResolving)? = nil,
    attachmentStager: (any ConversationAttachmentStaging)? = nil,
    resourceSender: (any DurableConversationSending)? = nil,
    mediaDownloader: (any ConversationMediaDownloading)? = nil,
    mediaThumbnails: LocalMediaThumbnailCache? = nil,
    projectionChangeNotifier: ProjectionChangeNotifier? = nil,
    activeHybridGroupSynchronizer: (any ActiveHybridGroupSynchronizing)? = nil,
    roomSubscriptions: RoomSubscriptionCoordinator? = nil,
    initialDraft: String? = nil,
    initialMentionHandles: String? = nil
) -> ConversationDetailStore {
    let environment = ConversationFeatureEnvironment(
        userID: userID,
        projections: .init(
            dataSource: dataSource,
            messageSearcher: messageSearcher,
            groupAnnouncementReader: groupAnnouncementReader,
            groupRolePolicyReader: groupRolePolicyReader
        ),
        messages: .init(
            sender: sender,
            withdrawer: messageWithdrawer,
            editor: messageEditor,
            readReceiptReporter: readReceiptReporter,
            favoriteSnapshots: favoriteSnapshots,
            moderator: messageModerator,
            groupPinner: groupMessagePinner,
            forwarder: messageForwarder
        ),
        groups: .init(
            announcementManager: groupAnnouncementManager,
            memberRoleChanger: groupMemberRoleChanger,
            rolePolicyChanger: groupRolePolicyChanger,
            readReceiptReader: groupReadReceiptReader,
            memberDirectory: groupMemberDirectory,
            membershipChanger: groupMembershipChanger,
            memberMuter: groupMemberMuter,
            moderatedMemberRemover: moderatedGroupMemberRemover
        ),
        discovery: .init(publicIdentityResolver: publicIdentityResolver),
        media: .init(
            attachmentStager: attachmentStager,
            resourceSender: resourceSender,
            downloader: mediaDownloader,
            thumbnails: mediaThumbnails
        ),
        runtime: .init(
            liveActivity: conversationLiveActivity,
            projectionChangeNotifier: projectionChangeNotifier,
            activeHybridGroupSynchronizer: activeHybridGroupSynchronizer,
            roomSubscriptions: roomSubscriptions
        )
    )
    return .init(
        environment: environment,
        context: .init(
            roomID: roomID,
            title: title,
            kind: kind,
            makeForwardTargets: { forwardTargets },
            initialDraft: initialDraft,
            initialMentionHandles: initialMentionHandles
        )
    )
}

@MainActor
private func makeConversationListStore(
    dataSource: any ConversationDataSource,
    messageSearcher: (any ConversationMessageSearching)? = nil,
    userID: String,
    sender: (any ConversationSending)? = nil,
    messageWithdrawer: (any MessageWithdrawing)? = nil,
    messageEditor: (any MessageEditing)? = nil,
    readReceiptReporter: (any ConversationReadReporting)? = nil,
    conversationStateChanger: (any ConversationStateChanging)? = nil,
    favoriteSnapshots: FavoriteSnapshotService? = nil,
    groupMessagePinner: (any GroupMessagePinning)? = nil,
    messageForwarder: (any MessageForwarding)? = nil,
    groupAnnouncementManager: (any GroupAnnouncementManaging)? = nil,
    groupMemberRoleChanger: (any GroupMemberRoleChanging)? = nil,
    groupRolePolicyChanger: (any GroupRolePolicyChanging)? = nil,
    groupReadReceiptReader: (any GroupReadReceiptReading)? = nil,
    conversationLiveActivity: (any ConversationLiveActivityManaging)? = nil,
    directConversationOpener: (any DirectConversationOpening)? = nil,
    publicIdentityResolver: (any ConversationPublicIdentityResolving)? = nil,
    groupConversationCreator: (any GroupConversationCreating)? = nil,
    groupMemberDirectory: (any GroupMemberDirectoryReading)? = nil,
    groupMembershipChanger: (any GroupMembershipChanging)? = nil,
    groupMemberMuter: (any GroupMemberMuting)? = nil,
    moderatedGroupMemberRemover: (any ModeratedGroupMemberRemoving)? = nil,
    attachmentStager: (any ConversationAttachmentStaging)? = nil,
    resourceSender: (any DurableConversationSending)? = nil,
    mediaDownloader: (any ConversationMediaDownloading)? = nil,
    projectionChangeNotifier: ProjectionChangeNotifier? = nil,
    activeHybridGroupSynchronizer: (any ActiveHybridGroupSynchronizing)? = nil
) -> ConversationListStore {
    .init(environment: .init(
        userID: userID,
        projections: .init(dataSource: dataSource, messageSearcher: messageSearcher),
        messages: .init(
            sender: sender,
            withdrawer: messageWithdrawer,
            editor: messageEditor,
            readReceiptReporter: readReceiptReporter,
            stateChanger: conversationStateChanger,
            favoriteSnapshots: favoriteSnapshots,
            groupPinner: groupMessagePinner,
            forwarder: messageForwarder
        ),
        groups: .init(
            announcementManager: groupAnnouncementManager,
            memberRoleChanger: groupMemberRoleChanger,
            rolePolicyChanger: groupRolePolicyChanger,
            readReceiptReader: groupReadReceiptReader,
            conversationCreator: groupConversationCreator,
            memberDirectory: groupMemberDirectory,
            membershipChanger: groupMembershipChanger,
            memberMuter: groupMemberMuter,
            moderatedMemberRemover: moderatedGroupMemberRemover
        ),
        discovery: .init(
            directConversationOpener: directConversationOpener,
            publicIdentityResolver: publicIdentityResolver
        ),
        media: .init(
            attachmentStager: attachmentStager,
            resourceSender: resourceSender,
            downloader: mediaDownloader
        ),
        runtime: .init(
            liveActivity: conversationLiveActivity,
            projectionChangeNotifier: projectionChangeNotifier,
            activeHybridGroupSynchronizer: activeHybridGroupSynchronizer
        )
    ))
}

private func testPresentation(for reference: MediaReference) throws -> MediaPresentation {
    try .init(
        mediaID: reference.mediaID,
        kind: .file,
        contentType: "application/octet-stream",
        byteCount: 0
    )
}

private actor ActiveHybridGroupSynchronizerFake: ActiveHybridGroupSynchronizing {
    private var outcomes: [ActiveHybridGroupSyncOutcome]
    private var roomIDs: [String] = []
    private var subscriptionRoomIDs: [String] = []

    init(outcomes: [ActiveHybridGroupSyncOutcome]) {
        self.outcomes = outcomes
    }

    func synchronizeOnePage(roomID: String) throws -> ActiveHybridGroupSyncOutcome {
        roomIDs.append(roomID)
        guard !outcomes.isEmpty else { return .notHybridRoom }
        return outcomes.removeFirst()
    }

    func subscribe(roomID: String) -> ActiveHybridGroupSubscriptionOutcome {
        subscriptionRoomIDs.append(roomID)
        return .notHybridRoom
    }
    func applyLiveEvent(_: ActiveHybridGroupWake) -> Bool { false }
    func nextWake() async throws -> ActiveHybridGroupWake { throw CancellationError() }
    func unsubscribe(roomID _: String) {}

    func requestedRoomIDs() -> [String] { roomIDs }
    func subscriptionRequests() -> [String] { subscriptionRoomIDs }
}

private actor SubscribedHybridGroupSynchronizerFake: ActiveHybridGroupSynchronizing {
    private let appliesLiveEvents: Bool
    private let failsFirstPull: Bool
    private var liveApplicationCount = 0
    private var synchronizationCount = 0
    private var wakeCount = 0
    private var synchronizationWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var wakeWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var wakeContinuation: CheckedContinuation<ActiveHybridGroupWake, Error>?
    private var subscribed: [String] = []
    private var unsubscribed: [String] = []

    init(appliesLiveEvents: Bool = false, failsFirstPull: Bool = false) {
        self.appliesLiveEvents = appliesLiveEvents
        self.failsFirstPull = failsFirstPull
    }

    func synchronizeOnePage(roomID _: String) throws -> ActiveHybridGroupSyncOutcome {
        synchronizationCount += 1
        resumeSynchronizationWaiters()
        if failsFirstPull && synchronizationCount == 1 {
            throw RealtimeTransportError.server(code: "UNAVAILABLE", retryable: true,
                retryAfterSeconds: 1, currentRevision: nil)
        }
        return .synchronized(appliedEventCount: 0, hasMore: false)
    }

    func subscribe(roomID: String) -> ActiveHybridGroupSubscriptionOutcome {
        subscribed.append(roomID)
        return .subscribed(highWatermark: 0)
    }

    func liveApplications() -> Int { liveApplicationCount }
    func applyLiveEvent(_ wake: ActiveHybridGroupWake) -> Bool {
        let applied = appliesLiveEvents && !wake.liveEvents.isEmpty
        if applied { liveApplicationCount += 1 }
        return applied
    }
    func nextWake() async throws -> ActiveHybridGroupWake {
        try Task.checkCancellation()
        wakeCount += 1
        resumeWakeWaiters()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    wakeContinuation = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelPendingWake() }
        }
    }

    func unsubscribe(roomID: String) { unsubscribed.append(roomID) }

    func waitForSynchronizationCount(_ expected: Int) async {
        guard synchronizationCount < expected else { return }
        await withCheckedContinuation { synchronizationWaiters.append((expected, $0)) }
    }

    func waitForWakeCount(_ expected: Int) async {
        guard wakeCount < expected else { return }
        await withCheckedContinuation { wakeWaiters.append((expected, $0)) }
    }

    func emitWake(_ wake: ActiveHybridGroupWake) {
        let continuation = wakeContinuation
        wakeContinuation = nil
        continuation?.resume(returning: wake)
    }

    func subscribedRoomIDs() -> [String] { subscribed }
    func unsubscribedRoomIDs() -> [String] { unsubscribed }
    func synchronizations() -> Int { synchronizationCount }

    private func cancelPendingWake() {
        let continuation = wakeContinuation
        wakeContinuation = nil
        continuation?.resume(throwing: CancellationError())
    }

    private func resumeSynchronizationWaiters() {
        let ready = synchronizationWaiters.filter { $0.0 <= synchronizationCount }
        synchronizationWaiters.removeAll { $0.0 <= synchronizationCount }
        for (_, continuation) in ready { continuation.resume() }
    }

    private func resumeWakeWaiters() {
        let ready = wakeWaiters.filter { $0.0 <= wakeCount }
        wakeWaiters.removeAll { $0.0 <= wakeCount }
        for (_, continuation) in ready { continuation.resume() }
    }
}

private actor ConversationDataSourceFake: ConversationDataSource {
    private var pausesHistory = false
    private var historyRead: CheckedContinuation<Void, Never>?
    private var historyWaiter: CheckedContinuation<Void, Never>?
    func pauseHistoryRead() { pausesHistory = true }
    func waitForHistoryRead() async {
        if historyRead != nil { return }
        await withCheckedContinuation { historyWaiter = $0 }
    }
    func resumeHistoryRead() { historyRead?.resume(); historyRead = nil }
    func roomLogHistoryIsIncomplete(roomID: String) async throws -> Bool {
        if pausesHistory {
            pausesHistory = false
            await withCheckedContinuation {
                historyRead = $0; historyWaiter?.resume(); historyWaiter = nil
            }
        }
        return false
    }
    private var summaries: [ConversationListItem]
    private var messages: [ConversationMessageItem]
    func replaceMessages(_ rows: [ConversationMessageItem]) { messages = rows }
    private var readCheckpoint: ConversationRoomReadCheckpoint = .unknown
    private var requestedMessageCount = 0
    private var failsSummaryRead = false
    func failNextSummaryRead() { failsSummaryRead = true }
    private var pausesSummaryRead = false
    private var pausedSummaryReadCount = 0
    private var summaryReads: [Int: CheckedContinuation<Void, Never>] = [:]
    private var summaryReadWaiters: [Int: CheckedContinuation<Void, Never>] = [:]

    func pauseNextSummaryRead() { pausesSummaryRead = true }
    func waitForPausedSummaryRead(_ index: Int = 0) async {
        guard summaryReads[index] == nil else { return }
        await withCheckedContinuation { summaryReadWaiters[index] = $0 }
    }
    func resumeSummaryRead(_ index: Int = 0) { summaryReads.removeValue(forKey: index)?.resume() }
    func removeSummary(id: String) { summaries.removeAll { $0.id == id } }
    func setReadCheckpoint(_ checkpoint: ConversationRoomReadCheckpoint) { readCheckpoint = checkpoint }

    init(summaries: [ConversationListItem], messages: [ConversationMessageItem]) {
        self.summaries = summaries
        self.messages = messages
    }

    func roomReadCheckpoint(roomID: String) async throws -> ConversationRoomReadCheckpoint {
        _ = try await roomLogHistoryIsIncomplete(roomID: roomID)
        return readCheckpoint
    }

    func conversationSummaryPage(
        for _: String,
        isArchived: Bool,
        before cursor: ClientConversationListCursor?,
        limit: Int
    ) async throws -> ConversationListPage {
        if failsSummaryRead { failsSummaryRead = false; throw SequencedStrangerMessagePreferenceReaderFailure.failed }
        if pausesSummaryRead {
            pausesSummaryRead = false
            let index = pausedSummaryReadCount
            pausedSummaryReadCount += 1
            await withCheckedContinuation {
                summaryReads[index] = $0
                summaryReadWaiters.removeValue(forKey: index)?.resume()
            }
        }
        let candidates = summaries
            .filter { $0.isArchived == isArchived }
            .filter { item in
                guard let cursor else { return true }
                if item.isPinned != cursor.isPinned { return !item.isPinned && cursor.isPinned }
                if item.lastActivity != cursor.lastActivity { return item.lastActivity < cursor.lastActivity }
                return item.id > cursor.roomID.rawValue
            }
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
                if lhs.lastActivity != rhs.lastActivity { return lhs.lastActivity > rhs.lastActivity }
                return lhs.id < rhs.id
            }
        let items = Array(candidates.prefix(limit))
        let nextCursor = candidates.count > limit ? try items.last.map {
            ClientConversationListCursor(
                isPinned: $0.isPinned,
                lastActivity: $0.lastActivity,
                roomID: try .init($0.id)
            )
        } : nil
        return .init(items: items, nextCursor: nextCursor)
    }

    func timelineWindow(in roomID: String, for userID: String, around messageID: String, before: Int, after: Int) async throws -> ConversationTimelineLocation {
        requestedMessageCount += 1
        let items = messages.sorted { $0.roomSequence < $1.roomSequence }
        guard let index = items.firstIndex(where: { $0.id == messageID }) else { return .unavailable }
        guard !items[index].isWithdrawn else { return .withdrawn }
        let lower = max(0, index - before), upper = min(items.count, index + after + 1)
        let selected = items[lower..<upper].map { ConversationTimelineItem.message($0, timelineSequence: $0.roomSequence) }
        let boundary = upper < items.count ? ConversationTimelineCursor(timelineSequence: items[upper].roomSequence, itemID: items[upper].id) : nil
        return .found(page: .init(items: selected, olderCursor: lower > 0 ? selected.first?.cursor : nil), newerBoundary: boundary)
    }

    func timelinePage(
        in roomID: String,
        for userID: String,
        before cursor: ConversationTimelineCursor?,
        limit: Int
    ) async throws -> ConversationTimelinePage {
        requestedMessageCount += 1
        return makeTimelinePage(messages: messages, before: cursor, limit: limit)
    }

    func messageRequestCount() -> Int { requestedMessageCount }
}

private actor MessageSearchFake: ConversationMessageSearching {
    private let result: Result<MessageSearchPage, MessageSearchError>
    private var receivedRequests: [MessageSearchRequest] = []

    init(result: Result<MessageSearchPage, MessageSearchError>) {
        self.result = result
    }

    func searchMessages(_ request: MessageSearchRequest) async throws -> MessageSearchPage {
        receivedRequests.append(request)
        return try result.get()
    }

    func requests() -> [MessageSearchRequest] { receivedRequests }
}

private actor SequencedConversationDataSource: ConversationDataSource {
    private var summaryRequestCount = 0
    private var summaryRequestWaiters: [CheckedContinuation<Void, Never>] = []
    private var summaryContinuations: [CheckedContinuation<ConversationListPage, Never>?] = []
    private var messageRequestCount = 0
    private var messageRequestWaiters: [CheckedContinuation<Void, Never>] = []
    private var messageContinuations: [CheckedContinuation<Result<[ConversationMessageItem], SequencedConversationDataSourceFailure>, Never>?] = []

    func conversationSummaryPage(
        for _: String,
        isArchived _: Bool,
        before _: ClientConversationListCursor?,
        limit _: Int
    ) async throws -> ConversationListPage {
        summaryRequestCount += 1
        let waiters = summaryRequestWaiters
        summaryRequestWaiters = []
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { continuation in
            summaryContinuations.append(continuation)
        }
    }

    func timelineWindow(in roomID: String, for userID: String, around messageID: String, before: Int, after: Int) async throws -> ConversationTimelineLocation {
        Issue.record("Refresh sequencing tests do not request timeline location")
        return .unavailable
    }

    func timelinePage(
        in _: String,
        for _: String,
        before cursor: ConversationTimelineCursor?,
        limit: Int
    ) async throws -> ConversationTimelinePage {
        messageRequestCount += 1
        let waiters = messageRequestWaiters
        messageRequestWaiters = []
        waiters.forEach { $0.resume() }
        let messages = try await withCheckedContinuation { continuation in
            messageContinuations.append(continuation)
        }.get()
        return makeTimelinePage(messages: messages, before: cursor, limit: limit)
    }

    func waitUntilSummaryRequestCount(_ expectedCount: Int) async {
        while summaryRequestCount < expectedCount {
            await withCheckedContinuation { summaryRequestWaiters.append($0) }
        }
    }

    func completeSummaryRequest(at index: Int, with items: [ConversationListItem]) {
        guard summaryContinuations.indices.contains(index), let continuation = summaryContinuations[index] else {
            return
        }
        summaryContinuations[index] = nil
        continuation.resume(returning: .init(items: items, nextCursor: nil))
    }

    func waitUntilMessageRequestCount(_ expectedCount: Int) async {
        while messageRequestCount < expectedCount {
            await withCheckedContinuation { messageRequestWaiters.append($0) }
        }
    }

    func completeMessageRequest(at index: Int, with messages: [ConversationMessageItem]) {
        guard messageContinuations.indices.contains(index), let continuation = messageContinuations[index] else {
            return
        }
        messageContinuations[index] = nil
        continuation.resume(returning: .success(messages))
    }

    func failMessageRequest(at index: Int) {
        guard messageContinuations.indices.contains(index), let continuation = messageContinuations[index] else {
            return
        }
        messageContinuations[index] = nil
        continuation.resume(returning: .failure(.failed))
    }
}

private enum SequencedConversationDataSourceFailure: Error, Sendable {
    case failed
}

private func makeTimelinePage(
    messages: [ConversationMessageItem],
    before cursor: ConversationTimelineCursor?,
    limit: Int
) -> ConversationTimelinePage {
    precondition(limit > 0)
    var candidates: [ConversationTimelineItem] = []
    candidates.reserveCapacity(messages.count)
    for message in messages {
        let item = ConversationTimelineItem.message(message, timelineSequence: message.roomSequence)
        if let cursor {
            let precedesSequence = item.timelineSequence < cursor.timelineSequence
            let precedesItem = item.timelineSequence == cursor.timelineSequence
                && item.storageItemID < cursor.itemID
            guard precedesSequence || precedesItem else { continue }
        }
        candidates.append(item)
    }
    candidates.sort { lhs, rhs in
        if lhs.timelineSequence != rhs.timelineSequence {
            return lhs.timelineSequence > rhs.timelineSequence
        }
        return lhs.storageItemID > rhs.storageItemID
    }
    let items = Array(candidates.prefix(limit).reversed())
    let olderCursor = candidates.count > limit ? items.first.map {
        ConversationTimelineCursor(timelineSequence: $0.timelineSequence, itemID: $0.storageItemID)
    } : nil
    return .init(items: items, olderCursor: olderCursor)
}

private actor ConversationSenderFake: ConversationSending {
    private let result: ConversationSendOutcome
    private var messages: [SentMessage] = []

    init(result: ConversationSendOutcome) {
        self.result = result
    }

    func send(text: String, media: [MediaReference], in roomID: String) async throws -> ConversationSendOutcome {
        messages.append(.init(text: text, media: media, roomID: roomID))
        return result
    }

    func send(text: String, media: [MediaReference], mentions: [MentionTarget], in roomID: String) async throws -> ConversationSendOutcome {
        messages.append(.init(text: text, media: media, roomID: roomID, mentions: mentions))
        return result
    }

    func send(text: String, media: [MediaReference], mentions: [MentionTarget], entities: [MessageEntity], replyTo: MessageReplyReference?, in roomID: String) async throws -> ConversationSendOutcome {
        messages.append(.init(text: text, media: media, roomID: roomID, mentions: mentions, entities: entities, replyTo: replyTo))
        return result
    }

    func sentMessages() -> [SentMessage] {
        messages
    }
}

private struct TrackedSender: ConversationSending, ConversationSendTracking {
    let base: SuspendingConversationSender
    let id = UUID()
    func enqueueTracked(text: String, mentions: [MentionTarget], entities: [MessageEntity],
                        replyTo: MessageReplyReference?, roomID: String) async throws -> UUID {
        _ = try await base.send(text: text, media: [], mentions: mentions, entities: entities, replyTo: replyTo, in: roomID)
        return id
    }
    func sendConfirmations(intentID: UUID) async -> AsyncThrowingStream<OperationExecutionState?, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func send(text: String, media: [MediaReference], in roomID: String) async throws -> ConversationSendOutcome {
        throw MessageServiceError.invalidInput
    }
    func send(text: String, media: [MediaReference], mentions: [MentionTarget], in roomID: String) async throws -> ConversationSendOutcome {
        throw MessageServiceError.invalidInput
    }
    func send(text: String, media: [MediaReference], mentions: [MentionTarget], entities: [MessageEntity],
              replyTo: MessageReplyReference?, in roomID: String) async throws -> ConversationSendOutcome {
        throw MessageServiceError.invalidInput
    }
}

private actor SuspendingConversationSender: ConversationSending {
    private let result: ConversationSendOutcome
    private var messages: [SentMessage] = []
    private var beganSending = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    init(result: ConversationSendOutcome = .accepted) { self.result = result }

    func send(text: String, media: [MediaReference], in roomID: String) async throws -> ConversationSendOutcome {
        try await send(text: text, media: media, mentions: [], in: roomID)
    }

    func send(text: String, media: [MediaReference], mentions: [MentionTarget], in roomID: String) async throws -> ConversationSendOutcome {
        messages.append(.init(text: text, media: media, roomID: roomID, mentions: mentions))
        beganSending = true
        startWaiter?.resume()
        startWaiter = nil
        await withCheckedContinuation { completion = $0 }
        return result
    }

    func send(text: String, media: [MediaReference], mentions: [MentionTarget], entities: [MessageEntity], replyTo: MessageReplyReference?, in roomID: String) async throws -> ConversationSendOutcome {
        messages.append(.init(text: text, media: media, roomID: roomID, mentions: mentions, entities: entities, replyTo: replyTo))
        beganSending = true
        startWaiter?.resume()
        startWaiter = nil
        await withCheckedContinuation { completion = $0 }
        return result
    }

    func waitUntilSending() async {
        guard !beganSending else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func complete() {
        completion?.resume()
        completion = nil
    }

    func sentMessages() -> [SentMessage] { messages }
}

private struct SentMessage: Equatable, Sendable {
    let text: String
    let media: [MediaReference]
    let roomID: String
    let mentions: [MentionTarget]
    let entities: [MessageEntity]
    let replyTo: MessageReplyReference?

    init(text: String, media: [MediaReference] = [], roomID: String, mentions: [MentionTarget] = [], entities: [MessageEntity] = [], replyTo: MessageReplyReference? = nil) {
        self.text = text
        self.media = media
        self.roomID = roomID
        self.mentions = mentions
        self.entities = entities
        self.replyTo = replyTo
    }
}

private actor ConversationAttachmentStagerFake: ConversationAttachmentStaging {
    private let result: Result<StagedConversationAttachment, Error>
    private var discarded: [StagedConversationAttachment] = []

    init(result: Result<StagedConversationAttachment, Error>) { self.result = result }

    func stageImportedFile(at _: URL, purpose: LocalResourceAssetPurpose) throws -> StagedConversationAttachment {
        try result.get()
    }

    func discard(_ attachment: StagedConversationAttachment) {
        discarded.append(attachment)
    }

    func discardedAttachments() -> [StagedConversationAttachment] { discarded }
}

private actor ConversationResourceSenderFake: DurableConversationSending {
    private let result: Result<Void, Error>
    private var attachments: [StagedConversationAttachment] = []
    private var rooms: [RoomID] = []
    init(result: Result<Void, Error>) { self.result = result }
    func freezeSend(text: String, mentions: [MentionTarget], replyTo: MessageReplyReference?,
                    roomID: RoomID, attachments: [StagedConversationAttachment]) throws {
        self.attachments += attachments
        rooms.append(roomID)
        try result.get()
    }
    func uploadedAttachments() -> [StagedConversationAttachment] { attachments }
    func frozenRooms() -> [RoomID] { rooms }
    func upload(_ attachment: StagedConversationAttachment, usage: ResourceUsage) throws -> MediaReference {
        Issue.record("chat attachments must use a room-bound send intent")
        throw AttachmentUploadFailure.failed
    }
    func copyAttachments(sources: [ResourceImportSource], to room: RoomID) throws { throw AttachmentUploadFailure.failed }
    func pending(in roomID: RoomID) -> [DurableConversationSendService.Pending] { [] }
    nonisolated func pendingPageUpdates(in roomID:RoomID,page:Int) -> AsyncThrowingStream<DurableConversationSendService.PendingPage,any Error> {
        AsyncThrowingStream { $0.yield(.init(items:[],hasNext:false));$0.finish() }
    }
    func retry(intentID: UUID) throws { throw AttachmentUploadFailure.failed }
    func cancel(intentID: UUID) throws { throw AttachmentUploadFailure.failed }
    func runRecovery() async throws {}
    func close() {}
}

private enum ConversationMediaDownloadFailure: Error, Sendable {
    case failed
}

private actor ConversationMediaDownloaderFake: ConversationMediaDownloading {
    private(set) var previewRequests = 0
    private(set) var requestedSizes: [MediaImagePreviewSize] = []
    func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) throws -> DownloadedConversationMedia {
        previewRequests += 1
        requestedSizes.append(size)
        guard let cached else { throw ConversationMediaDownloadFailure.failed }
        return cached
    }
    private(set) var cacheLookups = 0
    func cachedFile(_ media: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia? { cacheLookups += 1; return cached }
    func borrowCached(_ media: MediaReference, message: MediaMessageLocation?) throws -> ConversationMediaFileLease? { throw ConversationMediaDownloadFailure.failed }
    enum Result: Sendable {
        case success(DownloadedConversationMedia)
        case failure
    }

    private let result: Result
    private let cached: DownloadedConversationMedia?
    private let cachedPreview: DownloadedConversationMedia?
    func cachedImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) -> DownloadedConversationMedia? { cachedPreview }
    private var requestsValue: [MediaReference] = []

    private let presence: ResourceOriginalAvailability?
    func originalAvailability(_ media: MediaReference, message: MediaMessageLocation) -> ResourceOriginalAvailability? {
        presence
    }

    init(result: Result, cached: DownloadedConversationMedia? = nil, cachedPreview: DownloadedConversationMedia? = nil,
         presence: ResourceOriginalAvailability? = nil) {
        self.presence = presence
        self.result = result
        self.cached = cached
        self.cachedPreview = cachedPreview
    }

    private(set) var lastMessageLocation: MediaMessageLocation?
    private var denied = false
    func denyAccess() { denied = true }

    func playback(_ media: MediaReference, message: MediaMessageLocation) throws -> ResourcePlaybackSession? {
        if denied { throw ClientMediaTransferError.authorizationDenied }
        return nil
    }

    func download(_ media: MediaReference, message: MediaMessageLocation?) throws -> DownloadedConversationMedia {
        lastMessageLocation = message
        requestsValue.append(media)
        if denied { throw ClientMediaTransferError.authorizationDenied }
        switch result {
        case .success(let downloaded): return downloaded
        case .failure: throw ConversationMediaDownloadFailure.failed
        }
    }

    func requests() -> [MediaReference] { requestsValue }
}

private actor ConversationMediaCacheDiscardingFake: ConversationMediaDownloading, ConversationMediaCacheDiscarding {
    func cachedFile(_ media: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia? { nil }
    func borrowCached(_ media: MediaReference, message: MediaMessageLocation?) throws -> ConversationMediaFileLease? { throw ConversationMediaDownloadFailure.failed }
    private var discarded: [MediaReference] = []

    func download(_: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia {
        throw ConversationMediaDownloadFailure.failed
    }

    func invalidate(_ media: MediaReference, from message: MediaMessageLocation) {
        discarded.append(media)
    }

    func discardedReferences() -> [MediaReference] { discarded }
}

private actor PreviewWindowResolver: ClientMediaDownloadTargetResolver {
    private(set) var sizes: [MediaImagePreviewSize] = []
    var previewCalls: Int { sizes.count }
    private(set) var originalCalls = 0

    func resolveDownloadTarget(mediaID: MediaID, message: MediaMessageLocation?) throws -> ClientMediaTransferTarget {
        originalCalls += 1
        return try target()
    }

    func resolveImagePreviewTarget(mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) throws -> ClientMediaTransferTarget {
        sizes.append(size)
        let variant = try ResourceVariantDescriptor(
            key: .init(resource: .init(home: .room(message.roomID), mediaID: mediaID),
                       rendition: .derived(id: .init(uuid: try #require(mediaID.uuidValue)), version: .init(1))),
            checksum: .init(value: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a"), byteCount: 4)
        return try target(preview: variant)
    }

    private func target(preview: ResourceVariantDescriptor? = nil) throws -> ClientMediaTransferTarget {
        try .init(downloadPlan: .init(mode: .httpGet, url: #require(URL(string: "https://media.invalid/fixture")),
            expiresAt: .distantFuture, expectedByteCount: 4,
            checksum: .init(value: "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a")), preview: preview)
    }
}

private actor MediaDownloadTargetResolverFake: ClientMediaDownloadTargetResolver {
    private let target: ClientMediaTransferTarget
    private var requestsValue: [MediaID] = []

    init(target: ClientMediaTransferTarget) {
        self.target = target
    }

    func resolveDownloadTarget(mediaID: MediaID, message: MediaMessageLocation?) -> ClientMediaTransferTarget {
        requestsValue.append(mediaID)
        return target
    }

    func requests() -> [MediaID] { requestsValue }
}

private enum MediaByteTransferFakeFailure: Error, Sendable {
    case uploadIsUnexpected
}

private actor MediaByteTransferFake: ClientMediaByteTransfer {
    private let downloadedData: Data
    private var destinationsValue: [URL] = []

    init(downloadedData: Data) {
        self.downloadedData = downloadedData
    }

    func upload(fileURL _: URL, target _: ClientMediaTransferTarget) throws {
        throw MediaByteTransferFakeFailure.uploadIsUnexpected
    }

    func download(target _: ClientMediaTransferTarget, destinationURL: URL) throws {
        destinationsValue.append(destinationURL)
        try downloadedData.write(to: destinationURL)
    }

    func downloadDestinations() -> [URL] { destinationsValue }
}

private enum AttachmentUploadFailure: Error { case failed }

private actor MessageWithdrawerFake: MessageWithdrawing {
    struct Request: Equatable, Sendable {
        let messageID: String
        let roomID: String
        let expectedMessageRevision: UInt64
    }

    private let result: MessageWithdrawalOutcome
    private var requestsValue: [Request] = []

    init(result: MessageWithdrawalOutcome) { self.result = result }

    func withdraw(messageID: String, in roomID: String, expectedMessageRevision: UInt64) async throws -> MessageWithdrawalOutcome {
        requestsValue.append(.init(messageID: messageID, roomID: roomID, expectedMessageRevision: expectedMessageRevision))
        return result
    }

    func requests() -> [Request] { requestsValue }
}

private actor SuspendingMessageWithdrawer: MessageWithdrawing {
    private let result: MessageWithdrawalOutcome
    private var requestsValue: [MessageWithdrawerFake.Request] = []
    private var requestWaiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    init(result: MessageWithdrawalOutcome) {
        self.result = result
    }

    func withdraw(messageID: String, in roomID: String, expectedMessageRevision: UInt64) async throws -> MessageWithdrawalOutcome {
        requestsValue.append(.init(messageID: messageID, roomID: roomID, expectedMessageRevision: expectedMessageRevision))
        requestWaiter?.resume()
        requestWaiter = nil
        await withCheckedContinuation { completion = $0 }
        return result
    }

    func waitUntilRequested() async {
        guard requestsValue.isEmpty else { return }
        await withCheckedContinuation { requestWaiter = $0 }
    }

    func complete() {
        completion?.resume()
        completion = nil
    }

    func requests() -> [MessageWithdrawerFake.Request] { requestsValue }
}

private actor SuspendingGroupMessagePinner: GroupMessagePinning {
    private(set) var requestCount = 0
    private var waiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    func pinBaseline(roomID: String, messageID: String) async throws -> PinnedMessageBaseline {
        requestCount += 1
        waiter?.resume()
        waiter = nil
        await withCheckedContinuation { completion = $0 }
        try Task.checkCancellation()
        return try .init(roomID: .init(roomID), messageID: .init(messageID), isPinned: false, roomSequence: 4)
    }

    func setPinned(roomID: String, messageID: String, isPinned: Bool, expectedRoomSequence: UInt64) async throws -> ConversationCapabilityOutcome {
        Issue.record("This fixture must not submit a pin without an explicit confirmation")
        return .rejected(code: "UNEXPECTED_SUBMIT")
    }

    func waitUntilRequested() async {
        guard requestCount == 0 else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func complete() { completion?.resume(); completion = nil }
}

private actor MessageEditorFake: MessageEditing {
    struct Request: Equatable, Sendable {
        let messageID: String
        let roomID: String
        let expectedMessageRevision: UInt64
        let text: String
    }

    private let result: MessageEditOutcome
    private var requestsValue: [Request] = []

    init(result: MessageEditOutcome) { self.result = result }

    func edit(messageID: String, in roomID: String, expectedMessageRevision: UInt64, text: String) async throws -> MessageEditOutcome {
        requestsValue.append(.init(messageID: messageID, roomID: roomID, expectedMessageRevision: expectedMessageRevision, text: text))
        return result
    }

    func requests() -> [Request] { requestsValue }
}

private actor ConversationReadReporterFake: ConversationReadReporting {
    struct Request: Equatable, Sendable {
        let roomID: String
        let roomSequence: UInt64
    }

    private let result: ReadReceiptReportOutcome
    private var requestsValue: [Request] = []

    init(result: ReadReceiptReportOutcome) { self.result = result }

    func recordReadThrough(roomID: String, roomSequence: UInt64) async throws -> ReadReceiptReportOutcome {
        requestsValue.append(.init(roomID: roomID, roomSequence: roomSequence))
        return result
    }

    func requests() -> [Request] { requestsValue }
}

private actor DirectConversationOpenerFake: DirectConversationOpening {
    private let roomID: String
    private var openedTargets: [String] = []

    init(roomID: String) {
        self.roomID = roomID
    }

    func openConversation(with publicIdentity: PublicIdentity) async throws -> String {
        openedTargets.append(publicIdentity.userID.rawValue)
        return roomID
    }

    func targets() -> [String] {
        openedTargets
    }
}

private actor SuspendingDirectConversationOpener: DirectConversationOpening {
    private let roomID: String
    private var count = 0
    private var openingWaiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    init(roomID: String) {
        self.roomID = roomID
    }

    func openConversation(with _: PublicIdentity) async throws -> String {
        count += 1
        openingWaiter?.resume()
        openingWaiter = nil
        await withCheckedContinuation { completion = $0 }
        return roomID
    }

    func waitUntilOpening() async {
        guard completion == nil else { return }
        await withCheckedContinuation { openingWaiter = $0 }
    }

    func complete() {
        completion?.resume()
        completion = nil
    }

    func openingCount() -> Int { count }
}

private actor ConversationPublicIdentityResolverFake: ConversationPublicIdentityResolving {
    private let values: [String: String]

    init(values: [String: String]) { self.values = values }

    func resolve(handle: String) async throws -> PublicIdentity {
        let normalized = try PublicHandle(handle).rawValue
        guard let userID = values[normalized] else { throw PublicIdentityDirectoryClientError.notFound }
        return try .init(userID: .init(userID), handle: .init(normalized), displayName: normalized, accountKind: .regular)
    }
}

private actor SuspendingConversationPublicIdentityResolver: ConversationPublicIdentityResolving {
    private var beganResolving = false
    private var startWaiter: CheckedContinuation<Void, Never>?

    func resolve(handle _: String) async throws -> PublicIdentity {
        beganResolving = true
        startWaiter?.resume()
        startWaiter = nil
        try await Task.sleep(for: .seconds(60))
        return try .init(userID: .init("other-user"), handle: .init("other_user"), displayName: "Other", accountKind: .regular)
    }

    func waitUntilResolving() async {
        guard !beganResolving else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }
}

private actor CancellationIgnoringConversationPublicIdentityResolver: ConversationPublicIdentityResolving {
    private var beganResolving = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var resolutionContinuation: CheckedContinuation<Void, Never>?

    func resolve(handle _: String) async throws -> PublicIdentity {
        beganResolving = true
        startWaiter?.resume()
        startWaiter = nil
        await withCheckedContinuation { resolutionContinuation = $0 }
        return try .init(userID: .init("other-user"), handle: .init("other_user"), displayName: "Other", accountKind: .regular)
    }

    func waitUntilResolving() async {
        guard !beganResolving else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func completeResolution() {
        resolutionContinuation?.resume()
        resolutionContinuation = nil
    }
}

private actor GroupConversationCreatorFake: GroupConversationCreating {
    private let result: GroupConversationCreationOutcome
    private var restoredStatus: RestoredGroupConversationCreationStatus?
    private var requestsValue: [Request] = []
    private var cancelledOperationIDsValue: [String] = []
    init(result: GroupConversationCreationOutcome, restoredStatus: RestoredGroupConversationCreationStatus? = nil) {
        self.result = result
        self.restoredStatus = restoredStatus
    }
    func createConversation(title: String, initialMemberUserIDs: [String]) async throws -> GroupConversationCreationOutcome {
        requestsValue.append(.init(title: title, memberUserIDs: initialMemberUserIDs))
        return result
    }
    func cancelConversationCreation(operationID: String) async throws -> GroupConversationCancellationOutcome {
        cancelledOperationIDsValue.append(operationID)
        return .queuedForRetry
    }
    func setRestoredStatus(_ value: RestoredGroupConversationCreationStatus) { restoredStatus = value }
    func restoredCreationStatus() async throws -> RestoredGroupConversationCreationStatus? { restoredStatus }
    func requests() -> [Request] { requestsValue }
    func cancelledOperationIDs() -> [String] { cancelledOperationIDsValue }
    struct Request: Equatable, Sendable { let title: String; let memberUserIDs: [String] }
}

private actor SuspendingGroupConversationCreator: GroupConversationCreating {
    private let result: GroupConversationCreationOutcome
    private var count = 0
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    init(result: GroupConversationCreationOutcome) {
        self.result = result
    }

    func createConversation(
        title _: String,
        initialMemberUserIDs _: [String]
    ) async throws -> GroupConversationCreationOutcome {
        count += 1
        startWaiter?.resume()
        startWaiter = nil
        await withCheckedContinuation { completion = $0 }
        return result
    }

    func cancelConversationCreation(operationID _: String) async throws -> GroupConversationCancellationOutcome { .queuedForRetry }
    func restoredCreationStatus() async throws -> RestoredGroupConversationCreationStatus? { nil }

    func waitUntilCreating() async {
        guard count == 0 else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func complete() {
        completion?.resume()
        completion = nil
    }

    func creationCount() -> Int { count }
}

private actor GroupMemberDirectoryFake: GroupMemberDirectoryReading {
    private let pages: [String?: GroupMemberPage]
    private var cursors: [String?] = []

    init(pages: [String?: GroupMemberPage]) {
        self.pages = pages
    }

    func members(in roomID: String, cursor: String?) async throws -> GroupMemberPage {
        cursors.append(cursor)
        guard let page = pages[cursor] else { throw CancellationError() }
        return page
    }

    func requestedCursors() -> [String?] { cursors }
}

private actor SuspendingGroupMemberDirectory: GroupMemberDirectoryReading {
    private let page: GroupMemberPage
    private let refreshedPage: GroupMemberPage?
    private var cursors: [String?] = []
    private var requestWaiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    init(page: GroupMemberPage, refreshedPage: GroupMemberPage? = nil) {
        self.page = page
        self.refreshedPage = refreshedPage
    }

    func members(in _: String, cursor: String?) async throws -> GroupMemberPage {
        cursors.append(cursor)
        if cursors.count > 1 { return refreshedPage ?? page }
        requestWaiter?.resume()
        requestWaiter = nil
        await withCheckedContinuation { completion = $0 }
        return page
    }

    func waitUntilRequested() async {
        guard !cursors.isEmpty else {
            await withCheckedContinuation { requestWaiter = $0 }
            return
        }
    }

    func complete() {
        completion?.resume()
        completion = nil
    }

    func requestedCursors() -> [String?] { cursors }
}

private actor ScriptedGroupMemberDirectory: GroupMemberDirectoryReading {
    private var results: [Result<GroupMemberPage, RealtimeTransportError>]
    private var cursors: [String?] = []

    init(results: [Result<GroupMemberPage, RealtimeTransportError>]) {
        self.results = results
    }

    func members(in _: String, cursor: String?) async throws -> GroupMemberPage {
        cursors.append(cursor)
        guard !results.isEmpty else { throw CancellationError() }
        return try results.removeFirst().get()
    }

    func requestedCursors() -> [String?] { cursors }
}

private actor GroupMembershipChangerFake: GroupMembershipChanging {
    struct Request: Equatable, Sendable {
        let roomID: String
        let targetUserID: String
        let action: RoomMembershipAction
        let expectedMembershipRevision: UInt64
    }

    private let result: GroupMembershipChangeOutcome
    private var requestsValue: [Request] = []

    init(result: GroupMembershipChangeOutcome) { self.result = result }

    nonisolated func membershipConfirmation(roomID:String,action:RoomMembershipAction,expectedMembershipRevision:UInt64) throws -> MembershipConfirmationWindow {
        // The UI fixture uses a named room; its transport boundary carries a real typed ID.
        let room = roomID == "room-group" ? RoomID(uuid:UUID(uuidString:"00000000-0000-0000-0000-000000000701")!) : try RoomID(roomID)
        return try .init(roomID:room,action:action,expectedMembershipRevision:expectedMembershipRevision,activationID:UUID())
    }
    func changeMembership(targetUserID:String,confirmation:MembershipConfirmationWindow) async throws -> GroupMembershipChangeOutcome {
        let roomID=confirmation.roomID.rawValue == "00000000-0000-0000-0000-000000000701" ? "room-group":confirmation.roomID.rawValue
        let action=confirmation.action,expectedMembershipRevision=confirmation.expectedMembershipRevision
        requestsValue.append(.init(roomID: roomID, targetUserID: targetUserID, action: action, expectedMembershipRevision: expectedMembershipRevision))
        return result
    }

    func requests() -> [Request] { requestsValue }
}

private actor GroupMemberMuterFake: GroupMemberMuting {
    struct Request: Sendable {
        let roomID: String
        let targetUserID: String
        let muteUntil: Date
        let reasonCode: String
    }

    private let result: GroupModerationOutcome
    private var requestsValue: [Request] = []

    init(result: GroupModerationOutcome) { self.result = result }

    func muteMember(roomID: String, targetUserID: String, muteUntil: Date, reasonCode: ModerationReasonCode, expectedMembershipRevision: UInt64) async throws -> GroupModerationOutcome {
        requestsValue.append(.init(roomID: roomID, targetUserID: targetUserID, muteUntil: muteUntil, reasonCode: reasonCode.rawValue))
        return result
    }

    func requests() -> [Request] { requestsValue }
}

private actor ModeratedGroupMemberRemoverFake: ModeratedGroupMemberRemoving {
    struct Request: Equatable, Sendable {
        let roomID: String
        let targetUserID: String
        let reasonCode: String
    }

    private let result: GroupModerationOutcome
    private var requestsValue: [Request] = []

    init(result: GroupModerationOutcome) { self.result = result }

    func removeMemberByModerator(roomID: String, targetUserID: String, reasonCode: ModerationReasonCode, expectedMembershipRevision: UInt64) async throws -> GroupModerationOutcome {
        requestsValue.append(.init(roomID: roomID, targetUserID: targetUserID, reasonCode: reasonCode.rawValue))
        return result
    }

    func requests() -> [Request] { requestsValue }
}

private actor SuspendingModeratedGroupMemberRemover: ModeratedGroupMemberRemoving {
    private let result: GroupModerationOutcome
    private var didReceiveRequest = false
    private var requestWaiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    init(result: GroupModerationOutcome) {
        self.result = result
    }

    func removeMemberByModerator(
        roomID _: String,
        targetUserID _: String,
        reasonCode _: ModerationReasonCode,
        expectedMembershipRevision _: UInt64
    ) async throws -> GroupModerationOutcome {
        didReceiveRequest = true
        requestWaiter?.resume()
        requestWaiter = nil
        await withCheckedContinuation { completion = $0 }
        return result
    }

    func waitUntilRequested() async {
        guard !didReceiveRequest else { return }
        await withCheckedContinuation { requestWaiter = $0 }
    }

    func complete() {
        completion?.resume()
        completion = nil
    }
}

private actor SuspendingGroupMembershipChanger: GroupMembershipChanging {
    struct Request: Equatable, Sendable {
        let roomID: String
        let targetUserID: String
        let action: RoomMembershipAction
        let expectedMembershipRevision: UInt64
    }

    private let result: GroupMembershipChangeOutcome
    private var requestsValue: [Request] = []
    private var requestWaiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    init(result: GroupMembershipChangeOutcome) {
        self.result = result
    }

    nonisolated func membershipConfirmation(roomID:String,action:RoomMembershipAction,expectedMembershipRevision:UInt64) throws -> MembershipConfirmationWindow {
        // The UI fixture uses a named room; its transport boundary carries a real typed ID.
        let room = roomID == "room-group" ? RoomID(uuid:UUID(uuidString:"00000000-0000-0000-0000-000000000701")!) : try RoomID(roomID)
        return try .init(roomID:room,action:action,expectedMembershipRevision:expectedMembershipRevision,activationID:UUID())
    }
    func changeMembership(targetUserID:String,confirmation:MembershipConfirmationWindow) async throws -> GroupMembershipChangeOutcome {
        let roomID=confirmation.roomID.rawValue == "00000000-0000-0000-0000-000000000701" ? "room-group":confirmation.roomID.rawValue
        let action=confirmation.action,expectedMembershipRevision=confirmation.expectedMembershipRevision
        requestsValue.append(.init(roomID: roomID, targetUserID: targetUserID, action: action, expectedMembershipRevision: expectedMembershipRevision))
        requestWaiter?.resume()
        requestWaiter = nil
        await withCheckedContinuation { completion = $0 }
        return result
    }

    func waitUntilRequested() async {
        guard requestsValue.isEmpty else { return }
        await withCheckedContinuation { requestWaiter = $0 }
    }

    func complete() {
        completion?.resume()
        completion = nil
    }

    func requests() -> [Request] { requestsValue }
}

private actor StrangerMessagePreferenceReaderFake: StrangerMessagePreferenceReading {
    private let value: Bool?

    init(value: Bool?) {
        self.value = value
    }

    func strangerMessagePreference() async throws -> Bool? {
        value
    }
}

private actor UserAddPreferenceReaderFake: UserAddPreferenceReading {
    private let value: Bool?
    init(value: Bool?) { self.value = value }
    func userAddPreference() async throws -> Bool? { value }
}

private actor SequencedStrangerMessagePreferenceReader: StrangerMessagePreferenceReading {
    private var requestCount = 0
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []
    private var continuations: [CheckedContinuation<Result<Bool?, SequencedStrangerMessagePreferenceReaderFailure>, Never>?] = []

    func strangerMessagePreference() async throws -> Bool? {
        requestCount += 1
        let waiters = requestWaiters
        requestWaiters = []
        waiters.forEach { $0.resume() }
        return try await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }.get()
    }

    func waitUntilRequestCount(_ expectedCount: Int) async {
        while requestCount < expectedCount {
            await withCheckedContinuation { requestWaiters.append($0) }
        }
    }

    func completeRequest(at index: Int, with value: Bool?) {
        guard continuations.indices.contains(index), let continuation = continuations[index] else { return }
        continuations[index] = nil
        continuation.resume(returning: .success(value))
    }

    func failRequest(at index: Int) {
        guard continuations.indices.contains(index), let continuation = continuations[index] else { return }
        continuations[index] = nil
        continuation.resume(returning: .failure(.failed))
    }
}

private enum SequencedStrangerMessagePreferenceReaderFailure: Error, Sendable {
    case failed
}

private actor StrangerMessagePreferenceUpdaterFake: StrangerMessagePreferenceUpdating {
    private let result: Result<StrangerMessagePreferenceUpdateOutcome, Error>
    private var values: [Bool] = []

    init(result: StrangerMessagePreferenceUpdateOutcome) {
        self.result = .success(result)
    }

    init(error: Error) {
        self.result = .failure(error)
    }

    func update(allowsStrangerMessages: Bool) async throws -> StrangerMessagePreferenceUpdateOutcome {
        values.append(allowsStrangerMessages)
        return try result.get()
    }

    func requestedValues() -> [Bool] {
        values
    }
}

private actor UserAddPreferenceUpdaterFake: UserAddPreferenceUpdating {
    private let result: UserAddPreferenceUpdateOutcome
    private var values: [Bool] = []
    init(result: UserAddPreferenceUpdateOutcome) { self.result = result }
    func update(allowsBeingAdded: Bool) async throws -> UserAddPreferenceUpdateOutcome { values.append(allowsBeingAdded); return result }
    func requestedValues() -> [Bool] { values }
}

private actor LiveActivityPreferenceReaderFake: LiveActivityPreferenceReading {
    private let value: LiveActivityPreferences

    init(value: LiveActivityPreferences) {
        self.value = value
    }

    func preferences() async throws -> LiveActivityPreferences {
        value
    }
}

private actor LiveActivityPreferenceUpdaterFake: LiveActivityPreferenceUpdating {
    struct Request: Equatable, Sendable {
        let online: Bool
        let typing: Bool
    }

    private let result: LiveActivityPreferenceUpdateOutcome
    private var values: [Request] = []

    init(result: LiveActivityPreferenceUpdateOutcome) {
        self.result = result
    }

    func update(
        allowsOnlinePresence: Bool,
        allowsTypingIndicators: Bool
    ) async throws -> LiveActivityPreferenceUpdateOutcome {
        values.append(.init(online: allowsOnlinePresence, typing: allowsTypingIndicators))
        return result
    }

    func requests() -> [Request] {
        values
    }
}

private actor LateLiveActivityPreferenceUpdater: LiveActivityPreferenceUpdating {
    private var responseWaiter: CheckedContinuation<LiveActivityPreferenceUpdateOutcome, Never>?
    private var responseReadyWaiter: CheckedContinuation<Void, Never>?

    func update(
        allowsOnlinePresence _: Bool,
        allowsTypingIndicators _: Bool
    ) async throws -> LiveActivityPreferenceUpdateOutcome {
        await withCheckedContinuation { continuation in
            responseWaiter = continuation
            responseReadyWaiter?.resume()
            responseReadyWaiter = nil
        }
    }

    func waitUntilResponseIsPending() async {
        guard responseWaiter == nil else { return }
        await withCheckedContinuation { responseReadyWaiter = $0 }
    }

    func resumeAccepted() {
        guard let responseWaiter else { return }
        self.responseWaiter = nil
        responseWaiter.resume(returning: .accepted)
    }
}

private actor LateStrangerMessagePreferenceUpdater: StrangerMessagePreferenceUpdating {
    private var responseWaiter: CheckedContinuation<StrangerMessagePreferenceUpdateOutcome, Never>?
    private var responseReadyWaiter: CheckedContinuation<Void, Never>?

    func update(allowsStrangerMessages _: Bool) async throws -> StrangerMessagePreferenceUpdateOutcome {
        await withCheckedContinuation { continuation in
            responseWaiter = continuation
            responseReadyWaiter?.resume()
            responseReadyWaiter = nil
        }
    }

    func waitUntilResponseIsPending() async {
        guard responseWaiter == nil else { return }
        await withCheckedContinuation { responseReadyWaiter = $0 }
    }

    func resumeAccepted() {
        guard let responseWaiter else { return }
        self.responseWaiter = nil
        responseWaiter.resume(returning: .accepted)
    }
}

private actor UserBlockPublicIdentityResolverFake: PublicIdentityResolving {
    private let values: [String: String]
    private var handles: [String] = []

    init(values: [String: String]) {
        self.values = values
    }

    func resolve(handle: String) async throws -> PublicIdentity {
        handles.append(handle)
        let canonical = try PublicHandle(handle).rawValue
        guard let userID = values[canonical] else { throw PublicIdentityDirectoryClientError.notFound }
        return try .init(userID: .init(userID), handle: .init(canonical), displayName: canonical, accountKind: .regular)
    }

    func requestedHandles() -> [String] {
        handles
    }
}

private struct UnusedGroupEventTransportFake: ClientGroupEventTransport {
    func pullGroupEvents(
        roomID _: RoomID,
        afterRoomSequence _: UInt64,
        pageSize _: Int
    ) async throws -> ClientGroupEventPage {
        throw RealtimeTransportError.unexpectedResponse
    }
}

private actor RuntimeInstallationBindingStoreFake: InstallationBindingStore {
    private var binding: LocalInstallationBinding?

    func load() -> LocalInstallationBinding? { binding }
    func save(_ binding: LocalInstallationBinding) { self.binding = binding }
    func delete() { binding = nil }
}

private actor ForbiddenGroupEventSubscriptionTransportFake: ClientGroupEventSubscriptionTransport {
    private var requests = 0

    func subscribeToGroupEvents(
        roomID _: RoomID,
        afterRoomSequence _: UInt64
    ) throws -> ClientGroupEventSubscription {
        requests += 1
        throw RealtimeTransportError.server(
            code: "FORBIDDEN",
            retryable: false,
            retryAfterSeconds: 0,
            currentRevision: nil
        )
    }

    func unsubscribeFromGroupEvents(roomID _: RoomID) {}

    func requestCount() -> Int { requests }
}

private struct UnusedGroupEventWakeSourceFake: GroupEventAvailabilityHintSource {
    func nextGroupEventAvailabilityHint() async throws -> GroupEventAvailabilityHint {
        throw CancellationError()
    }
}

private actor UserBlockBaselineGate {
    private var responseWaiter: CheckedContinuation<Void, Never>?
    private var responseReadyWaiter: CheckedContinuation<Void, Never>?

    func waitForResponse() async {
        await withCheckedContinuation { continuation in
            responseWaiter = continuation
            responseReadyWaiter?.resume()
            responseReadyWaiter = nil
        }
    }

    func waitUntilResponseIsPending() async {
        guard responseWaiter == nil else { return }
        await withCheckedContinuation { responseReadyWaiter = $0 }
    }

    func resume() {
        guard let responseWaiter else { return }
        self.responseWaiter = nil
        responseWaiter.resume()
    }
}

extension ConversationStoreTests {
    @Test("群管理入口采用配置权限，并保留群主和自身保护", arguments: [RoomMembershipRole.member, .admin, .owner])
    func groupMemberManagementUsesConfiguredPermissions(role: RoomMembershipRole) async throws {
        let room = RoomID(uuid: UUID())
        let permissions: Set<GroupPermission> = role == .member ? [.inviteMembers, .removeMembers, .changeMemberRoles] : []
        let policy = ClientGroupRolePolicy(roomID: room, role: role, permissions: permissions, revision: 1)
        let access = PolicyRecoveryAccessFake(state: .init(policies: [policy], recovery: .ready))
        let roleName = role == .owner ? "群主" : role == .admin ? "管理员" : "成员"
        let target = GroupMemberItem(id: "target", role: "成员")
        let reader = GroupMemberDirectoryFake(pages: [nil: .init(membershipRevision: 3,
            actorRole: roleName, members: [target], nextCursor: nil)])
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []),
            sender: nil, groupRolePolicyReader: access, userID: "current-user", roomID: room.rawValue,
            kind: .group, groupMemberDirectory: reader)
        await store.groupManagement.loadGroupMembers(reset: true)
        let permitted = role != .admin
        #expect(store.groupManagement.canAddGroupMembers == permitted)
        #expect(store.groupManagement.canRemoveGroupMember(target) == permitted)
        #expect(store.groupManagement.canChangeGroupMemberRole(target) == permitted)
        for protected in [GroupMemberItem(id: "current-user", role: roleName), .init(id: "owner", role: "群主")] {
            #expect(!store.groupManagement.canRemoveGroupMember(protected))
            #expect(!store.groupManagement.canChangeGroupMemberRole(protected))
        }
        await access.setState(.init(policies: [policy], recovery: .needed))
        await store.groupManagement.loadGroupRolePolicies()
        #expect(store.groupManagement.canAddGroupMembers == (role == .owner))
        #expect(store.groupManagement.canRemoveGroupMember(target) == (role == .owner))
        #expect(store.groupManagement.canChangeGroupMemberRole(target) == (role == .owner))
    }

    @Test func groupPolicyRefreshAcceptsRecoveryAndRejectsAnOlderExplicitRead() async throws {
        let room = try RoomID("00000000-0000-0000-0000-000000ABCDEF")
        let reader = SequencedRolePolicyReader()
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil, groupRolePolicyReader: reader, userID: "current-user", roomID: room.rawValue, kind: .group)
        let oldRead = Task { await store.groupManagement.loadGroupRolePolicies() }
        await reader.waitForCount(1)
        let refresh = Task { await store.refresh() }
        await reader.waitForCount(2)
        let recovered = ClientGroupRolePolicy(roomID: room, role: .member, permissions: [], revision: 8)
        await reader.complete(index: 1, policies: [recovered])
        await refresh.value
        #expect(store.groupManagement.groupRolePolicies == [recovered])
        await reader.complete(index: 0, policies: [.init(roomID: room, role: .member, permissions: [.sendMessages], revision: 2)])
        await oldRead.value
        #expect(store.groupManagement.groupRolePolicies == [recovered])
        #expect(store.groupManagement.isLoadingGroupRolePolicies == false)
    }
}

extension ConversationStoreTests {
    @Test func timelineOnlyRefreshCannotSupersedeGroupMetadata() async throws {
        let room = RoomID(uuid: UUID())
        let reader = SequencedRolePolicyReader()
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let store = makeConversationDetailStore(dataSource: source, sender: nil, groupRolePolicyReader: reader,
            userID: "current-user", roomID: room.rawValue, kind: .group)
        let metadata = Task { await store.refresh(scopes: .conversationMetadata) }
        await reader.waitForCount(1)
        await store.refresh(scopes: .conversationTimeline)
        let policy = ClientGroupRolePolicy(roomID: room, role: .member, permissions: [], revision: 8)
        await reader.complete(index: 0, policies: [policy])
        await metadata.value
        #expect(store.groupManagement.groupRolePolicies == [policy])
        #expect(store.state == .loaded)
        #expect(await source.messageRequestCount() == 1)
    }

    @Test func groupMetadataFailureDoesNotFailTheConversationTimeline() async {
        let source = ConversationDataSourceFake(summaries: [], messages: [])
        let store = makeConversationDetailStore(dataSource: source, sender: nil,
            groupAnnouncementReader: UnavailableGroupAnnouncementReader(),
            userID: "current-user", roomID: UUID().uuidString, kind: .group)
        await store.refresh()
        #expect(store.state == .loaded)
        #expect(store.messageActionFeedback == nil)
        #expect(store.groupManagement.feedback == "无法刷新群信息，请稍后重试。")
        #expect(await source.messageRequestCount() == 1)
    }
}

private struct UnavailableGroupAnnouncementReader: GroupAnnouncementReading {
    func groupAnnouncement(in roomID: String) async throws -> ClientGroupAnnouncement? {
        throw URLError(.notConnectedToInternet)
    }
}

private actor AnnouncementAccessFake: GroupAnnouncementReading, GroupAnnouncementManaging {
    var value: ClientGroupAnnouncement
    private(set) var lastBody: String?
    private(set) var lastExpectedRevision: UInt64?
    init(value: ClientGroupAnnouncement) { self.value = value }
    func groupAnnouncement(in roomID: String) async throws -> ClientGroupAnnouncement? { value }
    func setAnnouncement(roomID: String, body: String, expectedRevision: UInt64) async throws -> ConversationCapabilityOutcome {
        lastBody = body; lastExpectedRevision = expectedRevision
        guard expectedRevision == value.revision else { return .rejected(code: "REVISION_CONFLICT") }
        value = .init(roomID: value.roomID, body: body, revision: value.revision + 1, updatedAt: .now)
        return .accepted
    }
}

private actor SequencedRolePolicyReader: GroupRolePolicyAccessing {
    var requests: [CheckedContinuation<[ClientGroupRolePolicy], Never>] = []
    var observers: [(Int, CheckedContinuation<Void, Never>)] = []
    func groupRolePolicyState(in roomID: String) async throws -> ClientGroupRolePolicyState {
        let policies: [ClientGroupRolePolicy] = await withCheckedContinuation { continuation in
            requests.append(continuation)
            let ready = observers.filter { $0.0 <= requests.count }
            observers.removeAll { $0.0 <= requests.count }
            for item in ready { item.1.resume() }
        }
        return .init(policies: policies, recovery: .ready)
    }
    func retryGroupRolePolicyRecovery(in roomID: String) async throws -> ClientGroupRolePolicyState {
        throw RolePolicyRecoveryError.roomUnauthorized
    }
    func waitForCount(_ count: Int) async {
        if requests.count >= count { return }
        await withCheckedContinuation { observers.append((count, $0)) }
    }
    func complete(index: Int, policies: [ClientGroupRolePolicy]) { requests[index].resume(returning: policies) }
}

extension ConversationStoreTests {
    @Test func pausedPolicyRecoveryRetriesOnceAndPreservesVisiblePolicies() async throws {
        let room = try RoomID("00000000-0000-0000-0000-000000ABCDEF")
        let policies = [ClientGroupRolePolicy(roomID: room, role: .member, permissions: [], revision: 8)]
        let access = PolicyRecoveryAccessFake(state: .init(policies: policies, recovery: .paused))
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil, groupRolePolicyReader: access, userID: "current-user", roomID: room.rawValue, kind: .group)
        await store.groupManagement.loadGroupRolePolicies()
        #expect(store.groupManagement.groupRolePolicyState.recovery == .paused)
        let retry = Task { await store.groupManagement.retryGroupRolePolicyRecovery() }
        await access.waitForRetry()
        #expect(store.groupManagement.policyRecoveryAction == .requesting)
        await store.groupManagement.retryGroupRolePolicyRecovery()
        #expect(await access.retryCount() == 1)
        let pending = ClientGroupRolePolicyState(policies: policies, recovery: .pending(nextAttemptAt: Date(timeIntervalSince1970: 0)))
        await access.finish(.success(pending))
        await retry.value
        #expect(store.groupManagement.groupRolePolicyState == pending)
        #expect(store.groupManagement.policyRecoveryAction == .idle)
        await store.groupManagement.retryGroupRolePolicyRecovery()
        #expect(await access.retryCount() == 1)
    }

    @Test func failedPolicyRecoveryRetryKeepsPausedStateAndAllowsAnotherAttempt() async throws {
        let room = try RoomID("00000000-0000-0000-0000-000000ABCDEF")
        let paused = ClientGroupRolePolicyState(policies: [], recovery: .paused)
        let access = PolicyRecoveryAccessFake(state: paused)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil, groupRolePolicyReader: access, userID: "current-user", roomID: room.rawValue, kind: .group)
        await store.groupManagement.loadGroupRolePolicies()
        let first = Task { await store.groupManagement.retryGroupRolePolicyRecovery() }
        await access.waitForRetry()
        await access.finish(.failure(.accountUnavailable))
        await first.value
        #expect(store.groupManagement.policyRecoveryAction == .failed)
        #expect(store.groupManagement.groupRolePolicyState == paused)
        let second = Task { await store.groupManagement.retryGroupRolePolicyRecovery() }
        await access.waitForRetry(count: 2)
        let ready = ClientGroupRolePolicyState(policies: [], recovery: .ready)
        await access.finish(.success(ready))
        await second.value
        #expect(store.groupManagement.groupRolePolicyState == ready)
        #expect(store.groupManagement.policyRecoveryAction == .idle)
    }

    @Test func policyRecoveryDoesNotSubmitWithoutARecoverableState() async throws {
        let room = try RoomID("00000000-0000-0000-0000-000000ABCDEF")
        for recovery in [ClientRolePolicyRecoveryState.unavailable, .waitingForSynchronization, .ready, .pending(nextAttemptAt: Date(timeIntervalSince1970: 9_000))] {
            let access = PolicyRecoveryAccessFake(state: .init(policies: [], recovery: recovery))
            let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil, groupRolePolicyReader: access, userID: "current-user", roomID: room.rawValue, kind: .group)
            await store.groupManagement.loadGroupRolePolicies()
            await store.groupManagement.retryGroupRolePolicyRecovery()
            #expect(await access.retryCount() == 0)
        }
    }
}

private actor PolicyRecoveryAccessFake: GroupRolePolicyAccessing {
    var state: ClientGroupRolePolicyState
    var retries = 0
    var observer: (Int, CheckedContinuation<Void, Never>)?
    var completion: CheckedContinuation<ClientGroupRolePolicyState, any Error>?
    init(state: ClientGroupRolePolicyState) { self.state = state }
    func groupRolePolicyState(in roomID: String) async throws -> ClientGroupRolePolicyState { state }
    func retryGroupRolePolicyRecovery(in roomID: String) async throws -> ClientGroupRolePolicyState {
        try await withCheckedThrowingContinuation { continuation in
            completion = continuation
            retries += 1
            if let observer, retries >= observer.0 { observer.1.resume(); self.observer = nil }
        }
    }
    func waitForRetry(count: Int = 1) async {
        if retries >= count { return }
        await withCheckedContinuation { observer = (count, $0) }
    }
    func retryCount() -> Int { retries }
    func setState(_ value: ClientGroupRolePolicyState) { state = value }
    func finish(_ result: Result<ClientGroupRolePolicyState, RolePolicyRecoveryError>) {
        completion?.resume(with: result.mapError { $0 as any Error }); completion = nil
    }
}

extension ConversationStoreTests {
    @Test func missingPolicyCapabilityIsUnavailableInsteadOfOfferingAnIneffectiveRetry() async {
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil, groupRolePolicyReader: nil, userID: "current-user", roomID: "room-a", kind: .group)
        await store.groupManagement.loadGroupRolePolicies()
        #expect(store.groupManagement.groupRolePolicyState.recovery == .unavailable)
        await store.groupManagement.retryGroupRolePolicyRecovery()
        #expect(store.groupManagement.groupRolePolicyState.recovery == .unavailable)
        #expect(store.groupManagement.policyRecoveryAction == .idle)
    }
}

extension ConversationStoreTests {
    @Test func policyRetryFailureCannotReplaceANewerRecoveryStateOrPersistIntoAnotherPhase() async throws {
        let room = try RoomID("00000000-0000-0000-0000-000000ABCDEF")
        let paused = ClientGroupRolePolicyState(policies: [], recovery: .paused)
        let ready = ClientGroupRolePolicyState(policies: [.init(roomID: room, role: .admin, permissions: [], revision: 8), .init(roomID: room, role: .member, permissions: [], revision: 8)], recovery: .ready)
        let access = PolicyRecoveryAccessFake(state: paused)
        let store = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil, groupRolePolicyReader: access, userID: "current-user", roomID: room.rawValue, kind: .group)
        await store.groupManagement.loadGroupRolePolicies()
        let old = Task { await store.groupManagement.retryGroupRolePolicyRecovery() }
        await access.waitForRetry()
        await access.setState(ready)
        await store.refresh()
        await access.finish(.failure(.accountUnavailable))
        await old.value
        #expect(store.groupManagement.groupRolePolicyState == ready)
        #expect(store.groupManagement.policyRecoveryAction == .idle)
        await access.setState(paused)
        await store.groupManagement.loadGroupRolePolicies()
        let failed = Task { await store.groupManagement.retryGroupRolePolicyRecovery() }
        await access.waitForRetry(count: 2)
        await access.finish(.failure(.accountUnavailable))
        await failed.value
        #expect(store.groupManagement.policyRecoveryAction == .failed)
        let pending = ClientGroupRolePolicyState(policies: [], recovery: .pending(nextAttemptAt: Date(timeIntervalSince1970: 5_000)))
        await access.setState(pending)
        await store.refresh()
        #expect(store.groupManagement.groupRolePolicyState == pending)
        #expect(store.groupManagement.policyRecoveryAction == .idle)
    }
}

private struct GatedTimelineLocations: ConversationDataSource {
    let source: any ConversationDataSource
    let gate: ListWindowReadGate
    func conversationSummaryPage(for userID: String, isArchived: Bool, before cursor: ClientConversationListCursor?, limit: Int) async throws -> ConversationListPage {
        try await source.conversationSummaryPage(for: userID, isArchived: isArchived, before: cursor, limit: limit)
    }
    func timelinePage(in roomID: String, for userID: String, before cursor: ConversationTimelineCursor?, limit: Int) async throws -> ConversationTimelinePage {
        try await source.timelinePage(in: roomID, for: userID, before: cursor, limit: limit)
    }
    func timelineWindow(in roomID: String, for userID: String, around messageID: String, before: Int, after: Int) async throws -> ConversationTimelineLocation {
        let result = try await source.timelineWindow(in: roomID, for: userID, around: messageID, before: before, after: after)
        await gate.holdResult()
        return result
    }
}

private struct ReadSyncAttentionClient: ReadReceiptOperationClient {
    func submit(_ command:RecordReadReceiptCommand) throws -> ReadReceiptOperationReceipt { throw URLError(.networkConnectionLost) }
    func recover(_ request:ReadReceiptRecoveryRequest) -> ReadReceiptRecoveryResult { .currentUnavailable(.permissionDenied) }
}

extension ConversationStoreTests {
    @Test func administrationReconfirmationRequiresFreshManagementBaseline() async throws {
        let url=FileManager.default.temporaryDirectory.appending(path:"administration-ui-"+UUID().uuidString).appending(path:"state.sqlite")
        defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
        let account=UserID(uuid:UUID()),room=RoomID(uuid:UUID()),target=UserID(uuid:UUID())
        let local=try GRDBLocalSyncStore(databaseURL:url,installationBinding:.init(value:UUID()),userID:account)
        let remote=AdministrationUIRemote()
        let original=MemberAdministrationOperationService(accountID:account,activationID:UUID(),store:local,client:remote)
        let id=try await original.enqueue(roomID:room,targetUserID:target,action:.remove,reasonCode:.init("ADMIN_ACTION"),expectedMembershipRevision:7)
        let restored=MemberAdministrationOperationService(accountID:account,activationID:UUID(),store:local,client:remote)
        #expect(try await restored.prepareNextIntent())
        let pending=try await local.memberAdministrationPending(id:id)
        let page=GroupMemberPage(membershipRevision:8,actorRole:"管理员",members:[.init(id:target.rawValue,role:"成员")],nextCursor:nil)
        let reader=ScriptedGroupMemberDirectory(results:[.success(page),.failure(.server(code:"UNAVAILABLE",retryable:true,retryAfterSeconds:0,currentRevision:nil)),.success(page)])
        let adapter=OperationGroupMemberAdministrator(service:restored)
        let detail=makeConversationDetailStore(dataSource:ConversationDataSourceFake(summaries:[],messages:[]),sender:nil,userID:account.rawValue,roomID:room.rawValue,kind:.group,groupMemberDirectory:reader,groupMemberMuter:adapter,moderatedGroupMemberRemover:adapter)
        await detail.groupManagement.loadGroupMembers(reset:true)
        await detail.groupManagement.loadGroupMembers(reset:true)
        await detail.groupManagement.continueMemberAdministration(pending)
        #expect(try await local.memberAdministrationPending(id:id).preparationState == .paused)
        #expect(detail.groupManagement.groupMemberFeedback == "请先刷新成员与管理权限，再重新确认。")
        await detail.groupManagement.loadGroupMembers(reset:true)
        await detail.groupManagement.continueMemberAdministration(pending)
        #expect(try await local.memberAdministrationPending(id:id).preparationState == .cancelled)
        var iterator=(await restored.updates(roomID:room)).makeAsyncIterator()
        let replacement=try #require(try await iterator.next()?.first)
        #expect(replacement.intent.expectedMembershipRevision==8)
        #expect(replacement.intent.operationID != pending.intent.operationID)
        #expect(await remote.admissions==0)
        try await local.close()
    }
    @Test func administrationUnknownContinuesOriginalProofWithoutFreshAdmission() async throws {
        let url=FileManager.default.temporaryDirectory.appending(path:"administration-unknown-ui-"+UUID().uuidString).appending(path:"state.sqlite")
        defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
        let account=UserID(uuid:UUID()),room=RoomID(uuid:UUID()),target=UserID(uuid:UUID())
        let local=try GRDBLocalSyncStore(databaseURL:url,installationBinding:.init(value:UUID()),userID:account)
        let remote=AdministrationUIRemote(),service=MemberAdministrationOperationService(accountID:account,activationID:UUID(),store:local,client:AdministrationUIRemote())
        let id=try await service.enqueue(roomID:room,targetUserID:target,action:.remove,reasonCode:.init("ADMIN_ACTION"),expectedMembershipRevision:0)
        #expect(try await service.prepareNextIntent())
        let work=try #require(try await local.memberAdministrationPending(id:id).work)
        guard case .claimed(let claim)=try await local.claimOperationWork(id:work.id,ownerID:UUID(),action:.submit,now:work.nextActionAt) else { Issue.record("missing claim");return }
        try await local.deferOperationWork(claim,until:Date(),code:"UNAVAILABLE",scheduling:.needsAttention)
        let original=try await local.memberAdministrationCommand(workID:work.id)
        let restored=MemberAdministrationOperationService(accountID:account,activationID:UUID(),store:local,client:remote)
        let adapter=OperationGroupMemberAdministrator(service:restored)
        let detail=makeConversationDetailStore(dataSource:ConversationDataSourceFake(summaries:[],messages:[]),sender:nil,userID:account.rawValue,roomID:room.rawValue,kind:.group,groupMemberMuter:adapter,moderatedGroupMemberRemover:adapter)
        await detail.groupManagement.continueMemberAdministration(try await local.memberAdministrationPending(id:id))
        #expect(try await local.operationWork(id:work.id)?.scheduling == .ready)
        #expect(try await local.memberAdministrationCommand(workID:work.id)==original)
        #expect(await remote.admissions==0)
        try await local.close()
    }
}
private actor AdministrationUIRemote:MemberAdministrationOperationClient {
    var admissions=0
    func admit(_ intent:MemberAdministrationIntent) async throws -> MemberAdministrationAdmissionResult {
        admissions += 1
        return .admitted(try .init(id:.init(uuid:UUID()),identity:intent.identity,intentFingerprint:intent.fingerprint,membershipRevision:intent.expectedMembershipRevision,targetJoinedRevision:0,issuedAtMilliseconds:UInt64(Date().timeIntervalSince1970*1000),expiresAtMilliseconds:intent.confirmedUntilMilliseconds))
    }
    func submit(_ command:MemberAdministrationCommand) async throws -> MemberAdministrationRecoveryResult { .unresolved }
    func recover(_ command:MemberAdministrationCommand,action:OperationRecoveryRequest.Action) async throws -> MemberAdministrationRecoveryResult { .unresolved }
}

private actor PageModerationClient: MessageModerationOperationClient {
    var calls = 0
    func baseline(roomID: RoomID, messageID: MessageID) throws -> MessageModerationBaseline { calls += 1; throw URLError(.notConnectedToInternet) }
    func admit(_ intent: MessageModerationIntent) throws -> MessageModerationAdmissionResult { calls += 1; throw URLError(.notConnectedToInternet) }
    func submit(_ command: MessageModerationCommand) throws -> MessageModerationRecoveryResult { calls += 1; throw URLError(.notConnectedToInternet) }
    func recover(_ intent: MessageModerationIntent, action: OperationRecoveryRequest.Action) throws -> MessageModerationRecoveryResult { calls += 1; throw URLError(.notConnectedToInternet) }
}

extension ConversationStoreTests {
    @Test func managementRemovalLoadsSavedWorkWithoutOnlineAuthorityAndClosePreservesIt() async throws {
        let f = try AppMessageWorkFixture(); defer { f.remove() }
        let remote = PageModerationClient()
        let service = MessageModerationOperationService(accountID: f.account, activationID: UUID(), store: f.store, client: remote)
        let baseline = try MessageModerationBaseline(roomID: f.room, messageID: .init(uuid: UUID()), messageRevision: 1, membershipRevision: 1, isRedacted: false)
        let id = try await service.enqueue(baseline: baseline, reason: .init("moderation_removal"))
        let detail = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil, messageModerator: service, userID: f.account.rawValue, roomID: f.room.rawValue, kind: .group)
        detail.groupManagement.beginMessageRemovalPage()
        let observer = Task { await detail.groupManagement.observeMessageRemoval() }
        defer { observer.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while detail.groupManagement.messageRemovalPending.isEmpty { try #require(ContinuousClock.now < deadline); await Task.yield() }
        #expect(detail.groupManagement.messageRemovalPending.first?.work.id == id)
        #expect(!detail.groupManagement.canManageMessages)
        detail.groupManagement.endMessageRemovalPage()
        // 返回设置页后，聊天页失效的确认不影响设置页接收待处理记录。
        let second = try MessageModerationBaseline(roomID: f.room, messageID: .init(uuid: UUID()), messageRevision: 1, membershipRevision: 1, isRedacted: false)
        let secondID = try await service.enqueue(baseline: second, reason: .init("moderation_removal"))
        while !detail.groupManagement.messageRemovalPending.contains(where: { $0.work.id == secondID }) {
            try #require(ContinuousClock.now < deadline)
            await Task.yield()
        }
        let proposal = GroupManagementStore.MessageRemovalProposal(id: UUID(), baseline: baseline, generation: UUID(), expires: .now + .seconds(120), confirmedUntil: Date().addingTimeInterval(120), policies: [], membershipRevision: 1)
        await detail.groupManagement.confirmMessageRemoval(proposal)
        await detail.groupManagement.confirmMessageRemoval(proposal)
        #expect(detail.groupManagement.feedback == nil)
        #expect(detail.groupManagement.messageFeedback == nil)
        observer.cancel(); await observer.value
        #expect(try await f.store.messageModerationPending(id: id).intent.messageID == baseline.messageID)
        #expect(await remote.calls == 0)
        try await f.store.close()
    }
}

private actor PreviewDemandGate: ConversationMediaDownloading {
    private(set) var calls = 0
    private var first: CheckedContinuation<Void, Never>?
    func releaseFirst() { first?.resume(); first = nil }
    func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia {
        calls += 1
        if calls == 1 { await withCheckedContinuation { first = $0 }; try Task.checkCancellation() }
        throw MediaFileAccessError.unavailable
    }
    func cachedFile(_ media: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia? { nil }
    func borrowCached(_ media: MediaReference, message: MediaMessageLocation?) async throws -> ConversationMediaFileLease? { nil }
    func download(_ media: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia { throw MediaFileAccessError.unavailable }
}

private actor FirstPreviewDecodeCount {
    private(set) var value = 0
    func record() { value += 1 }
}

private actor SuspendingFileImportStager: ConversationAttachmentStaging {
    private let suspendsFirstSelection: Bool
    private var selectionCount = 0
    private var selectionWaiter: CheckedContinuation<Void, Never>?
    private var selectionCompletion: CheckedContinuation<Void, Never>?
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?
    var discarded = 0
    init(suspendsFirstSelection: Bool = false) { self.suspendsFirstSelection = suspendsFirstSelection }
    func selectedAttachments(purpose: LocalResourceAssetPurpose) async throws -> [StagedConversationAttachment] {
        selectionCount += 1
        if suspendsFirstSelection, selectionCount == 1 {
            await withCheckedContinuation {
                selectionCompletion = $0
                selectionWaiter?.resume(); selectionWaiter = nil
            }
        }
        return []
    }
    func waitUntilSelectionStarted() async {
        if selectionCompletion != nil { return }
        await withCheckedContinuation { selectionWaiter = $0 }
    }
    func completeSelection() { selectionCompletion?.resume(); selectionCompletion = nil }
    func stageImportedFile(at sourceURL: URL, purpose: LocalResourceAssetPurpose) async throws -> StagedConversationAttachment {
        started = true
        startWaiter?.resume(); startWaiter = nil
        await withCheckedContinuation { completion = $0 }
        return .init(id: UUID(), displayName: "import.pdf", contentType: "application/pdf", byteCount: 42)
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiter = $0 }
    }
    func complete() { completion?.resume(); completion = nil }
    func discard(_ attachment: StagedConversationAttachment) { discarded += 1 }
}

private actor FailingSendingCapabilityDataSource: ConversationDataSource, ConversationSendingCapabilityReading {
    private var fails = false
    func failCapabilityRead() { fails = true }
    func directSendingCapability(in roomID: String) throws -> Bool? {
        if fails { throw SequencedConversationDataSourceFailure.failed }
        return false
    }
    func conversationSummaryPage(for userID: String, isArchived: Bool,
                                 before cursor: ClientConversationListCursor?, limit: Int) -> ConversationListPage {
        .init(items: [], nextCursor: nil)
    }
    func timelinePage(in roomID: String, for userID: String,
                      before cursor: ConversationTimelineCursor?, limit: Int) -> ConversationTimelinePage {
        .init(items: [], olderCursor: nil)
    }
    func timelineWindow(in roomID: String, for userID: String, around messageID: String,
                        before: Int, after: Int) -> ConversationTimelineLocation { .unavailable }
}

extension ConversationStoreTests {
    @Test("群主操作绑定确认时的成员版本，过期确认不能悄悄换版本提交", arguments: [false, true])
    func groupLifecycleConfirmationUsesDisplayedRevision(dissolve: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "group-lifecycle-app-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = UserID(uuid: UUID()), room = RoomID(uuid: UUID()), target = UserID(uuid: UUID())
        let local = try GRDBLocalSyncStore(databaseURL: directory.appending(path: "client.sqlite"), installationBinding: .init(value: UUID()), userID: account)
        let service = GroupCapabilityOperationService(accountID: account, activationID: UUID(), store: local, client: GroupLifecycleNoNetworkClient())
        let member = GroupMemberItem(id: target.rawValue, role: "成员")
        let reader = ScriptedGroupMemberDirectory(results: [
            .success(.init(membershipRevision: 3, actorRole: "群主", members: [member], nextCursor: nil)),
            .success(.init(membershipRevision: 4, actorRole: "群主", members: [member], nextCursor: nil)),
            .success(.init(membershipRevision: 5, actorRole: "管理员", members: [member], nextCursor: nil))
        ])
        let detail = makeConversationDetailStore(dataSource: ConversationDataSourceFake(summaries: [], messages: []), sender: nil,
            groupMessagePinner: OperationGroupMessagePinner(service: service), userID: account.rawValue, roomID: room.rawValue,
            kind: .group, groupMemberDirectory: reader)
        let groups = detail.groupManagement
        await groups.loadGroupMembers(reset: true)
        #expect(groups.canManageGroupLifecycle)
        if dissolve { groups.prepareGroupDissolution() } else { groups.prepareOwnershipTransfer(to: member) }
        let stale = try #require(groups.groupLifecycleProposal)
        await groups.loadGroupMembers(reset: true)
        await groups.confirmGroupLifecycle(stale)
        #expect(groups.groupMemberFeedback == "群状态已变化，请刷新后重新确认。")
        if dissolve { groups.prepareGroupDissolution() } else { groups.prepareOwnershipTransfer(to: member) }
        await groups.confirmGroupLifecycle(try #require(groups.groupLifecycleProposal))
        var updates = await service.updates(roomID: room).makeAsyncIterator()
        let pending = try #require(try await updates.next())
        #expect(pending.count == 1)
        #expect(pending.first?.intent.action.observedRevision == 4)
        #expect(pending.first?.intent.identity.kind == (dissolve ? .groupDissolution : .groupOwnership))
        #expect(pending.first?.work == nil)
        await groups.loadGroupMembers(reset: true)
        #expect(!groups.canManageGroupLifecycle)
        groups.prepareGroupDissolution()
        #expect(groups.groupLifecycleProposal == nil)
        try await local.close()
    }
}

private struct GroupLifecycleNoNetworkClient: GroupCapabilityOperationClient {
    func pinBaseline(roomID: RoomID, messageID: MessageID) async throws -> PinnedMessageBaseline { throw CancellationError() }
    func admit(_ intent: GroupCapabilityIntent) async throws -> GroupCapabilityAdmissionResult { throw CancellationError() }
    func submit(_ command: GroupCapabilityCommand) async throws -> GroupCapabilityRecoveryResult { throw CancellationError() }
    func recover(_ command: GroupCapabilityCommand, action: OperationRecoveryRequest.Action) async throws -> GroupCapabilityRecoveryResult { throw CancellationError() }
}

extension ConversationStoreTests {
    @Test("从会话列表推入群聊时，转场开始就有群名和设置按钮")
    func conversationHeaderIsReadyWhenPushBegins() async throws {
        await UITestWindowOwnership.acquire()
        defer { UITestWindowOwnership.release() }
        let rooms = ["周末出游", "读书会"].map {
            ConversationListItem(id: RoomID(uuid: UUID()).rawValue, title: $0,
                                 preview: "", lastActivity: .now, isOutgoing: false, kind: .group)
        }
        let source = SequencedConversationDataSource()
        let list = makeConversationListStore(dataSource: source, userID: UserID(uuid: UUID()).rawValue)
        let load = Task { await list.refresh() }
        await source.waitUntilSummaryRequestCount(1)
        await source.completeSummaryRequest(at: 0, with: rooms)
        await load.value

        let navigation = RootNavigationStore()
        let presentation = ConversationSnapshotPresentation()
        let probe = ConversationPushProbe.Controller()
        let host = UIHostingController(rootView: NavigationStack(path: navigation.pathBinding) {
            ConversationSnapshotList(store: list, query: "", navigation: navigation, presentation: presentation)
                .background(ConversationPushProbe(controller: probe))
                .navigationTitle("消息")
                .conversationDestinations(.init(conversationStore: list, groupInvitationStore: nil, navigation: navigation))
        })
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            Task { for index in rooms.indices { await source.completeMessageRequest(at: index, with: []) } }
        }
        func waitUntil(_ stage: String, _ condition: @MainActor () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await condition()) {
                try #require(ContinuousClock.now < deadline, "等待\(stage)")
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        for (index, room) in rooms.enumerated() {
            try await waitUntil("会话列表展示") { probe.visible && presentation.snapshot.rows.count == rooms.count }
            probe.header = nil
            let roomID = try RoomID(room.id)
            list.prefetchRoomOnEntry(roomID: room.id)
            withAnimation { navigation.pushConversation(.init(roomID: roomID)) }
            try await waitUntil("捕获转场开始时的导航栏") { probe.header != nil }
            let header = try #require(probe.header)
            #expect(header.title == room.title)
            #expect(header.hasPrincipal)
            #expect(header.hasTools)
            try await waitUntil("消息读取仍阻塞时完成推入") {
                guard probe.navigationController?.transitionCoordinator == nil else { return false }
                return await source.hasPendingMessageRequest(at: index)
            }
            await source.completeMessageRequest(at: index, with: [])
            withAnimation { navigation.popLast() }
        }
        try await waitUntil("回到会话列表") { probe.visible }
    }

    @Test("进入会话时不枚举转发目标，打开选择器后复用同一份结果")
    func forwardTargetsAreBuiltOnFirstUse() {
        var reads = 0
        let store = ConversationDetailStore(
            environment: .init(userID: UserID(uuid: UUID()).rawValue,
                               projections: .init(dataSource: ConversationDataSourceFake(summaries: [], messages: []))),
            context: .init(roomID: RoomID(uuid: UUID()).rawValue, kind: .group, makeForwardTargets: {
                reads += 1
                return []
            }))
        #expect(reads == 0)
        #expect(store.forwardTargets.isEmpty)
        #expect(store.forwardTargets.isEmpty)
        #expect(reads == 1)
    }
}

private extension SequencedConversationDataSource {
    func hasPendingMessageRequest(at index: Int) -> Bool {
        messageContinuations.indices.contains(index) && messageContinuations[index] != nil
    }
}

/// 在源页面记录推入动画开始时的值，避免后续 SwiftUI 更新补上工具栏后误通过。
private struct ConversationPushProbe: UIViewControllerRepresentable {
    let controller: Controller
    func makeUIViewController(context: Context) -> Controller { controller }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        var visible = false
        var header: (title: String?, hasPrincipal: Bool, hasTools: Bool)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            visible = true
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            visible = false
            transitionCoordinator?.animate(alongsideTransition: { [weak self] context in
                guard let item = context.viewController(forKey: .to)?.navigationItem else { return }
                self?.header = (
                    item.title,
                    item.titleView != nil || !item.centerItemGroups.isEmpty,
                    item.rightBarButtonItem != nil || !item.trailingItemGroups.isEmpty
                )
            }, completion: nil)
        }
    }
}
