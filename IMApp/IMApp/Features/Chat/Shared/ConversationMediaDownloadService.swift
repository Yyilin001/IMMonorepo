import Foundation
import IMClientKit
import IMCore

/// 一个本地的、可分享的媒体文件。
///
/// 它刻意不包含提供方 URL、凭据或服务端文件名；
/// 这些信息始终留在 ClientKit 的一次性授权与传输边界之内。
struct DownloadedConversationMedia: Hashable, Identifiable, Sendable {
    let mediaID: MediaID
    let fileURL: URL
    private let cached: ResourceCachedFile?

    init(mediaID: MediaID, fileURL: URL) {
        self.mediaID = mediaID; self.fileURL = fileURL; cached = nil
    }
    fileprivate init(_ cached: ResourceCachedFile) {
        mediaID = cached.mediaID; fileURL = cached.fileURL; self.cached = cached
    }
    /// A bare path never grants file access. The account cache issues a fresh
    /// borrow for every decoder, player or export operation.
    func borrowFile() async throws -> ConversationMediaFileLease {
        guard let cached else { throw MediaFileAccessError.unavailable }
        do { return .init(try await cached.borrowFile()) }
        catch ResourceStorageError.capacityExceeded { throw MediaFileAccessError.overloaded }
        catch is CancellationError { throw CancellationError() }
        catch { throw MediaFileAccessError.unavailable }
    }
    var id: MediaID { mediaID }
}

enum MediaFileAccessError: Error, Equatable { case unavailable, overloaded }

/// The ClientKit lease is the sole ownership claim. Dropping this wrapper
/// releases the same claim through the lease's deinit backstop.
nonisolated final class ConversationMediaFileLease: Sendable, Identifiable {
    let id = UUID()
    let fileURL: URL
    private let lease: ResourceFileLease
    fileprivate init(_ lease: ResourceFileLease) { self.lease = lease; fileURL = lease.fileURL }
    func release() async { await lease.release() }
    func forPresentation(fileExtension: String) async throws -> ConversationMediaFileLease {
        .init(try await lease.forPresentation(fileExtension: fileExtension))
    }
    func forExport(fileName: ResourceExportFileName) async throws -> ConversationMediaFileLease {
        .init(try await lease.forExport(fileName: fileName))
    }
}

extension MediaPresentation {
    nonisolated static let previewableOriginalByteCount: ClosedRange<Int64> = 1...(32 * 1_024 * 1_024)
    nonisolated var canDownsampleLocalOriginal: Bool {
        kind == .image && Self.previewableOriginalByteCount.contains(byteCount)
    }
}

struct ConversationBubblePreview: Sendable {
    let file: DownloadedConversationMedia
    let image: SendableImage
    let isOriginal: Bool
}

