import IMServerContracts
import Foundation
import IMCore

/// 对象存储细节所属的边界。
///
/// 生产适配器可以使用 S3、CDN 或其他提供方，而不会把提供方凭据泄漏到 IM 权威库或协议中。
public protocol MediaObjectProvider: Sendable {
    /// 为指定媒体签发下载目标。
    ///
    /// - Parameters:
    ///   - mediaID: 目标媒体标识。
    ///   - expiresAt: 目标到期时刻。
    /// - Returns: 提供方对象目标。
    /// - Throws: 提供方失败时抛出。
    func issueDownloadTarget(mediaID: MediaID, expiresAt: Date) async throws -> ResourceTransferPlan
    func issueDownloadTarget(mediaID: MediaID, expiresAt: Date, range: ResourceReadRange?) async throws -> ResourceTransferPlan
}

public extension MediaObjectProvider {
    func issueDownloadTarget(mediaID: MediaID, expiresAt: Date, range: ResourceReadRange?) async throws -> ResourceTransferPlan {
        guard range == nil else { throw ResourceProviderError.unsupportedCapability }
        return try await issueDownloadTarget(mediaID: mediaID, expiresAt: expiresAt)
    }
}

/// 媒体下载可见性校验边界。
public protocol MediaStore: Sendable {
    /// 校验已认证用户与设备当前是否有权下载指定媒体。
    ///
    /// - Throws: 无可见性或设备失效时抛出 ``MediaStoreError/downloadNotAuthorized``。
    func authorizeDownload(requesterUserID: UserID, deviceID: DeviceID, mediaID: MediaID) async throws
}

/// A favorite owns an independent, revocable reference. Neither a different
/// favorite nor a live room membership can satisfy this request.
public protocol FavoriteMediaAuthorizing: MediaStore {
    func authorizeFavorite(requesterUserID: UserID, deviceID: DeviceID, favoriteID: UUID, mediaID: MediaID) async throws
}

public protocol FavoriteMediaResolving: Sendable {
    func favoriteTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, favoriteID: UUID,
                        size: MediaImagePreviewSize?, range: ResourceReadRange?) async throws -> MediaDownloadTargetEnvelope
}

public protocol FavoritePreviewProviding: Sendable {
    func issueImagePreviewTarget(mediaID: MediaID, home: ResourceHome, size: MediaImagePreviewSize,
                                 expiresAt: Date) async throws -> MediaDownloadTargetEnvelope
}

/// 需认证的媒体边缘下载用例。
///
/// 薄 HTTP 处理层只负责解码设备身份与媒体标识，然后调用本服务；
/// 它不得自行实现成员关系、消息撤回或提供方会话策略。
public protocol MediaDownloadTargetResolving: Sendable {
    /// 为单个已认证设备解析可用的提供方对象目标。
    ///
    /// - Parameters:
    ///   - actorUserID: 发起下载的用户。
    ///   - deviceID: 发起下载的设备。
    ///   - mediaID: 目标媒体标识。
    ///   - message: 媒体所属消息位置；边界实现当前仅支持为空。
    /// - Returns: 仅在本进程内使用的提供方对象目标。
    /// - Throws: 设备不匹配、无可见性、媒体不可用或提供方交换失败时抛出。
    func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation?) async throws -> ResourceTransferPlan
    func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation?,
                        range: ResourceReadRange?) async throws -> ResourceTransferPlan
    func imagePreviewTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> MediaDownloadTargetEnvelope

}

public extension MediaDownloadTargetResolving {
    func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation?,
                        range: ResourceReadRange?) async throws -> ResourceTransferPlan {
        guard range == nil else { throw ResourceProviderError.unsupportedCapability }
        return try await downloadTarget(actorUserID: actorUserID, deviceID: deviceID, mediaID: mediaID, message: message)
    }

    func imagePreviewTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> MediaDownloadTargetEnvelope {
        throw MediaStoreError.downloadNotAuthorized
    }
}

/// Only called after the same message visibility checks used for originals.
public protocol MediaImagePreviewProviding: Sendable {
    func issueImagePreviewTarget(mediaID: MediaID, roomID: RoomID, size: MediaImagePreviewSize, expiresAt: Date) async throws -> MediaDownloadTargetEnvelope
}

