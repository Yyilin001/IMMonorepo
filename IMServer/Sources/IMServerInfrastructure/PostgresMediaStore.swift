import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// 消息附件下载可见性校验的 PostgreSQL 实现。
public struct PostgresMediaStore: FavoriteMediaAuthorizing {
    private let database: any Database

    public init(database: any Database) {
        self.database = database
    }

    public func authorizeDownload(requesterUserID: UserID, deviceID: DeviceID, mediaID: MediaID) async throws {
        try await authorize(requesterUserID: requesterUserID, deviceID: deviceID, mediaID: mediaID, favoriteID: nil)
    }

    public func authorizeFavorite(requesterUserID: UserID, deviceID: DeviceID, favoriteID: UUID, mediaID: MediaID) async throws {
        try await authorize(requesterUserID: requesterUserID, deviceID: deviceID, mediaID: mediaID, favoriteID: favoriteID)
    }

    private func authorize(requesterUserID: UserID, deviceID: DeviceID, mediaID: MediaID, favoriteID: UUID?) async throws {
        let requester = try persistenceUUID(requesterUserID, invalid: MediaStoreError.mediaUnavailable)
        let device = try persistenceUUID(deviceID, invalid: MediaStoreError.mediaUnavailable)
        let media = try persistenceUUID(mediaID, invalid: MediaStoreError.mediaUnavailable)
        guard let sql = database as? any SQLDatabase else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let authorized = try await PostgresMediaVisibilityAuthorization.isAuthorized(
            mediaID: media,
            requesterUserID: requester,
            deviceID: device,
            favoriteID: favoriteID,
            on: sql
        )
        guard authorized else { throw MediaStoreError.downloadNotAuthorized }
    }
}
