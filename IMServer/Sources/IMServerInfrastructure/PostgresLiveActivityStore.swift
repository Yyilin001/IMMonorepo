import IMServerApplication
import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// 在线状态活动的配置错误分类。
public enum LiveActivityConfigurationError: Error, Equatable, Sendable {
    /// 在线租约时长非法：必须为正，且可被编码为 PostgreSQL 时间。
    case invalidOnlineLease
}

/// 跨网关在线租约可见性查询委托。
///
/// 单网关部署下无需配置（`PostgresLiveActivityStore` 默认直接读取进程内 `InMemoryLivePresenceStore`）；
/// 多网关水平扩展部署下可注入跨实例/分片路由查询实现，在单聊查询与批量在线状态观测时聚合其他网关节点上的活跃租约到期时间。
public protocol CrossGatewayPresenceExpiryQuerying: Sendable {
    func latestVisibleExpiry(for userID: UserID, now: Date) async throws -> Date?
    func latestVisibleExpiries(for userIDs: [UserID], now: Date) async throws -> [UserID: Date]
}

public extension CrossGatewayPresenceExpiryQuerying {
    func latestVisibleExpiries(for userIDs: [UserID], now: Date) async throws -> [UserID: Date] {
        var result: [UserID: Date] = [:]
        result.reserveCapacity(userIDs.count)
        for userID in userIDs {
            if let expiry = try await latestVisibleExpiry(for: userID, now: now) {
                result[userID] = expiry
            }
        }
        return result
    }
}

/// 在线状态授权、隐私偏好持久化与纯内存连接租约的组合实现。
///
/// 持久化的房间成员关系、私聊配对、拉黑关系与活动隐私偏好由 PostgreSQL 承载；
/// 高频连接租约准入、心跳续租与连接移除完全由 64 分片内存 `InMemoryLivePresenceStore` 承载，
/// 心跳续租与连接移除热路径执行 0 次数据库查询。
/// 多网关部署可通过 `crossGatewayPresenceQuery` 注入跨网关在线可见性查询委托。
public struct PostgresLiveActivityStore: LiveActivityStore {
    private let database: any Database
    private let admissionDatabase: any Database
    private let onlineLease: TimeInterval
    public let presenceLeases: InMemoryLivePresenceStore
    private let crossGatewayPresenceQuery: (any CrossGatewayPresenceExpiryQuerying)?

    /// 创建在线状态存储。
    ///
    /// - Parameters:
    ///   - database: 控制面数据库连接。
    ///   - onlineLease: 在线租约时长，必须为正且可编码。
    ///   - presenceLeases: 可注入的内存连接租约存储；默认按 `onlineLease` 新建实例。
    ///   - crossGatewayPresenceQuery: 可选的跨网关在线租约查询委托；单网关部署保持 `nil`。
    /// - Throws: 租约时长非法时抛出 `invalidOnlineLease`。
    public init(
        database: any Database,
        onlineLease: TimeInterval = 90,
        presenceLeases: InMemoryLivePresenceStore? = nil,
        crossGatewayPresenceQuery: (any CrossGatewayPresenceExpiryQuerying)? = nil
    ) throws {
        guard onlineLease > 0, Int64(exactly: (onlineLease * 1_000_000).rounded(.up)) != nil else {
            throw LiveActivityConfigurationError.invalidOnlineLease
        }
        let observed = (database as? EventLoopBalancedDatabase)?.usingObservationSource(.presence) ?? database
        self.database = observed
        self.admissionDatabase = (observed as? EventLoopBalancedDatabase)?.usingObservationSource(.presenceAdmission) ?? observed
        self.onlineLease = onlineLease
        self.presenceLeases = try presenceLeases ?? InMemoryLivePresenceStore(onlineLease: onlineLease)
        self.crossGatewayPresenceQuery = crossGatewayPresenceQuery
    }