/// 媒体边缘下载的标准实现：只读可见性校验 + 签发短期下载计划 + 签发后复检。
public struct MediaEdgeDownloadService: MediaDownloadTargetResolving, FavoriteMediaResolving {
    private let store: any MediaStore
    private let provider: any MediaObjectProvider
    private let downloadLimits: MediaDownloadLimits
    private let now: @Sendable () -> Date

    public init(
        store: any MediaStore,
        provider: any MediaObjectProvider,
        downloadLimits: MediaDownloadLimits = .standard,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store
        self.provider = provider
        self.downloadLimits = downloadLimits
        self.now = now
    }

    public func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation? = nil) async throws -> ResourceTransferPlan {
        try await downloadTarget(actorUserID: actorUserID, deviceID: deviceID, mediaID: mediaID, message: message, range: nil)
    }

    public func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID,
                               message: MediaMessageLocation?, range: ResourceReadRange?) async throws -> ResourceTransferPlan {
        guard message == nil else { throw MediaEdgeHTTPHandlerError.messageOwnerUnavailable }
        try Task.checkCancellation()
        try await store.authorizeDownload(requesterUserID: actorUserID, deviceID: deviceID, mediaID: mediaID)
        let instant = now()
        guard let expiry = postgresFutureTimestamp(now: instant, interval: downloadLimits.grantLifetime) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let target = try await provider.issueDownloadTarget(mediaID: mediaID, expiresAt: expiry, range: range)
        try Task.checkCancellation()
        let completionTime = now()
        guard postgresTimestampCanEncode(completionTime) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        guard range.map({ $0.matches(target) }) ?? (target.mode == .httpGet), target.checksum != nil,
              target.expiresAt > completionTime, target.expiresAt <= expiry
        else { throw MediaEdgeHTTPHandlerError.invalidProviderTarget }
        // 提供方签名期间权限或设备状态可能失效，返回前再次复检。
        try await store.authorizeDownload(requesterUserID: actorUserID, deviceID: deviceID, mediaID: mediaID)
        try Task.checkCancellation()
        let returnedAt = now()
        guard postgresTimestampCanEncode(returnedAt) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        guard target.expiresAt > returnedAt else { throw MediaStoreError.downloadNotAuthorized }
        return target
    }
}


extension MediaEdgeDownloadService {
    public func favoriteTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, favoriteID: UUID,
                               size: MediaImagePreviewSize?, range: ResourceReadRange?) async throws -> MediaDownloadTargetEnvelope {
        guard let owner = store as? any FavoriteMediaAuthorizing else { throw MediaStoreError.downloadNotAuthorized }
        try Task.checkCancellation()
        try await owner.authorizeFavorite(requesterUserID: actorUserID, deviceID: deviceID, favoriteID: favoriteID, mediaID: mediaID)
        guard let expiry = postgresFutureTimestamp(now: now(), interval: downloadLimits.grantLifetime) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let result: MediaDownloadTargetEnvelope
        if let size {
            guard range == nil, let previews = provider as? any FavoritePreviewProviding
            else { throw MediaStoreError.downloadNotAuthorized }
            result = try await previews.issueImagePreviewTarget(mediaID: mediaID, home: .account(actorUserID),
                size: size, expiresAt: expiry)
            guard result.preview?.key.resource == ResourceKey(home: .account(actorUserID), mediaID: mediaID)
            else { throw MediaEdgeHTTPHandlerError.invalidProviderTarget }
        } else {
            let plan = try await provider.issueDownloadTarget(mediaID: mediaID, expiresAt: expiry, range: range)
            guard range.map({ $0.matches(plan) }) ?? (plan.mode == .httpGet)
            else { throw MediaEdgeHTTPHandlerError.invalidProviderTarget }
            result = try .init(plan: plan)
        }
        try Task.checkCancellation()
        try await owner.authorizeFavorite(requesterUserID: actorUserID, deviceID: deviceID, favoriteID: favoriteID, mediaID: mediaID)
        guard result.plan.expiresAt > now(), result.plan.expiresAt <= expiry
        else { throw MediaEdgeHTTPHandlerError.invalidProviderTarget }
        return result
    }
}
