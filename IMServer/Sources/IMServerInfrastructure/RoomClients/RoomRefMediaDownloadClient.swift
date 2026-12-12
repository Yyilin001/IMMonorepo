import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import SQLKit

/// 消息下载通过新的房间轮次检查可见性。所有者数据库只存储
/// 限定范围的提供方授权，不用于查询房间事实。
public struct RoomRefMediaDownloadClient: MediaDownloadTargetResolving, FavoriteMediaResolving {
    private let local: MediaEdgeDownloadService
    private let rooms: any RoomShardRouting
    private let owners: [String: MessageMediaOwner]
    private let controlDatabase: any Database
    private let authorization: ActorRoomMediaAuthorizationPort
    private let callTimeout: Duration
    private let now: @Sendable () -> Date

    public init(local: MediaEdgeDownloadService, rooms: any RoomShardRouting,
                owners: [String: MessageMediaOwner], controlDatabase: any Database,
                authorization: ActorRoomMediaAuthorizationPort,
                callTimeout: Duration = .seconds(10),
                now: @escaping @Sendable () -> Date = Date.init) {
        precondition(callTimeout > .zero)
        self.local = local; self.rooms = rooms; self.owners = owners
        self.controlDatabase = controlDatabase; self.authorization = authorization
        self.callTimeout = callTimeout; self.now = now
    }

    public func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID,
                               message: MediaMessageLocation?) async throws -> ResourceTransferPlan {
        try await downloadTarget(actorUserID: actorUserID, deviceID: deviceID, mediaID: mediaID, message: message, range: nil)
    }

    public func downloadTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID,
                               message: MediaMessageLocation?, range: ResourceReadRange?) async throws -> ResourceTransferPlan {
        guard let message else {
            return try await local.downloadTarget(actorUserID: actorUserID, deviceID: deviceID,
                                                  mediaID: mediaID, message: nil, range: range)
        }
        let deadline = ContinuousClock.now + callTimeout
        try Task.checkCancellation()
        let route: RoomShardRoute
        do { route = try await rooms.route(for: message.roomID) }
        catch RoomShardRouteError.roomNotFound { throw MediaStoreError.downloadNotAuthorized }
        guard let owner = owners[route.shardID] else {
            throw MediaEdgeHTTPHandlerError.messageOwnerUnavailable
        }
        let context = try RoomRefMediaContext(actor: actorUserID, device: deviceID,
                                              media: mediaID, message: message, route: route)
        let guardrail = RoomRefMediaGuard(controlDatabase: controlDatabase, rooms: rooms,
                                         authorization: authorization, context: context,
                                         deadline: deadline)
        let snapshot = try await guardrail.capture()
        let instant = now()
        guard let expiry = postgresFutureTimestamp(now: instant,
                    interval: MediaDownloadLimits.standard.grantLifetime) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let target = try await owner.provider.issueDownloadTarget(mediaID: mediaID, expiresAt: expiry, range: range)
        try Task.checkCancellation()
        let completionTime = now()
        guard postgresTimestampCanEncode(completionTime) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        guard range.map({ $0.matches(target) }) ?? (target.mode == .httpGet), target.checksum != nil,
              target.expiresAt > completionTime, target.expiresAt <= expiry
        else { throw MediaEdgeHTTPHandlerError.invalidProviderTarget }
        // 提供方签名可能等待网络或存储。等待结束后，
        // 此前获准的快照不能继续充当有效授权。
        try await guardrail.recheck(snapshot)
        let returnedAt = now()
        guard postgresTimestampCanEncode(returnedAt) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        guard target.expiresAt > returnedAt else { throw MediaStoreError.downloadNotAuthorized }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        return target
    }
    public func favoriteTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, favoriteID: UUID,
                               size: MediaImagePreviewSize?, range: ResourceReadRange?) async throws -> MediaDownloadTargetEnvelope {
        try await local.favoriteTarget(actorUserID: actorUserID, deviceID: deviceID, mediaID: mediaID,
            favoriteID: favoriteID, size: size, range: range)
    }

    public func imagePreviewTarget(actorUserID: UserID, deviceID: DeviceID, mediaID: MediaID, message: MediaMessageLocation, size: MediaImagePreviewSize) async throws -> MediaDownloadTargetEnvelope {
        let deadline = ContinuousClock.now + callTimeout
        let route: RoomShardRoute
        do { route = try await rooms.route(for: message.roomID) }
        catch RoomShardRouteError.roomNotFound { throw MediaStoreError.downloadNotAuthorized }
        guard let owner = owners[route.shardID], let provider = owner.provider as? any MediaImagePreviewProviding
        else { throw MediaStoreError.downloadNotAuthorized }
        let context = try RoomRefMediaContext(actor: actorUserID, device: deviceID, media: mediaID, message: message, route: route)
        let guardrail = RoomRefMediaGuard(controlDatabase: controlDatabase, rooms: rooms, authorization: authorization, context: context, deadline: deadline)
        let snapshot = try await guardrail.capture()
        let target = try await provider.issueImagePreviewTarget(mediaID: mediaID, roomID: message.roomID, size: size,
            expiresAt: now().addingTimeInterval(MediaDownloadLimits.standard.grantLifetime))
        try await guardrail.recheck(snapshot)
        try Task.checkCancellation()
        guard target.plan.expiresAt > now(), ContinuousClock.now < deadline else { throw MediaStoreError.downloadNotAuthorized }
        return target
    }

}