    /// 设置用户的实时活动隐私偏好，并即时同步进程内所有内存租约分片缓存。
    func applyAccountLiveActivityPreferences(
        command: SetLiveActivityPreferencesCommand,
        transaction: any Database,
        now: Date
    ) async throws -> LiveActivityPreferences {
        guard let sql = transaction as? any SQLDatabase else { throw LiveActivityStoreError.corruptPersistenceState }
        let actor = try persistenceUUID(command.actorUserID, invalid: LiveActivityStoreError.corruptPersistenceState)
        let operation = try persistenceUUID(command.operationID, invalid: LiveActivityStoreError.corruptPersistenceState)
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: actor.uuidString + ":" + operation.uuidString), 0))").run()
        guard postgresTimestampCanEncode(now) else { throw LiveActivityStoreError.corruptPersistenceState }
        try await sql.raw("""
            INSERT INTO im.user_live_activity_preferences (user_id, allows_online_presence, allows_typing_indicators, updated_at)
            VALUES (\(bind: actor), \(bind: command.allowsOnlinePresence), \(bind: command.allowsTypingIndicators), \(bind: now))
            ON CONFLICT (user_id) DO UPDATE
            SET allows_online_presence = EXCLUDED.allows_online_presence,
                allows_typing_indicators = EXCLUDED.allows_typing_indicators,
                updated_at = EXCLUDED.updated_at
            """).run()
        InMemoryLivePresenceStore.broadcastOnlinePresencePreference(
            for: command.actorUserID,
            allowsOnlinePresence: command.allowsOnlinePresence
        )
        return .init(
            allowsOnlinePresence: command.allowsOnlinePresence,
            allowsTypingIndicators: command.allowsTypingIndicators,
            updatedAt: now
        )
    }

    /// 读取用户的实时活动隐私偏好。
    public func preferences(userID: UserID, now: Date) async throws -> LiveActivityPreferences {
        guard let sql = database as? any SQLDatabase else { throw LiveActivityStoreError.corruptPersistenceState }
        let user = try persistenceUUID(userID, invalid: LiveActivityStoreError.corruptPersistenceState)
        let preference = try await sql.raw("""
            SELECT allows_online_presence, allows_typing_indicators, updated_at
            FROM im.user_live_activity_preferences
            WHERE user_id = \(bind: user)
            """).first(decoding: LiveActivityPreferenceRow.self)
        if let preference {
            let validated = try preference.validatedPreferences()
            presenceLeases.setOnlinePresencePreference(for: userID, allowsOnlinePresence: validated.allowsOnlinePresence)
            return validated
        }
        guard postgresTimestampCanEncode(now) else { throw LiveActivityStoreError.corruptPersistenceState }
        presenceLeases.setOnlinePresencePreference(for: userID, allowsOnlinePresence: true)
        return .init(allowsOnlinePresence: true, allowsTypingIndicators: true, updatedAt: now)
    }

    /// 读取单聊房间中对方的在线状态。
    public func presence(roomID: RoomID, viewerUserID: UserID, now: Date) async throws -> PresenceState {
        guard postgresTimestampCanEncode(now) else { throw LiveActivityStoreError.corruptPersistenceState }
        let (peerUserID, preference): (UserID, Bool) = try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw LiveActivityStoreError.corruptPersistenceState }
            let room = try persistenceUUID(roomID, invalid: LiveActivityStoreError.corruptPersistenceState)
            let viewer = try persistenceUUID(viewerUserID, invalid: LiveActivityStoreError.corruptPersistenceState)
            guard let peer = try await sql.raw("""
                SELECT CASE WHEN lower_user_id = \(bind: viewer) THEN higher_user_id ELSE lower_user_id END AS user_id
                FROM im.direct_room_pairs
                WHERE room_id = \(bind: room) AND (lower_user_id = \(bind: viewer) OR higher_user_id = \(bind: viewer))
                """).first(decoding: LiveActivityUserRow.self)
            else { throw LiveActivityStoreError.notDirectRoom }
            guard try await activeMember(room: room, user: viewer, sql: sql) else { throw LiveActivityStoreError.actorNotMember }
            guard !(try await usersAreBlocked(viewer, peer.userID, sql: sql)) else { throw LiveActivityStoreError.interactionBlocked }
            let preference = try await sql.raw("""
                SELECT allows_online_presence
                FROM im.user_live_activity_preferences
                WHERE user_id = \(bind: peer.userID)
                """).first(decoding: LiveActivityOnlinePreferenceRow.self)?.allowsOnlinePresence ?? true
            return (try UserID(peer.userID.uuidString), preference)
        }
        presenceLeases.setOnlinePresencePreference(for: peerUserID, allowsOnlinePresence: preference)
        var expiry = presenceLeases.latestVisibleExpiry(for: peerUserID, now: now)
        if preference,
           let crossGatewayPresenceQuery,
           let remoteExpiry = try await crossGatewayPresenceQuery.latestVisibleExpiry(for: peerUserID, now: now),
           remoteExpiry > now
        {
            expiry = expiry.map { max($0, remoteExpiry) } ?? remoteExpiry
        }
        let responseExpiry = preference ? (expiry ?? now) : now
        guard postgresTimestampCanEncode(responseExpiry) else { throw LiveActivityStoreError.corruptPersistenceState }
        return .init(
            roomID: roomID,
            targetUserID: peerUserID,
            isOnline: preference && expiry != nil,
            expiresAt: responseExpiry
        )
    }

    /// 单一 SQL 快照授权完整观察键，并在内存中合并各目标用户的活跃连接租约。
    public func presenceBatch(_ requests: [PresenceObservationRequest], now: Date) async throws
        -> [PresenceObservationRequest: PresenceObservationOutcome]
    {
        guard requests.count <= 128 else { throw LiveActivityStoreError.corruptPersistenceState }
        let unique = Array(Set(requests))
        guard unique.count <= 128, postgresTimestampCanEncode(now) else { throw LiveActivityStoreError.corruptPersistenceState }
        guard !unique.isEmpty else { return [:] }
        struct Input: Encodable { let ordinal: Int; let room: UUID; let viewer: UUID; let target: UUID }
        let inputs = try unique.enumerated().map { index, request in
            Input(
                ordinal: index,
                room: try persistenceUUID(request.roomID, invalid: LiveActivityStoreError.corruptPersistenceState),
                viewer: try persistenceUUID(request.viewerUserID, invalid: LiveActivityStoreError.corruptPersistenceState),
                target: try persistenceUUID(request.targetUserID, invalid: LiveActivityStoreError.corruptPersistenceState)
            )
        }
        let json = String(decoding: try ServerJSON.encode(inputs), as: UTF8.self)
        guard let sql = database as? any SQLDatabase else { throw LiveActivityStoreError.corruptPersistenceState }
        let rows = try await sql.raw("""
            WITH requested AS MATERIALIZED (
                SELECT * FROM jsonb_to_recordset(\(bind: json)::jsonb)
                    AS i(ordinal integer, room uuid, viewer uuid, target uuid)
            ), observations AS (
                SELECT i.*, r.room_id IS NOT NULL AS room_exists,
                    CASE WHEN p.lower_user_id = i.viewer THEN p.higher_user_id
                         WHEN p.higher_user_id = i.viewer THEN p.lower_user_id END AS peer,
                    EXISTS (SELECT 1 FROM im.room_memberships m WHERE m.room_id=i.room
                        AND m.user_id=i.viewer AND m.joined_revision <= r.membership_revision
                        AND (m.left_revision IS NULL OR m.left_revision > r.membership_revision)) AS member,
                    EXISTS (SELECT 1 FROM im.user_blocks b WHERE
                        (b.blocker_user_id=i.viewer AND b.blocked_user_id=i.target) OR
                        (b.blocker_user_id=i.target AND b.blocked_user_id=i.viewer)) AS blocked,
                    COALESCE(pref.allows_online_presence, true) AS allowed
                FROM requested i LEFT JOIN im.rooms r ON r.room_id=i.room
                LEFT JOIN im.direct_room_pairs p ON p.room_id=i.room
                LEFT JOIN im.user_live_activity_preferences pref ON pref.user_id=i.target
            )
            SELECT ordinal,
                CASE WHEN peer IS NULL THEN 'notDirectRoom'
                     WHEN NOT room_exists THEN 'roomNotFound'
                     WHEN NOT member OR peer <> target THEN 'actorNotMember'
                     WHEN blocked THEN 'interactionBlocked' END AS denial,
                allowed
            FROM observations ORDER BY ordinal
            """).all(decoding: LiveActivityPresenceBatchAuthorizationRow.self)
        guard rows.count == unique.count else { throw LiveActivityStoreError.corruptPersistenceState }
        var remoteExpiries: [UserID: Date] = [:]
        if let crossGatewayPresenceQuery {
            var allowedTargets: [UserID] = []
            var seenTargets: Set<UserID> = []
            for row in rows where row.denial == nil && row.allowed && unique.indices.contains(row.ordinal) {
                let target = unique[row.ordinal].targetUserID
                if seenTargets.insert(target).inserted {
                    allowedTargets.append(target)
                }
            }
            if !allowedTargets.isEmpty {
                remoteExpiries = try await crossGatewayPresenceQuery.latestVisibleExpiries(
                    for: allowedTargets,
                    now: now
                )
            }
        }
        var result: [PresenceObservationRequest: PresenceObservationOutcome] = [:]
        for row in rows {
            guard unique.indices.contains(row.ordinal), result[unique[row.ordinal]] == nil else {
                throw LiveActivityStoreError.corruptPersistenceState
            }
            let request = unique[row.ordinal]
            if let denial = row.denial {
                let value: PresenceObservationDenial
                switch denial {
                case "roomNotFound": value = .roomNotFound
                case "notDirectRoom": value = .notDirectRoom
                case "actorNotMember": value = .actorNotMember
                case "interactionBlocked": value = .interactionBlocked
                default: throw LiveActivityStoreError.corruptPersistenceState
                }
                result[request] = .denied(value)
            } else {
                presenceLeases.setOnlinePresencePreference(for: request.targetUserID, allowsOnlinePresence: row.allowed)
                var expiry = presenceLeases.latestVisibleExpiry(for: request.targetUserID, now: now)
                if row.allowed,
                   let remoteExpiry = remoteExpiries[request.targetUserID],
                   remoteExpiry > now
                {
                    expiry = expiry.map { max($0, remoteExpiry) } ?? remoteExpiry
                }
                let responseExpiry = row.allowed ? (expiry ?? now) : now
                guard postgresTimestampCanEncode(responseExpiry) else {
                    throw LiveActivityStoreError.corruptPersistenceState
                }
                result[request] = .observed(
                    .init(
                        roomID: request.roomID,
                        targetUserID: request.targetUserID,
                        isOnline: row.allowed && expiry != nil,
                        expiresAt: responseExpiry
                    )
                )
            }
        }
        return result
    }

    /// 校验发起者可以在该房间内发送输入状态。
    public func authorizeTyping(roomID: RoomID, actorUserID: UserID, now _: Date) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw LiveActivityStoreError.corruptPersistenceState }
            let room = try persistenceUUID(roomID, invalid: LiveActivityStoreError.corruptPersistenceState)
            let actor = try persistenceUUID(actorUserID, invalid: LiveActivityStoreError.corruptPersistenceState)
            guard try await activeMember(room: room, user: actor, sql: sql) else { throw LiveActivityStoreError.actorNotMember }
            if let peer = try await directPeer(room: room, user: actor, sql: sql) {
                guard !(try await usersAreBlocked(actor, peer, sql: sql)) else { throw LiveActivityStoreError.interactionBlocked }
            }
            let allowed = try await sql.raw("""
                SELECT allows_typing_indicators
                FROM im.user_live_activity_preferences
                WHERE user_id = \(bind: actor)
                """).first(decoding: LiveActivityTypingPreferenceRow.self)?.allowsTypingIndicators ?? true
            guard allowed else { throw LiveActivityStoreError.typingNotAllowed }
        }
    }

    /// 校验观察者可以订阅某成员的在线活动。
    public func authorizeObservation(roomID: RoomID, viewerUserID: UserID, subjectUserID: UserID, now _: Date) async throws {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw LiveActivityStoreError.corruptPersistenceState }
            let room = try persistenceUUID(roomID, invalid: LiveActivityStoreError.corruptPersistenceState)
            let viewer = try persistenceUUID(viewerUserID, invalid: LiveActivityStoreError.corruptPersistenceState)
            let subject = try persistenceUUID(subjectUserID, invalid: LiveActivityStoreError.corruptPersistenceState)
            guard try await activeMember(room: room, user: viewer, sql: sql) else { throw LiveActivityStoreError.actorNotMember }
            guard let peer = try await directPeer(room: room, user: viewer, sql: sql) else { return }
            guard peer == subject else { throw LiveActivityStoreError.actorNotMember }
            guard !(try await usersAreBlocked(viewer, subject, sql: sql)) else { throw LiveActivityStoreError.interactionBlocked }
        }
    }

    /// 判断用户是否允许展示在线状态。
    public func allowsOnlinePresence(userID: UserID) async throws -> Bool {
        guard let sql = database as? any SQLDatabase else { throw LiveActivityStoreError.corruptPersistenceState }
        let user = try persistenceUUID(userID, invalid: LiveActivityStoreError.corruptPersistenceState)
        let allowed = try await sql.raw("""
            SELECT allows_online_presence
            FROM im.user_live_activity_preferences
            WHERE user_id = \(bind: user)
            """).first(decoding: LiveActivityOnlinePreferenceRow.self)?.allowsOnlinePresence ?? true
        presenceLeases.setOnlinePresencePreference(for: userID, allowsOnlinePresence: allowed)
        return allowed
    }

    // MARK: - 内存连接租约代理（准入时按需预热一次偏好，心跳与移除零数据库查询）

    public func admitConnection(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        publicationSuppressed: Bool,
        policy: AuthenticatedConnectionAdmissionPolicy,
        now: Date
    ) async throws -> AuthenticatedConnectionLeaseOutcome {
        try await admitConnectionRefresh(
            identity: identity,
            connectionID: connectionID,
            publicationSuppressed: publicationSuppressed,
            policy: policy,
            now: now
        ).outcome
    }

    public func admitConnectionRefresh(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        publicationSuppressed: Bool,
        policy: AuthenticatedConnectionAdmissionPolicy,
        now: Date
    ) async throws -> LivePresenceLeaseRefresh {
        _ = try presenceLeases.validatedLeaseExpiry(now: now)
        let userUUID = try persistenceUUID(identity.userID, invalid: LiveActivityStoreError.corruptPersistenceState)
        _ = try persistenceUUID(identity.deviceID, invalid: LiveActivityStoreError.corruptPersistenceState)
        if presenceLeases.cachedOnlinePresencePreference(for: identity.userID) == nil {
            let allowed = try await loadOnlinePresencePreference(userUUID: userUUID)
            presenceLeases.setOnlinePresencePreference(for: identity.userID, allowsOnlinePresence: allowed)
        }
        return try await presenceLeases.admitConnectionRefresh(
            identity: identity,
            connectionID: connectionID,
            publicationSuppressed: publicationSuppressed,
            policy: policy,
            now: now
        )
    }

    public func renewConnection(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        now: Date
    ) async throws -> AuthenticatedConnectionLeaseOutcome {
        try await presenceLeases.renewConnection(identity: identity, connectionID: connectionID, now: now)
    }

    public func renewConnections(
        _ requests: [LivePresenceLeaseRenewalRequest]
    ) async throws -> [UUID: LivePresenceLeaseRefresh] {
        try await presenceLeases.renewConnections(requests)
    }

    public func setPresencePublication(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        suppressed: Bool,
        now: Date
    ) async throws -> PresencePublicationLeaseObservation {
        guard postgresTimestampCanEncode(now) else { throw LiveActivityStoreError.corruptPersistenceState }
        let userUUID = try persistenceUUID(identity.userID, invalid: LiveActivityStoreError.corruptPersistenceState)
        _ = try persistenceUUID(identity.deviceID, invalid: LiveActivityStoreError.corruptPersistenceState)
        if presenceLeases.cachedOnlinePresencePreference(for: identity.userID) == nil {
            let allowed = try await loadOnlinePresencePreference(userUUID: userUUID)
            presenceLeases.setOnlinePresencePreference(for: identity.userID, allowsOnlinePresence: allowed)
        }
        return try await presenceLeases.setPresencePublication(
            identity: identity,
            connectionID: connectionID,
            suppressed: suppressed,
            now: now
        )
    }

    public func removePresence(
        identity: AuthenticatedConnection,
        connectionID: UUID,
        now: Date
    ) async throws -> Bool {
        try await presenceLeases.removePresence(identity: identity, connectionID: connectionID, now: now)
    }

    public func removePresenceBatch(
        _ requests: [LivePresenceLeaseRemovalRequest],
        now: Date
    ) async throws -> [UUID: Bool] {
        try await presenceLeases.removePresenceBatch(requests, now: now)
    }

    /// 查询其他网关节点是否仍持有该用户的未过期可见在线租约。
    /// 单网关部署未配置 `crossGatewayPresenceQuery` 时直接返回 `false`。
    public func hasRemoteVisiblePresence(for userID: UserID, now: Date) async throws -> Bool {
        guard let crossGatewayPresenceQuery else { return false }
        guard let expiry = try await crossGatewayPresenceQuery.latestVisibleExpiry(for: userID, now: now) else {
            return false
        }
        return expiry > now
    }

    // MARK: - 内部 SQL 辅助

    private func loadOnlinePresencePreference(userUUID: UUID) async throws -> Bool {
        try await admissionDatabase.withConnection { connection in
            connection.eventLoop.makeFutureWithTask {
                guard let sql = connection as? any SQLDatabase else {
                    throw LiveActivityStoreError.corruptPersistenceState
                }
                return try await sql.raw("""
                    SELECT allows_online_presence
                    FROM im.user_live_activity_preferences
                    WHERE user_id = \(bind: userUUID)
                    """).first(decoding: LiveActivityOnlinePreferenceRow.self)?.allowsOnlinePresence ?? true
            }
        }.get()
    }

    private func activeMember(room: UUID, user: UUID, sql: any SQLDatabase) async throws -> Bool {
        guard let row = try await sql.raw("""
            SELECT room.membership_revision FROM im.rooms AS room WHERE room.room_id = \(bind: room)
            """).first(decoding: LiveActivityMembershipRevisionRow.self)
        else { throw LiveActivityStoreError.roomNotFound }
        return try await sql.raw("""
            SELECT 1 AS exists FROM im.room_memberships
            WHERE room_id = \(bind: room) AND user_id = \(bind: user)
              AND joined_revision <= \(bind: row.membershipRevision)
              AND (left_revision IS NULL OR left_revision > \(bind: row.membershipRevision))
            """).first(decoding: LiveActivityExistsRow.self) != nil
    }

    private func directPeer(room: UUID, user: UUID, sql: any SQLDatabase) async throws -> UUID? {
        try await sql.raw("""
            SELECT CASE WHEN lower_user_id = \(bind: user) THEN higher_user_id ELSE lower_user_id END AS user_id
            FROM im.direct_room_pairs
            WHERE room_id = \(bind: room) AND (lower_user_id = \(bind: user) OR higher_user_id = \(bind: user))
            """).first(decoding: LiveActivityUserRow.self)?.userID
    }

    private func usersAreBlocked(_ lhs: UUID, _ rhs: UUID, sql: any SQLDatabase) async throws -> Bool {
        try await sql.raw("""
            SELECT EXISTS (
                SELECT 1 FROM im.user_blocks
                WHERE (blocker_user_id = \(bind: lhs) AND blocked_user_id = \(bind: rhs))
                   OR (blocker_user_id = \(bind: rhs) AND blocked_user_id = \(bind: lhs))
            ) AS exists
            """).first(decoding: LiveActivityBooleanRow.self)?.exists ?? true
    }
}

