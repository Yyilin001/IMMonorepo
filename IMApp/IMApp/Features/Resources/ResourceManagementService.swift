import Foundation
import IMClientKit
import IMCore
import UniformTypeIdentifiers

/// Account-scoped composition of local facts, current message authority and
/// the existing transfer owner. Views never obtain provider URLs or paths to delete.
nonisolated struct ResourceManagementService: Sendable {
    let center: ResourceCenter
    let localStore: GRDBLocalSyncStore
    let downloader: any ConversationMediaDownloading
    let directory: any RoomResourceDirectoryReading

    func changes() async -> ProjectionChangeSubscription { await localStore.projectionChanges() }

    func thumbnail(_ key: ResourceKey, using cache: LocalMediaThumbnailCache) async throws -> SendableImage? {
        guard let detail = try await center.details(for: key),
              [.image, .animatedImage, .video].contains(detail.descriptor.kind),
              detail.variants.contains(where: { variant in
                  guard case .original = variant.descriptor.key.rendition, case .available = variant.localState else { return false }
                  return true
              }), let source = detail.sources.first else { return nil }
        guard let lease = try await downloader.borrowCached(.init(mediaID: key.mediaID), message: source.location) else { return nil }
        let image = await cache.thumbnail(fileURL: lease.fileURL, maximumPixelSize: 512,
            kind: detail.descriptor.kind == .video ? .video : .image)
        await lease.release()
        try Task.checkCancellation()
        guard try await center.containsSource(source, for: key) else { throw ResourceStorageError.unavailable }
        return image
    }

    func synchronize(room: RoomID, category: ResourceCategory, restart: Bool) async throws -> Bool {
        let page = try await center.synchronize(roomID: room, query: .init(category: category), using: directory, restart: restart)
        return page?.nextCursor != nil
    }

    func borrow(_ key: ResourceKey, source: ResourceMessageSource, contentType: String) async throws -> ConversationMediaFileLease {
        guard try await center.containsSource(source, for: key) else { throw ResourceStorageError.unavailable }
        // Persist the accepted read demand before the presentation's network
        // authorization or capacity wait. A disappearing page may detach its
        // waiter, but cannot erase this account-owned recovery intent.
        switch try await center.prepareMessageDownload(mediaID: key.mediaID, message: source.location) {
        case .local, .queued: break
        }
        try Task.checkCancellation()
        let downloaded = try await downloader.download(.init(mediaID: key.mediaID), message: source.location)
        let original = try await downloaded.borrowFile()
        let lease: ConversationMediaFileLease
        do {
            if let ext = UTType(mimeType: contentType)?.preferredFilenameExtension {
                lease = try await original.forPresentation(fileExtension: ext.lowercased())
                await original.release()
            } else { lease = original }
        } catch { await original.release(); throw error }
        do {
            try Task.checkCancellation()
            guard try await center.containsSource(source, for: key) else { throw ResourceStorageError.unavailable }
            return lease
        } catch { await lease.release(); throw error }
    }
}

nonisolated enum ResourceFailure {
    static func message(_ error: any Error) -> String {
        switch error {
        case ResourceAutomaticDownloadError.policyRestricted: "此文件不符合自动下载设置，可调整设置或主动下载。"
        case ResourceDownloadControlError.paused: "下载已暂停，请到传输任务中继续下载。"
        case ResourceTransferManagementError.actionUnavailable: "任务状态已变化，当前无法执行此操作。"
        case ResourceStorageError.expiredCleanupPlan: "清理预览已过期，请重新预览。"
        case ResourceStorageError.capacityExceeded: "资源任务繁忙或空间不足，请稍后重试。"
        case ResourceStorageError.integrityMismatch: "文件校验失败，请重新下载。"
        case ClientResourceDirectoryError.notVisible, ResourceStorageError.unavailable,
             ResourceStorageError.closed, ClientMediaTransferError.authorizationDenied,
             MediaFileAccessError.unavailable: "资源当前不可访问，请联网后重试。"
        default: "暂时无法完成，请稍后重试。"
        }
    }
}
