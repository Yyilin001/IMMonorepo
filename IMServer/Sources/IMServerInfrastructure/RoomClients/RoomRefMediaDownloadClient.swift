import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMActorContracts
import IMCore
import SQLKit

/// 消息下载通过新的房间轮次检查可见性。所有者数据库只存储
/// 限定范围的提供方授权，不用于查询房间事实。
public struct RoomRefMediaDownloadClient: MediaDownloadTargetResolving {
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
        guard let message else {
            return try await local.downloadTarget(actorUserID: actorUserID, deviceID: deviceID,
                                                  mediaID: mediaID)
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
        let store = RoomRefMediaSessions(owner: owner.database, context: context,
                                         guardrail: guardrail, snapshot: snapshot)
        let grant = try await store.issue(now: instant, expiresAt: expiry)
        let sessions = try MediaProviderSessionService(store: store, provider: owner.provider, now: now)
        let target = try await sessions.exchangeDownload(actorUserID: actorUserID,
            deviceID: deviceID, downloadSessionID: grant.downloadSessionID)
        // 提供方签名可能等待网络或存储。等待结束后，
        // 此前获准的快照不能继续充当有效授权。
        try await guardrail.recheck(snapshot)
        let returnedAt = now()
        guard postgresTimestampCanEncode(returnedAt) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        guard target.expiresAt > returnedAt else { throw MediaProviderSessionError.expiredSession }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw RoomCallFailure.notAccepted(.deadlineExceeded)
        }
        return target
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

/// 只有限定范围的授权生命周期会访问所有者 SQL。
/// RoomRef 与控制侧检查在每次所有者事务前结束，
/// 因此没有 SQL 锁跨越房间轮次。
private struct RoomRefMediaSessions: MediaDownloadSessionStore {
    let owner: any Database
    let context: RoomRefMediaContext
    let guardrail: RoomRefMediaGuard
    let snapshot: ActorMessageMediaVisibilitySnapshotWire

    func issue(now: Date, expiresAt: Date) async throws -> MediaDownloadGrant {
        guard postgresTimestampPrecedes(now, expiresAt) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        try await guardrail.recheck(snapshot)
        guard let sql = owner as? any SQLDatabase else { throw RoomWriteStoreError.corruptPersistenceState }
        let id = UUID()
        try await sql.raw("""
            INSERT INTO im.media_download_grants
                (download_session_id, media_id, user_id, device_id, expires_at, created_at,
                 message_room_id, message_id, owner_shard_id, owner_epoch)
            VALUES (\(bind: id), \(bind: context.media), \(bind: context.actor), \(bind: context.device),
                    \(bind: expiresAt), \(bind: now), \(bind: context.room), \(bind: context.message),
                    \(bind: context.route.shardID), \(bind: context.route.epoch))
            """).run()
        return .init(mediaID: context.mediaID, downloadSessionID: .init(uuid: id), expiresAt: expiresAt)
    }

    func claimDownload(requesterUserID: UserID, deviceID: DeviceID,
                       downloadSessionID: MediaDownloadSessionID, now: Date,
                       leaseDuration: TimeInterval) async throws -> ClaimedMediaDownload {
        guard requesterUserID.uuidValue == context.actor, deviceID.uuidValue == context.device,
              let session = downloadSessionID.uuidValue, leaseDuration.isFinite,
              leaseDuration > 0 else { throw MediaDownloadSessionStoreError.sessionUnavailable }
        guard let leaseExpiresAt = postgresFutureTimestamp(now: now, interval: leaseDuration) else {
            throw RoomWriteStoreError.corruptPersistenceState
        }
        try await guardrail.recheck(snapshot)
        guard let sql = owner as? any SQLDatabase else { throw RoomWriteStoreError.corruptPersistenceState }
        let token = UUID()
        guard let row = try await sql.raw("""
            UPDATE im.media_download_grants SET state = 'claimed', claim_token = \(bind: token),
                lease_expires_at = \(bind: leaseExpiresAt), retry_count = retry_count + 1
            WHERE download_session_id = \(bind: session) AND media_id = \(bind: context.media)
              AND user_id = \(bind: context.actor) AND device_id = \(bind: context.device)
              AND message_room_id = \(bind: context.room) AND message_id = \(bind: context.message)
              AND owner_shard_id = \(bind: context.route.shardID) AND owner_epoch = \(bind: context.route.epoch)
              AND expires_at > \(bind: now) AND retry_count < 9223372036854775807
              AND (state = 'pending' OR (state = 'claimed' AND lease_expires_at <= \(bind: now)))
            RETURNING expires_at
            """).first(decoding: RoomRefGrantExpiry.self) else {
            throw MediaDownloadSessionStoreError.sessionUnavailable
        }
        return .init(mediaID: context.mediaID, downloadSessionID: downloadSessionID,
                     expiresAt: row.expiresAt, claimToken: token)
    }

    func completeDownload(_ claim: ClaimedMediaDownload, now: Date) async throws {
        guard claim.mediaID.uuidValue == context.media, let session = claim.downloadSessionID.uuidValue else {
            throw MediaDownloadSessionStoreError.sessionUnavailable
        }
        guard postgresTimestampCanEncode(now) else { throw RoomWriteStoreError.corruptPersistenceState }
        try await guardrail.recheck(snapshot)
        guard let sql = owner as? any SQLDatabase else { throw RoomWriteStoreError.corruptPersistenceState }
        guard try await sql.raw("""
            UPDATE im.media_download_grants SET state = 'consumed', redeemed_at = \(bind: now),
                claim_token = NULL, lease_expires_at = NULL
            WHERE download_session_id = \(bind: session) AND claim_token = \(bind: claim.claimToken)
              AND media_id = \(bind: context.media) AND user_id = \(bind: context.actor)
              AND device_id = \(bind: context.device) AND message_room_id = \(bind: context.room)
              AND message_id = \(bind: context.message) AND owner_shard_id = \(bind: context.route.shardID)
              AND owner_epoch = \(bind: context.route.epoch) AND state = 'claimed'
              AND lease_expires_at > \(bind: now) AND expires_at > \(bind: now)
            RETURNING download_session_id
            """).first() != nil else { throw MediaDownloadSessionStoreError.sessionUnavailable }
    }

    func releaseDownload(_ claim: ClaimedMediaDownload) async throws {
        guard claim.mediaID.uuidValue == context.media, let session = claim.downloadSessionID.uuidValue,
              let sql = owner as? any SQLDatabase else {
            throw MediaDownloadSessionStoreError.sessionUnavailable
        }
        try await sql.raw("""
            UPDATE im.media_download_grants SET state = 'pending', claim_token = NULL,
                lease_expires_at = NULL
            WHERE download_session_id = \(bind: session) AND state = 'claimed'
              AND claim_token = \(bind: claim.claimToken)
            """).run()
    }
}

private struct RoomRefGrantExpiry: Decodable {
    let expiresAt: Date
    enum CodingKeys: String, CodingKey { case expiresAt = "expires_at" }
}