private struct LiveActivityPreferenceRow: Decodable {
    let allowsOnlinePresence: Bool
    let allowsTypingIndicators: Bool
    let updatedAt: Date
    enum CodingKeys: String, CodingKey {
        case allowsOnlinePresence = "allows_online_presence"
        case allowsTypingIndicators = "allows_typing_indicators"
        case updatedAt = "updated_at"
    }
    func validatedPreferences() throws -> LiveActivityPreferences {
        guard postgresTimestampCanEncode(updatedAt) else {
            throw LiveActivityStoreError.corruptPersistenceState
        }
        return .init(
            allowsOnlinePresence: allowsOnlinePresence,
            allowsTypingIndicators: allowsTypingIndicators,
            updatedAt: updatedAt
        )
    }
}

private struct LiveActivityOnlinePreferenceRow: Decodable {
    let allowsOnlinePresence: Bool
    enum CodingKeys: String, CodingKey { case allowsOnlinePresence = "allows_online_presence" }
}

private struct LiveActivityTypingPreferenceRow: Decodable {
    let allowsTypingIndicators: Bool
    enum CodingKeys: String, CodingKey { case allowsTypingIndicators = "allows_typing_indicators" }
}

private struct LiveActivityUserRow: Decodable {
    let userID: UUID
    enum CodingKeys: String, CodingKey { case userID = "user_id" }
}

private struct LiveActivityMembershipRevisionRow: Decodable {
    let membershipRevision: Int64
    enum CodingKeys: String, CodingKey { case membershipRevision = "membership_revision" }
}

private struct LiveActivityExistsRow: Decodable { let exists: Int }
private struct LiveActivityBooleanRow: Decodable { let exists: Bool }

private struct LiveActivityPresenceBatchAuthorizationRow: Decodable {
    let ordinal: Int
    let denial: String?
    let allowed: Bool
}