protocol ConversationMediaDownloading: Sendable {
    func downloadFavorite(_ media: MediaReference, favoriteID: UUID) async throws -> DownloadedConversationMedia
    func playback(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourcePlaybackSession?
    func originalAvailability(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourceOriginalAvailability?
    func cachedFile(_ media: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia?
    /// 只读取当前消息已保存在本机的文件。未命中也不会联网。
    func localFile(_ media: MediaReference, message: MediaMessageLocation) async throws -> DownloadedConversationMedia?
    func localBubblePreview(_ media: MediaReference, message: MediaMessageLocation, presentation: MediaPresentation,
                            thumbnails: LocalMediaThumbnailCache) async throws -> ConversationBubblePreview?
    func localOriginalImage(_ media: MediaReference, message: MediaMessageLocation,
                            thumbnails: LocalMediaThumbnailCache, maximumPixelSize: Int) async throws -> SendableImage?
    func expandedPreview(_ media: MediaReference, message: MediaMessageLocation, presentation: MediaPresentation,
                         thumbnails: LocalMediaThumbnailCache) async throws -> SendableImage?
    func localImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia?
    func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia
    func cachedImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia?
    func borrowCached(_ media: MediaReference, message: MediaMessageLocation?) async throws -> ConversationMediaFileLease?
    /// 优先借用来源有效的本地文件，缺失时才申请下载并校验字节。
    ///
    /// 实现绝不能返回提供方目标地址。
    ///
    /// - Parameters:
    ///   - media: 待下载的媒体引用。
    ///   - message: 媒体所在消息的位置，可为空。
    /// - Returns: 可分享的本地媒体文件。
    /// - Throws: 授权失败或传输失败时抛出。
    func download(_ media: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia
}

extension ConversationMediaDownloading {
    func localBubblePreview(_ media: MediaReference, message: MediaMessageLocation, presentation: MediaPresentation,
                            thumbnails: LocalMediaThumbnailCache) async throws -> ConversationBubblePreview? { nil }
    func localOriginalImage(_ media: MediaReference, message: MediaMessageLocation,
                            thumbnails: LocalMediaThumbnailCache, maximumPixelSize: Int) async throws -> SendableImage? {
        guard let file = try await localFile(media, message: message) else { return nil }
        let lease = try await file.borrowFile()
        let image = await thumbnails.thumbnail(fileURL: lease.fileURL, maximumPixelSize: maximumPixelSize, priority: .visible)
        await lease.release()
        try Task.checkCancellation()
        return image
    }
    func expandedPreview(_ media: MediaReference, message: MediaMessageLocation, presentation: MediaPresentation,
                         thumbnails: LocalMediaThumbnailCache) async throws -> SendableImage? { nil }

    /// 使用已保存的预览，只有普通静态图片才允许用本机原件生成缩略图。
    /// 原件仍归原件入口管理，不能把它登记成服务端的预览变体。
    func localDisplayImage(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize,
                           allowOriginal: Bool) async throws -> (file: DownloadedConversationMedia, isOriginal: Bool)? {
        if let preview = try await localImagePreview(media, message: message, size: size) {
            return (preview, false)
        }
        try Task.checkCancellation()
        guard allowOriginal, let original = try await localFile(media, message: message) else { return nil }
        return (original, true)
    }

    func displayImage(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize,
                      kind: MediaPresentation.Kind, byteCount: Int64) async throws -> DownloadedConversationMedia {
        if kind == .image, MediaPresentation.previewableOriginalByteCount.contains(byteCount),
           let local = try await localDisplayImage(media, message: message, size: size, allowOriginal: true) {
            return local.file
        }
        try Task.checkCancellation()
        return try await imagePreview(media, message: message, size: size)
    }

    func downloadFavorite(_ media: MediaReference, favoriteID: UUID) async throws -> DownloadedConversationMedia {
        throw MediaFileAccessError.unavailable
    }
    func playback(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourcePlaybackSession? { nil }
    func originalAvailability(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourceOriginalAvailability? { nil }
    func localFile(_ media: MediaReference, message: MediaMessageLocation) async throws -> DownloadedConversationMedia? { nil }
    func localImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia? { nil }
    func cachedImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia? { nil }
    func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia {
        throw MediaFileAccessError.unavailable
    }
}

/// 可选的本地缓存能力。
///
/// 它与下载能力分离，使既有的测试/远端实现不会因此获得文件系统权限。
protocol ConversationMediaCacheDiscarding: Sendable {
    func invalidate(_ media: MediaReference, from message: MediaMessageLocation) async
}

enum DeviceLocalStorageError: Error, Equatable, Sendable {
    case fileSystemFailure
    case backupExclusionNotApplied
}

/// 把 的设备本地存储策略应用到存放本地同步状态或已下载媒体的目录。
///
/// 此目录保存前台下载缓存，采用 `Complete` 保护级别。
/// 后台上传源文件和完成回调 inbox 由各自的文件所有者管理。
enum DeviceLocalStoragePolicy {
    static func prepareManagedDirectory(
        _ directory: URL,
        fileManager: FileManager = .default
    ) throws -> URL {
        var managedDirectory = directory.standardizedFileURL
        do {
            try fileManager.createDirectory(at: managedDirectory, withIntermediateDirectories: true)
            try applyBackupExclusion(to: &managedDirectory)
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: managedDirectory.path
            )
        } catch let error as DeviceLocalStorageError {
            throw error
        } catch {
            throw DeviceLocalStorageError.fileSystemFailure
        }
        return managedDirectory
    }

    static func applyToManagedFile(
        _ fileURL: URL,
        fileManager: FileManager = .default
    ) throws {
        var managedFile = fileURL.standardizedFileURL
        do {
            try applyBackupExclusion(to: &managedFile)
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: managedFile.path
            )
        } catch let error as DeviceLocalStorageError {
            throw error
        } catch {
            throw DeviceLocalStorageError.fileSystemFailure
        }
    }

    private static func applyBackupExclusion(to url: inout URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        guard try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw DeviceLocalStorageError.backupExclusionNotApplied
        }
    }
}

/// Presentation adapter for the account ResourceCenter. It owns no paths,
/// cache records or pin counters; ClientKit owns all byte lifetimes.
actor ForegroundConversationMediaDownloader: ConversationMediaDownloading, ConversationMediaCacheDiscarding {
    private struct BubbleKey: Hashable {
        let message: MediaMessageLocation
        let mediaID: MediaID
        let allowOriginal: Bool
        let thumbnails: ObjectIdentifier
    }
    private struct BubbleRead {
        let operation: SharedOperation<ConversationBubblePreview?>
        var readers = 0
    }
    private var bubbleReads: [BubbleKey: BubbleRead] = [:]

    /// 点击会话、首屏准备和可见行共用一次本机读取。只合并同一账号、消息和解码缓存的请求。
    func localBubblePreview(_ media: MediaReference, message: MediaMessageLocation, presentation: MediaPresentation,
                            thumbnails: LocalMediaThumbnailCache) async throws -> ConversationBubblePreview? {
        try requireOpen()
        guard media.mediaID == presentation.mediaID else { throw MediaFileAccessError.unavailable }
        let key = BubbleKey(message: message, mediaID: media.mediaID,
                            allowOriginal: presentation.canDownsampleLocalOriginal, thumbnails: ObjectIdentifier(thumbnails))
        let work: SharedOperation<ConversationBubblePreview?>
        if let read = bubbleReads[key] {
            work = read.operation
        } else {
            guard bubbleReads.count < 16 else { throw MediaFileAccessError.overloaded }
            work = SharedOperation { [cache] in
                try await Self.decodeLocal(cache: cache, media: media, message: message, size: .large,
                    acceptAlternateSize: true, maximumPixelSize: ConversationDetailStore.bubbleImageMaxPixelSize,
                    allowOriginal: key.allowOriginal, thumbnails: thumbnails)
            }
            bubbleReads[key] = BubbleRead(operation: work)
        }
        bubbleReads[key]?.readers += 1
        defer {
            if var read = bubbleReads[key], read.operation === work {
                read.readers -= 1
                if read.readers == 0 {
                    bubbleReads[key] = nil
                    work.cancel()
                } else { bubbleReads[key] = read }
            }
        }
        let value = try await work.value
        try requireOpen()
        guard bubbleReads[key]?.operation === work else { throw CancellationError() }
        return value
    }

    /// 整个解码过程只持有一次租约。气泡优先复用大预览或本机原件按气泡分辨率下采样，
    /// 点开大图预览时只接受大预览或本机原件。
    private static func decodeLocal(cache: ResourceDownloadCache, media: MediaReference, message: MediaMessageLocation,
                                    size: MediaImagePreviewSize, acceptAlternateSize: Bool, maximumPixelSize: Int,
                                    allowOriginal: Bool,
                                    thumbnails: LocalMediaThumbnailCache) async throws -> ConversationBubblePreview? {
        let file: ResourceCachedFile, lease: ResourceFileLease, original: Bool
        if let local = try await cache.borrowLocalImagePreview(media, message: message, size: size,
                                                               acceptAlternateSize: acceptAlternateSize) {
            file = local.file
            lease = local.lease
            original = false
        } else if allowOriginal, let local = try await cache.borrowLocalFile(media, message: message) {
            file = local.file
            lease = local.lease
            original = true
        } else { return nil }
        let image = await thumbnails.thumbnail(fileURL: lease.fileURL, maximumPixelSize: maximumPixelSize, priority: .visible)
        await lease.release()
        try Task.checkCancellation()
        guard let image else { throw MediaFileAccessError.unavailable }
        return .init(file: .init(file), image: image, isOriginal: original)
    }

    func localOriginalImage(_ media: MediaReference, message: MediaMessageLocation,
                            thumbnails: LocalMediaThumbnailCache, maximumPixelSize: Int) async throws -> SendableImage? {
        try requireOpen()
        guard let local = try await cache.borrowLocalFile(media, message: message) else { return nil }
        let image = await thumbnails.thumbnail(fileURL: local.lease.fileURL, maximumPixelSize: maximumPixelSize, priority: .visible)
        await local.lease.release()
        try requireOpen()
        return image
    }

    func expandedPreview(_ media: MediaReference, message: MediaMessageLocation, presentation: MediaPresentation,
                         thumbnails: LocalMediaThumbnailCache) async throws -> SendableImage? {
        try requireOpen()
        guard media.mediaID == presentation.mediaID else { throw MediaFileAccessError.unavailable }
        if let local = try await Self.decodeLocal(cache: cache, media: media, message: message, size: .large,
                                                  acceptAlternateSize: false,
                                                  maximumPixelSize: MediaImagePreviewSize.large.rawValue,
                                                  allowOriginal: presentation.canDownsampleLocalOriginal, thumbnails: thumbnails) {
            try requireOpen()
            return local.image
        }
        try requireOpen()
        let file = try await cache.imagePreview(media, message: message, size: .large)
        let lease = try await file.borrowFile()
        let image = await thumbnails.thumbnail(fileURL: lease.fileURL, maximumPixelSize: MediaImagePreviewSize.large.rawValue)
        await lease.release()
        try requireOpen()
        return image
    }

    func playback(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourcePlaybackSession? {
        try requireOpen()
        let session = try await cache.playback(media, message: message)
        do { try requireOpen(); try Task.checkCancellation(); return session }
        catch { await session?.close(); throw error }
    }

    private var maintenance: Task<Void, Never>?
    private let business: ResourceService?
    private let cache: ResourceDownloadCache
    private let center: ResourceCenter
    private var closed = false

    init(cache: ResourceDownloadCache, center: ResourceCenter, business: ResourceService? = nil) {
        self.business = business
        self.cache = cache; self.center = center
    }

    func download(_ media: MediaReference, message: MediaMessageLocation? = nil) async throws -> DownloadedConversationMedia {
        try requireOpen()
        let file: ResourceCachedFile
        do {
            if business == nil, let message {
                // Unknown versions persist as logical demands; the authenticated
                // leaf resolves their byte identity without creating another task.
                _ = try await center.prepareMessageDownload(mediaID: media.mediaID, message: message)
            }
            if let business { file = try await business.download(media, message: message) }
            else { file = try await cache.download(media, message: message) }
        }
        catch ResourceStorageError.closed { throw CancellationError() }
        catch DirectoryServiceError.closed { throw CancellationError() }
        try requireOpen()
        scheduleMaintenance()
        return .init(file)
    }

    func originalAvailability(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourceOriginalAvailability? {
        try requireOpen()
        return try await cache.originalAvailability(media, message: message)
    }

    func downloadFavorite(_ media: MediaReference, favoriteID: UUID) async throws -> DownloadedConversationMedia {
        try requireOpen()
        let file = try await cache.downloadFavorite(media, favoriteID: favoriteID)
        try requireOpen()
        try Task.checkCancellation()
        scheduleMaintenance()
        return .init(file)
    }

    private func scheduleMaintenance() {
        guard maintenance == nil, !closed else { return }
        maintenance = Task {
            defer { maintenance = nil }
            do {
                // Coalesce a burst of completions. Foreground access and quota
                // admission remain independent of this best-effort sweep.
                try await Task.sleep(for: .seconds(2))
                try await performMaintenance()
            } catch is CancellationError {} catch {
                // The next sweep and account activation both reconcile files.
            }
        }
    }

    func borrowCached(_ media: MediaReference, message: MediaMessageLocation?) async throws -> ConversationMediaFileLease? {
        try requireOpen()
        guard let lease = try await cache.borrowCached(media, message: message) else { return nil }
        do { try requireOpen(); try Task.checkCancellation(); return .init(lease) }
        catch { await lease.release(); throw error }
    }

    func cachedFile(_ media: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia? {
        try requireOpen()
        guard let file = try await cache.cachedFile(media, message: message) else { return nil }
        try requireOpen(); try Task.checkCancellation()
        return .init(file)
    }

    func localFile(_ media: MediaReference, message: MediaMessageLocation) async throws -> DownloadedConversationMedia? {
        try requireOpen()
        guard let file = try await cache.localFile(media, message: message) else { return nil }
        try requireOpen(); try Task.checkCancellation()
        return .init(file)
    }

    func localImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia? {
        try requireOpen()
        guard let file = try await cache.localImagePreview(media, message: message, size: size) else { return nil }
        try requireOpen(); try Task.checkCancellation()
        return .init(file)
    }

    func cachedImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia? {
        try requireOpen()
        guard let file = try await cache.cachedImagePreview(media, message: message, size: size) else { return nil }
        try requireOpen(); try Task.checkCancellation()
        return .init(file)
    }

    func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia {
        try requireOpen()
        let file = try await cache.imagePreview(media, message: message, size: size, acceptAlternateSize: true)
        try requireOpen()
        return .init(file)
    }

    func avatar(_ authorization: AvatarReadGrant) async throws -> ConversationMediaFileLease {
        try requireOpen()
        let use: ResourceFileLease
        do {
            let file = try await cache.avatar(authorization)
            use = try await file.borrowFile()
        } catch ResourceStorageError.closed { throw CancellationError() }
        do { try requireOpen() }
        catch { await use.release(); throw error }
        // The current borrow URL can differ from the handle's earlier cache
        // hint after promotion. The decoder owns this exact lease until done.
        return .init(use)
    }

    func invalidate(_ media: MediaReference, from message: MediaMessageLocation) async {
        for key in bubbleReads.keys where key.mediaID == media.mediaID && key.message == message {
            bubbleReads.removeValue(forKey: key)?.operation.cancel()
        }
        await cache.invalidateMessage(message, mediaID: media.mediaID)
    }

    func discard(_ media: MediaReference) async {
        for key in bubbleReads.keys where key.mediaID == media.mediaID {
            bubbleReads.removeValue(forKey: key)?.operation.cancel()
        }
        try? await cache.discard(media.mediaID)
    }

    func performMaintenance(now: Date = Date()) async throws {
        try requireOpen()
        try await center.maintainCache(now: now)
    }

    func attachBackgroundDownloads(_ coordinator: BackgroundDownloadCoordinator) async throws {
        try requireOpen()
        try await center.attachBackgroundDownloads(coordinator)
    }
    func runRecovery() async throws {
        try requireOpen()
        try await cache.runRecovery()
    }

    /// Normal account close preserves verified cache bytes. Account retirement
    /// removes the incarnation only after all real consumers and I/O drain.
    func close() async throws {
        closed = true
        let reads = bubbleReads.values
        bubbleReads.removeAll()
        for read in reads { read.operation.cancel() }
        maintenance?.cancel()
        for read in reads { _ = await read.operation.result }
        await maintenance?.value
        await center.close()
    }

    private func requireOpen() throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
    }
}