private struct RoomRefMediaContext: Sendable {
    let actor: UUID; let device: UUID; let media: UUID
    let room: UUID; let message: UUID; let route: RoomShardRoute
    let actorID: UserID; let mediaID: MediaID; let roomID: RoomID; let messageID: MessageID

    init(actor: UserID, device: DeviceID, media: MediaID,
         message: MediaMessageLocation, route: RoomShardRoute) throws {
        guard let actorUUID = actor.uuidValue, let deviceUUID = device.uuidValue,
              let mediaUUID = media.uuidValue, let roomUUID = message.roomID.uuidValue,
              let messageUUID = message.messageID.uuidValue else {
            throw MediaStoreError.downloadNotAuthorized
        }
        self.actor = actorUUID; self.device = deviceUUID; self.media = mediaUUID
        self.room = roomUUID; self.message = messageUUID; self.route = route
        self.actorID = actor; self.mediaID = media; self.roomID = message.roomID
        self.messageID = message.messageID
    }
}

private struct RoomRefMediaGuard: Sendable {
    let controlDatabase: any Database
    let rooms: any RoomShardRouting
    let authorization: ActorRoomMediaAuthorizationPort
    let context: RoomRefMediaContext
    let deadline: ContinuousClock.Instant

    func capture() async throws -> ActorMessageMediaVisibilitySnapshotWire {
        try await checkDevice()
        let request = ActorMessageMediaVisibilityWire(roomID: context.roomID,
            messageID: context.messageID, mediaID: context.mediaID, actorUserID: context.actorID)
        guard let snapshot = try await authorization.capture(request, deadline: deadline) else {
            throw MediaStoreError.downloadNotAuthorized
        }
        try await checkRoute()
        try await checkDevice()
        return snapshot
    }

    func recheck(_ snapshot: ActorMessageMediaVisibilitySnapshotWire) async throws {
        try await checkDevice()
        guard try await authorization.recheck(snapshot, actorUserID: context.actorID,
                                              deadline: deadline) else {
            throw MediaStoreError.downloadNotAuthorized
        }
        try await checkRoute()
        try await checkDevice()
    }

    private func checkRoute() async throws {
        try checkBudget()
        let current: RoomShardRoute
        do { current = try await rooms.route(for: context.roomID) }
        catch {
            try checkBudget()
            if let routeError = error as? RoomShardRouteError,
               routeError == .roomNotFound {
                throw MediaStoreError.downloadNotAuthorized
            }
            throw error
        }
        try checkBudget()
        guard current == context.route else { throw MediaStoreError.downloadNotAuthorized }
    }

    private func checkDevice() async throws {
        try checkBudget()
        guard let sql = controlDatabase as? any SQLDatabase else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        let valid: Bool
        do {
            valid = try await sql.raw("""
                SELECT 1 FROM im.auth_devices AS device
                JOIN im.public_user_profiles AS profile ON profile.user_id = device.user_id AND profile.state = 'active'
                WHERE device.user_id = \(bind: context.actor) AND device.device_id = \(bind: context.device)
                  AND device.revoked_at IS NULL AND device.session_expires_at > clock_timestamp()
                  AND NOT EXISTS (SELECT 1 FROM im.account_disables WHERE user_id = device.user_id)
                """).first() != nil
        } catch {
            try checkBudget()
            throw error
        }
        try checkBudget()
        guard valid else { throw MediaStoreError.downloadNotAuthorized }
    }

    private func checkBudget() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
    }
}
