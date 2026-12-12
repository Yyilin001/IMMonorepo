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

protocol ConversationMediaDownloading: Sendable {
    func downloadFavorite(_ media: MediaReference, favoriteID: UUID) async throws -> DownloadedConversationMedia
    func playback(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourcePlaybackSession?
    func originalAvailability(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourceOriginalAvailability?
    func cachedFile(_ media: MediaReference, message: MediaMessageLocation?) async throws -> DownloadedConversationMedia?
    func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia
    func cachedImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia?
    func borrowCached(_ media: MediaReference, message: MediaMessageLocation?) async throws -> ConversationMediaFileLease?
    /// 在返回可借用的本地文件之前，先重新授权并校验缓存或下载字节。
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
    func downloadFavorite(_ media: MediaReference, favoriteID: UUID) async throws -> DownloadedConversationMedia {
        throw MediaFileAccessError.unavailable
    }
    func playback(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourcePlaybackSession? { nil }
    func originalAvailability(_ media: MediaReference, message: MediaMessageLocation) async throws -> ResourceOriginalAvailability? { nil }
    func cachedImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia? { nil }
    func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia {
        throw MediaFileAccessError.unavailable
    }
}

/// 可选的本地缓存能力。
///
/// 它与下载能力分离，使既有的测试/远端实现不会因此获得文件系统权限。
protocol ConversationMediaCacheDiscarding: Sendable {
    func discard(_ media: MediaReference) async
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

    func cachedImagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia? {
        try requireOpen()
        guard let file = try await cache.cachedImagePreview(media, message: message, size: size) else { return nil }
        try requireOpen(); try Task.checkCancellation()
        return .init(file)
    }

    func imagePreview(_ media: MediaReference, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> DownloadedConversationMedia {
        try requireOpen()
        let file = try await cache.imagePreview(media, message: message, size: size)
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

    func discard(_ media: MediaReference) async { try? await cache.discard(media.mediaID) }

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
        maintenance?.cancel()
        await maintenance?.value
        await center.close()
    }

    private func requireOpen() throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
    }
}
