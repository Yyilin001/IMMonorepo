import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
import SwiftProtobuf

extension GRDBLocalSyncStore {
    static func prepareProfileSecurityFloorShadow(db: Database) throws {
        let floor = snapshotShadowTable(for: "profile_invalidations")
        // Security floors outlive an individual cache and snapshot bank. Do
        // this data-proportional merge before ACK, never during the bank swap.
        try db.execute(sql: """
            INSERT INTO \(floor) SELECT * FROM profile_invalidations WHERE true
            ON CONFLICT(user_id) DO UPDATE SET
                minimum_revision=excluded.minimum_revision, profile_state=excluded.profile_state, updated_at=excluded.updated_at
            WHERE excluded.minimum_revision > \(floor).minimum_revision
            """)
        for (table, userColumn, predicate) in [
            ("direct_room_profile_projections", "target_user_id", "1"),
            ("profile_views", "user_id", "state = 'active'")
        ] {
            try db.execute(sql: """
                DELETE FROM \(snapshotShadowTable(for: table)) AS profile WHERE \(predicate)
                AND EXISTS (SELECT 1 FROM \(floor) WHERE user_id = profile.\(userColumn) AND minimum_revision >= profile.revision)
                """)
        }
    }

    static func prepareDeviceOwnedIdentityShadow(db: Database) throws {
        let identities = snapshotShadowTable(for: "direct_room_identities")
        let invalidations = snapshotShadowTable(for: "profile_invalidations")
        try db.execute(sql: """
            INSERT INTO \(identities)
            SELECT identity.*
            FROM direct_room_identities AS identity
            WHERE NOT EXISTS (
                SELECT 1 FROM \(invalidations) AS invalidation
                WHERE invalidation.user_id = identity.target_user_id
                  AND NOT EXISTS (
                      SELECT 1 FROM \(snapshotShadowTable(for: "profile_views")) AS profile
                      WHERE profile.user_id = identity.target_user_id AND profile.revision > invalidation.minimum_revision
                  )
                  AND NOT EXISTS (
                      SELECT 1 FROM local_profile_display AS display
                      WHERE display.user_id = identity.target_user_id AND display.profile_revision > invalidation.minimum_revision
                  )
            )
            """)
    }

    static func prepareContactSearchShadow(db: Database) throws {
        let search = snapshotShadowTable(for: "contact_profile_search")
        let profiles = snapshotShadowTable(for: "profile_views")
        try db.execute(sql: """
            INSERT INTO \(search)
                (rowid, display_unigrams, display_bigrams, handle_unigrams, handle_bigrams)
            SELECT rowid,
                   contact_search_unigrams(display_name),
                   contact_search_bigrams(display_name),
                   contact_search_unigrams(public_handle),
                   contact_search_bigrams(public_handle)
            FROM \(profiles)
            WHERE public_handle IS NOT NULL
            """)
    }

    /// 批量读取全部关系，供测试与诊断使用。
    ///
    /// 联系人界面通过 contactDirectory 在同一事务读取有效关系和可展示资料。
    ///
    /// - Returns: 关系投影列表。
    /// - Throws: 数据库读取失败时抛出。
    func relationships() throws -> [ClientRelationshipProjection] {
        try databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT target_user_id, state, requested_by_user_id, updated_at FROM relationship_projections ORDER BY target_user_id").map(Self.decodeRelationshipProjection)
        }
    }

    /// 在同一份本地快照中读取完整目录。失效资料保留关系，但不返回身份。
    public func contactDirectory() throws -> [(relationship: ClientRelationshipProjection, identity: PublicIdentity?)] {
        try databasePool.read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT r.target_user_id, r.state AS relationship_state, r.requested_by_user_id, r.updated_at,
                       p.user_id, p.public_handle, p.display_name, p.account_kind, p.avatar_media_id,
                       p.state, p.revision, p.visibility_revision
                FROM relationship_projections r
                LEFT JOIN profile_invalidations i ON i.user_id = r.target_user_id
                LEFT JOIN profile_views p ON p.user_id = r.target_user_id
                    AND (i.minimum_revision IS NULL OR p.revision > i.minimum_revision)
                WHERE r.state IN (?, ?)
                ORDER BY r.updated_at DESC, r.target_user_id ASC
                """, arguments: [RelationshipState.accepted.rawValue, RelationshipState.pending.rawValue])
            var result: [(ClientRelationshipProjection, PublicIdentity?)] = []
            while let row = try rows.next() {
                try Task.checkCancellation()
                let relationship = try Self.decodeRelationshipProjection(row, stateColumn: "relationship_state")
                let identity = (row["user_id"] as String?) == nil ? nil : try Self.decodeProfileView(row).publicIdentity
                result.append((relationship, identity))
            }
            return result
        }
    }

    public func relationshipPage(
        scope: ClientRelationshipPageScope,
        matching query: String? = nil,
        before cursor: ClientRelationshipCursor? = nil,
        limit: Int = 50,
        includeTotalCount: Bool = false
    ) throws -> ClientRelationshipPage {
        guard (1 ... 100).contains(limit) else { throw ClientProjectionError.invalidMessagePayload }
        let selection = try Self.relationshipListSelection(scope: scope, matching: query)
        var clauses = selection.clauses
        var arguments = selection.arguments
        let countClauses = includeTotalCount ? clauses : []
        let countArguments = includeTotalCount ? arguments : []
        if let cursor {
            clauses.append("(relationship.updated_at < ? OR (relationship.updated_at = ? AND relationship.target_user_id > ?))")
            arguments += [cursor.updatedAt.timeIntervalSince1970, cursor.updatedAt.timeIntervalSince1970, cursor.targetUserID.rawValue]
        }
        let whereClause = clauses.joined(separator: " AND ")
        let searchJoin = selection.searchJoin
        return try databasePool.read { db in
            var pageArguments = arguments
            pageArguments += [limit + 1]
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT relationship.target_user_id, relationship.state,
                       relationship.requested_by_user_id, relationship.updated_at
                FROM relationship_projections AS relationship
                \(searchJoin)
                WHERE \(whereClause)
                ORDER BY relationship.updated_at DESC, relationship.target_user_id ASC
                LIMIT ?
                """,
                arguments: pageArguments
            )
            let pageRows = Array(rows.prefix(limit))
            let relationships = try pageRows.map(Self.decodeRelationshipProjection)
            let nextCursor: ClientRelationshipCursor? = rows.count > limit ? try pageRows.last.map { row in
                try .init(
                    updatedAt: Date(timeIntervalSince1970: row["updated_at"] as Double),
                    targetUserID: .init(row["target_user_id"] as String)
                )
            } : nil

            // Exact counts are opt-in because an index COUNT is still linear work.
            let totalCount: Int? = if includeTotalCount {
                try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(*)
                    FROM relationship_projections AS relationship
                    \(searchJoin)
                    WHERE \(countClauses.joined(separator: " AND "))
                    """,
                    arguments: countArguments
                ) ?? 0
            } else {
                nil
            }
            return .init(relationships: relationships, nextCursor: nextCursor, totalCount: totalCount)
        }
    }

    public func blocks() throws -> [ClientUserBlockProjection] {
        try databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT target_user_id, target_handle, is_blocked, updated_at FROM user_block_projections WHERE is_blocked = 1 ORDER BY target_user_id").map(Self.decodeBlockProjection)
        }
    }

    /// 缓存当前用户打开私聊前显式解析出的身份。
    ///
    /// 它在同步重置后保留原房间与目标身份的关联；读取时权威
    /// direct_room_profile 投影优先。缓存和永久创建回执均不授予当前
    /// 房间访问权限，也不能替代资料展示所需的当前授权。
    ///
    /// - Parameters:
    ///   - roomID: 目标房间。
    ///   - publicIdentity: 已解析的公开身份。
    ///   - updatedAt: 缓存时刻，默认当前时间。
    /// - Throws: 数据库写入失败时抛出。
    public func cacheDirectRoomIdentity(roomID: RoomID, publicIdentity: PublicIdentity, roomCreatedAt: Date, updatedAt: Date = Date()) throws {
        guard roomCreatedAt.timeIntervalSince1970.isFinite, roomCreatedAt.timeIntervalSince1970 >= 0,
              updatedAt.timeIntervalSince1970.isFinite else { throw ClientProjectionError.invalidMessagePayload }
        try databasePool.write { db in
            try Self.cacheDirectRoomIdentity(roomID:roomID,publicIdentity:publicIdentity,roomCreatedAt:roomCreatedAt,updatedAt:updatedAt,db:db)
        }
    }

    static func cacheDirectRoomIdentity(roomID:RoomID,publicIdentity:PublicIdentity,roomCreatedAt:Date,updatedAt:Date,db:Database) throws {
        try Self.requireProjectionWritesUnfenced(db: db)
        if let existing = try Row.fetchOne(db, sql: "SELECT target_user_id, room_created_at FROM direct_room_identities WHERE room_id = ?", arguments: [roomID.rawValue]) {
            let targetUserID: String = existing["target_user_id"]
            guard targetUserID == publicIdentity.userID.rawValue,
                  (existing["room_created_at"] as Double) == roomCreatedAt.timeIntervalSince1970 else { throw ClientProjectionError.invalidMessagePayload }
        }
        if let created = try Double.fetchOne(db, sql: "SELECT room_created_at FROM direct_room_profile_projections WHERE room_id = ?", arguments: [roomID.rawValue]),
           created != roomCreatedAt.timeIntervalSince1970 { throw ClientProjectionError.invalidMessagePayload }
        try db.execute(
            sql: """
            INSERT INTO direct_room_identities
                (room_id, target_user_id, public_handle, display_name, account_kind, updated_at, room_created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(room_id) DO UPDATE SET
                public_handle = excluded.public_handle,
                display_name = excluded.display_name,
                account_kind = excluded.account_kind,
                updated_at = excluded.updated_at
            """,
            arguments: [
                roomID.rawValue,
                publicIdentity.userID.rawValue,
                publicIdentity.handle.rawValue,
                publicIdentity.displayName,
                publicIdentity.accountKind.rawValue,
                updatedAt.timeIntervalSince1970,
                roomCreatedAt.timeIntervalSince1970
            ]
        )
        // This records the original creation result only. Room event authorization
        // is owned by current sync/query projections, never by a permanent receipt.
    }

    func directRoomIdentities() throws -> [ClientDirectRoomIdentity] {
        try databasePool.read { db in
            let cached = try Row.fetchAll(
                db,
                sql: "SELECT room_id, target_user_id, public_handle, display_name, account_kind, updated_at, room_created_at FROM direct_room_identities ORDER BY updated_at DESC, room_id"
            ).map(Self.decodeDirectRoomIdentity)
            let projected = try Row.fetchAll(
                db,
                sql: "SELECT room_id, target_user_id, public_handle, display_name, account_kind, updated_at, room_created_at FROM direct_room_profile_projections ORDER BY updated_at DESC, room_id"
            ).map(Self.decodeDirectRoomIdentity)
            return Dictionary(projected.map { ($0.roomID, $0) }, uniquingKeysWith: { _, incoming in incoming })
                .merging(Dictionary(cached.map { ($0.roomID, $0) }, uniquingKeysWith: { _, incoming in incoming }), uniquingKeysWith: { projected, _ in projected })
                .values
                .sorted { $0.roomCreatedAt == $1.roomCreatedAt ? $0.roomID.rawValue < $1.roomID.rawValue : $0.roomCreatedAt > $1.roomCreatedAt }
        }
    }

    /// 读取最后一次已授权的资料表示。
    ///
    /// 调用方必须通过 `ProfileResolver` 解析它，不得把其中的动态展示数据复制进
    /// 消息或会话结构。
    ///
    /// - Parameter userID: 目标用户。
    /// - Returns: 资料视图；本地不存在时返回 `nil`。
    /// - Throws: 数据库读取失败时抛出。
    public func profileView(userID: UserID) throws -> ProfileView? {
        try databasePool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT user_id, public_handle, display_name, account_kind, avatar_media_id, state, revision, visibility_revision FROM profile_views WHERE user_id = ?",
                arguments: [userID.rawValue]
            ) else { return nil }
            let profile = try Self.decodeProfileView(row)
            return try Self.profileSurvivesSecurityFloor(profile, db: db) ? profile : nil
        }
    }

    public func profileViews(userIDs: [UserID]) throws -> [UserID: ProfileView] {
        let uniqueIDs = Array(Set(userIDs)).sorted()
        guard !uniqueIDs.isEmpty else { return [:] }
        return try databasePool.read { db in
            let placeholders = Array(repeating: "?", count: uniqueIDs.count).joined(separator: ", ")
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT user_id, public_handle, display_name, account_kind, avatar_media_id, state, revision, visibility_revision FROM profile_views WHERE user_id IN (\(placeholders))",
                arguments: StatementArguments(uniqueIDs.map(\.rawValue))
            )
            return try Dictionary(uniqueKeysWithValues: rows.compactMap { row in
                let view = try Self.decodeProfileView(row)
                return try Self.profileSurvivesSecurityFloor(view, db: db) ? (view.userID, view) : nil
            })
        }
    }

    /// 保存资料视图。
    ///
    /// 只有在拿到完整授权服务端响应时才允许调用。安全版本下限保留，
    /// 因此后续迟到的旧响应不能在本地清理后重新恢复资料。
    ///
    /// - Parameter profile: 待保存资料。
    /// - Throws: 数据库写入失败时抛出。
    public func saveProfileView(_ profile: ProfileView) throws {
        try databasePool.write { db in
            try Self.requireProjectionWritesUnfenced(db: db)
            try Self.persist(profile, db: db)
        }
    }

    /// 标记资料不可用。
    ///
    /// 直接删除不可访问的视图，而不是在本地账号投影中保留旧资料；
    /// 图像缓存在更高的媒体边界观察到同一信号，必须同时清除受保护的头像字节。
    ///
    /// - Parameter userID: 目标用户。
    /// - Throws: 数据库写入失败时抛出。
    public func markProfileUnavailable(userID: UserID) throws {
        try databasePool.write { db in
            try Self.requireProjectionWritesUnfenced(db: db)
            try db.execute(sql: "DELETE FROM profile_views WHERE user_id = ?", arguments: [userID.rawValue])
        }
    }

    /// 在单个 SQLite 事务内应用一批已授权的服务端结果。
    ///
    /// 因此崩溃后要么暴露上一代资料，要么暴露完整的新响应，
    /// 绝不会出现只补齐了一部分联系人的页面。
    ///
    /// - Parameter results: 服务端返回的查询结果。
    /// - Throws: 数据库写入失败时抛出。
    public func applyProfileViewResults(_ results: [ProfileViewLookupResult]) throws {
        try databasePool.write { db in
            try Self.requireProjectionWritesUnfenced(db: db)
            let batch = ProfileViewResultBatch(results)
            for profile in batch.profiles.values {
                try Self.persist(profile, db: db)
            }
            for userID in batch.unavailableUserIDs.subtracting(batch.profiles.keys) {
                try db.execute(sql: "DELETE FROM profile_views WHERE user_id = ?", arguments: [userID.rawValue])
            }
        }
    }

    public func pendingProfileInvalidations(limit: Int) throws -> [ProfileInvalidation] {
        guard limit > 0 else { return [] }
        return try databasePool.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT user_id, minimum_revision FROM profile_invalidations AS invalidation
                    WHERE NOT EXISTS (SELECT 1 FROM profile_views AS profile
                        WHERE profile.user_id = invalidation.user_id AND profile.revision > invalidation.minimum_revision)
                      AND NOT EXISTS (SELECT 1 FROM local_profile_display AS display
                        WHERE display.user_id = invalidation.user_id AND display.profile_revision > invalidation.minimum_revision)
                    ORDER BY updated_at, user_id LIMIT ?
                    """,
                arguments: [limit]
            ).map { row in
                guard let revision = ProfileRevision(rawValue: try Self.storageUnsigned(row, column: "minimum_revision")) else {
                    throw ClientProjectionError.invalidMessagePayload
                }
                return try .init(userID: .init(row["user_id"] as String), minimumRevision: revision)
            }
        }
    }

    static func decodeProfileView(_ row: Row) throws -> ProfileView {
        let userID = try UserID(row["user_id"] as String)
        guard let state = ProfileState(rawValue: row["state"] as String),
              let revision = ProfileRevision(rawValue: try storageUnsigned(row, column: "revision")),
              let visibilityRevision = ProfileRevision(rawValue: try storageUnsigned(row, column: "visibility_revision"))
        else { throw ClientProjectionError.invalidMessagePayload }
        let handle: String? = row["public_handle"]
        let displayName: String? = row["display_name"]
        let accountKindRaw: String? = row["account_kind"]
        let accountKind = accountKindRaw.flatMap(AccountKind.init)
        guard accountKindRaw == nil || accountKind != nil else {
            throw ClientProjectionError.invalidMessagePayload
        }
        let avatarMediaID: String? = row["avatar_media_id"]
        let identity: PublicIdentity?
        switch (handle, displayName, accountKind) {
        case (.none, .none, .none): identity = nil
        case let (.some(handle), .some(displayName), .some(accountKind)):
            identity = try .init(userID: userID, handle: .init(handle), displayName: displayName, accountKind: accountKind)
        default: throw ClientProjectionError.invalidMessagePayload
        }
        let avatar = try avatarMediaID.map { try AvatarReference(mediaID: .init($0)) }
        return try .init(
            userID: userID,
            publicIdentity: identity,
            avatar: avatar,
            state: state,
            revision: revision,
            visibilityRevision: visibilityRevision
        )
    }

    static func decodeRelationshipProjection(_ row: Row) throws -> ClientRelationshipProjection {
        try decodeRelationshipProjection(row, stateColumn: "state")
    }

    private static func decodeRelationshipProjection(_ row: Row, stateColumn: String) throws -> ClientRelationshipProjection {
        guard let state = RelationshipState(rawValue: row[stateColumn] as String) else { throw ClientSocialProjectionError.invalidPayload }
        let requestedBy = try (row["requested_by_user_id"] as String?).map(UserID.init)
        guard (state == .pending) == (requestedBy != nil) else { throw ClientSocialProjectionError.invalidPayload }
        return try .init(targetUserID: .init(row["target_user_id"] as String), state: state, requestedByUserID: requestedBy, updatedAt: Date(timeIntervalSince1970: row["updated_at"] as Double))
    }

    private static func decodeBlockProjection(_ row: Row) throws -> ClientUserBlockProjection {
        try .init(targetUserID: .init(row["target_user_id"] as String),
            targetHandle: (row["target_handle"] as String?).map(PublicHandle.init),
            isBlocked: row["is_blocked"], updatedAt: Date(timeIntervalSince1970: row["updated_at"] as Double))
    }

    static func applyRelationship(_ record: ClientSyncRecord, target tableTarget: ProjectionTableTarget = .live, db: Database) throws {
        guard let envelope = try? ClientWirePayloadDecoder.decodePersonalPayload(record.payload),
              case .relationship(let payload)? = envelope.kind,
              let state = RealtimeWirePrimitivesCodec.decode(relationshipState: payload.state),
              let target = try? UserID(wireBytes: payload.targetUserID)
        else { throw ClientSocialProjectionError.invalidPayload }
        let requester: UserID?
        if payload.hasRequestedByUserID {
            guard let parsed = try? UserID(wireBytes: payload.requestedByUserID) else {
                throw ClientSocialProjectionError.invalidPayload
            }
            requester = parsed
        } else {
            requester = nil
        }
        guard (state == .pending) == (requester != nil) else { throw ClientSocialProjectionError.invalidPayload }
        let table = tableTarget.table("relationship_projections")
        try db.execute(sql: "INSERT INTO \(table) (target_user_id, state, requested_by_user_id, updated_at) VALUES (?, ?, ?, ?) ON CONFLICT(target_user_id) DO UPDATE SET state = excluded.state, requested_by_user_id = excluded.requested_by_user_id, updated_at = excluded.updated_at", arguments: [target.rawValue, state.rawValue, requester?.rawValue, Double(payload.updatedAtMs) / 1_000])
    }

    static func applyUserBlock(_ record: ClientSyncRecord, target tableTarget: ProjectionTableTarget = .live, db: Database) throws {
        guard let envelope = try? ClientWirePayloadDecoder.decodePersonalPayload(record.payload),
              case .userBlock(let payload)? = envelope.kind,
              let target = try? UserID(wireBytes: payload.targetUserID)
        else { throw ClientSocialProjectionError.invalidPayload }
        let handle: PublicHandle?
        if payload.hasTargetHandle {
            guard let parsed = try? PublicHandle(payload.targetHandle) else {
                throw ClientSocialProjectionError.invalidPayload
            }
            handle = parsed
        } else {
            handle = nil
        }
        let table = tableTarget.table("user_block_projections")
        try db.execute(sql: "INSERT INTO \(table) (target_user_id, target_handle, is_blocked, updated_at) VALUES (?, ?, ?, ?) ON CONFLICT(target_user_id) DO UPDATE SET target_handle = excluded.target_handle, is_blocked = excluded.is_blocked, updated_at = excluded.updated_at", arguments: [target.rawValue, handle?.rawValue, payload.isBlocked, Double(payload.updatedAtMs) / 1_000])
    }

    static func persist(_ projection: ClientDirectRoomProfileProjection, target: ProjectionTableTarget = .live, db: Database) throws {
        let table = target.table("direct_room_profile_projections")
        if let floor = try profileSecurityFloor(userID: projection.publicIdentity.userID, target: target, db: db),
           projection.revision <= UInt64(floor.revision) { return }
        if let created = try Double.fetchOne(db, sql: "SELECT room_created_at FROM direct_room_identities WHERE room_id = ?", arguments: [projection.roomID.rawValue]),
           created != projection.roomCreatedAt.timeIntervalSince1970 { throw ClientProjectionError.invalidMessagePayload }
        func grantRoomEventAccessIfLive() throws {
            guard case .live = target else { return }
            try db.execute(
                sql: "INSERT INTO room_event_authorizations (room_id, is_authorized) VALUES (?, 1) ON CONFLICT(room_id) DO UPDATE SET is_authorized = excluded.is_authorized",
                arguments: [projection.roomID.rawValue]
            )
        }
        if let existing = try Row.fetchOne(db, sql: "SELECT source_event_id, target_user_id, public_handle, display_name, account_kind, revision, updated_at, room_created_at FROM \(table) WHERE room_id = ?", arguments: [projection.roomID.rawValue]) {
            let existingRevision = try storageInteger(existing, column: "revision")
            let incomingRevision = try storageInteger(projection.revision)
            guard (existing["target_user_id"] as String) == projection.publicIdentity.userID.rawValue,
                  (existing["room_created_at"] as Double) == projection.roomCreatedAt.timeIntervalSince1970
            else { throw ClientProjectionError.invalidMessagePayload }
            if existingRevision > incomingRevision { return }
            if existingRevision == incomingRevision {
                guard (existing["updated_at"] as Double) == projection.updatedAt.timeIntervalSince1970,
                      (existing["public_handle"] as String) == projection.publicIdentity.handle.rawValue,
                      (existing["display_name"] as String) == projection.publicIdentity.displayName,
                      (existing["account_kind"] as String) == projection.publicIdentity.accountKind.rawValue
                else { throw ClientProjectionError.invalidMessagePayload }
                try persistDirectProfileCache(projection, target: target, db: db)
                return
            }
            try db.execute(sql: "UPDATE \(table) SET source_event_id = ?, target_user_id = ?, public_handle = ?, display_name = ?, account_kind = ?, revision = ?, updated_at = ? WHERE room_id = ?", arguments: [projection.sourceEventID.rawValue, projection.publicIdentity.userID.rawValue, projection.publicIdentity.handle.rawValue, projection.publicIdentity.displayName, projection.publicIdentity.accountKind.rawValue, incomingRevision, projection.updatedAt.timeIntervalSince1970, projection.roomID.rawValue])
            try persistDirectProfileCache(projection, target: target, db: db)
            try grantRoomEventAccessIfLive()
            return
        }
        try db.execute(sql: "INSERT INTO \(table) (room_id, source_event_id, target_user_id, public_handle, display_name, account_kind, revision, updated_at, room_created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", arguments: [projection.roomID.rawValue, projection.sourceEventID.rawValue, projection.publicIdentity.userID.rawValue, projection.publicIdentity.handle.rawValue, projection.publicIdentity.displayName, projection.publicIdentity.accountKind.rawValue, try storageInteger(projection.revision), projection.updatedAt.timeIntervalSince1970, projection.roomCreatedAt.timeIntervalSince1970])
        try persistDirectProfileCache(projection, target: target, db: db)
        try grantRoomEventAccessIfLive()
    }

    /// A room discovery carries only public identity, not an authoritative
    /// hydrated avatar or visibility state. Preserve a newer or equally
    /// current hydrated view when asynchronous discovery arrives afterward.
    private static func persistDirectProfileCache(_ projection: ClientDirectRoomProfileProjection, target: ProjectionTableTarget, db: Database) throws {
        let table = target.table("profile_views")
        let revision = try storageInteger(projection.revision)
        if let existing = try Row.fetchOne(db, sql: "SELECT revision, visibility_revision, state, public_handle, display_name, account_kind FROM \(table) WHERE user_id = ?", arguments: [projection.publicIdentity.userID.rawValue]) {
            let priorRevision = try storageInteger(existing, column: "revision")
            let visibilityRevision = try storageInteger(existing, column: "visibility_revision")
            if priorRevision > revision || visibilityRevision > revision { return }
            if priorRevision == revision {
                if (existing["state"] as String) == "active" {
                    guard (existing["public_handle"] as String?) == projection.publicIdentity.handle.rawValue,
                          (existing["display_name"] as String?) == projection.publicIdentity.displayName,
                          (existing["account_kind"] as String?) == projection.publicIdentity.accountKind.rawValue
                    else { throw ClientProjectionError.invalidMessagePayload }
                }
                return
            }
        }
        try persist(profileView(from: projection), target: target, db: db)
    }

    private static func profileView(from projection: ClientDirectRoomProfileProjection) throws -> ProfileView {
        guard let revision = ProfileRevision(rawValue: projection.revision) else {
            throw ClientProjectionError.invalidMessagePayload
        }
        return try .init(
            userID: projection.publicIdentity.userID,
            publicIdentity: projection.publicIdentity,
            avatar: nil,
            state: .active,
            revision: revision,
            visibilityRevision: revision
        )
    }

    private static func persist(_ profile: ProfileView, target: ProjectionTableTarget = .live, db: Database) throws {
        guard try profileSurvivesSecurityFloor(profile, target: target, db: db) else {
            throw ClientProjectionError.invalidMessagePayload
        }
        let incomingRevision = try storageInteger(profile.revision.rawValue)
        let incomingVisibilityRevision = try storageInteger(profile.visibilityRevision.rawValue)
        let table = target.table("profile_views")
        if let existing = try Row.fetchOne(
            db,
            sql: "SELECT public_handle, display_name, account_kind, avatar_media_id, state, revision, visibility_revision FROM \(table) WHERE user_id = ?",
            arguments: [profile.userID.rawValue]
        ) {
            let existingRevision = try storageInteger(existing, column: "revision")
            let existingVisibilityRevision = try storageInteger(existing, column: "visibility_revision")
            guard existingRevision <= incomingRevision, existingVisibilityRevision <= incomingVisibilityRevision else {
                throw ClientProjectionError.invalidMessagePayload
            }
            if existingRevision == incomingRevision, existingVisibilityRevision == incomingVisibilityRevision {
                guard (existing["public_handle"] as String?) == profile.publicIdentity?.handle.rawValue,
                      (existing["display_name"] as String?) == profile.publicIdentity?.displayName,
                      (existing["account_kind"] as String?) == profile.publicIdentity?.accountKind.rawValue,
                      (existing["avatar_media_id"] as String?) == profile.avatar?.mediaID.rawValue,
                      (existing["state"] as String) == profile.state.rawValue
                else { throw ClientProjectionError.invalidMessagePayload }
                return
            }
            try db.execute(
                sql: "UPDATE \(table) SET public_handle = ?, display_name = ?, account_kind = ?, avatar_media_id = ?, state = ?, revision = ?, visibility_revision = ?, updated_at = ? WHERE user_id = ?",
                arguments: [profile.publicIdentity?.handle.rawValue, profile.publicIdentity?.displayName, profile.publicIdentity?.accountKind.rawValue, profile.avatar?.mediaID.rawValue, profile.state.rawValue, incomingRevision, incomingVisibilityRevision, Date().timeIntervalSince1970, profile.userID.rawValue]
            )
        } else {
            try db.execute(
                sql: "INSERT INTO \(table) (user_id, public_handle, display_name, account_kind, avatar_media_id, state, revision, visibility_revision, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                arguments: [profile.userID.rawValue, profile.publicIdentity?.handle.rawValue, profile.publicIdentity?.displayName, profile.publicIdentity?.accountKind.rawValue, profile.avatar?.mediaID.rawValue, profile.state.rawValue, incomingRevision, incomingVisibilityRevision, Date().timeIntervalSince1970]
            )
        }
    }

    static func persist(_ invalidation: ClientProfileInvalidation, target: ProjectionTableTarget = .live, db: Database) throws {
        let revision = try storageInteger(invalidation.minimumRevision.rawValue)
        let profileViews = target.table("profile_views")
        let invalidations = target.table("profile_invalidations")
        let directProfiles = target.table("direct_room_profile_projections")
        try validateProfileInvalidation(userID: invalidation.userID, table: invalidations, db: db)
        var newestRevision: Int64 = 0
        if let existing = try Row.fetchOne(
            db,
            sql: "SELECT revision FROM \(profileViews) WHERE user_id = ?",
            arguments: [invalidation.userID.rawValue]
        ) {
            newestRevision = try storageInteger(existing, column: "revision")
        }
        for row in try Row.fetchAll(db, sql: "SELECT revision FROM \(directProfiles) WHERE target_user_id = ?",
                                   arguments: [invalidation.userID.rawValue]) {
            _ = try storageInteger(row, column: "revision")
        }
        // Keep the monotonic floor even when a newer authorized fact already
        // exists. Clearing a display/cache must not reopen older HTTP replies.
        try db.execute(
            sql: """
            INSERT INTO \(invalidations) (user_id, minimum_revision, profile_state, updated_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(user_id) DO UPDATE SET
                minimum_revision = MAX(\(invalidations).minimum_revision, excluded.minimum_revision),
                profile_state = CASE
                    WHEN excluded.minimum_revision >= \(invalidations).minimum_revision
                    THEN excluded.profile_state
                    ELSE \(invalidations).profile_state
                END,
                updated_at = excluded.updated_at
            WHERE excluded.minimum_revision > \(invalidations).minimum_revision
            """,
            arguments: [invalidation.userID.rawValue, revision, invalidation.state.rawValue, Date().timeIntervalSince1970]
        )
        let floor = try profileSecurityFloor(userID: invalidation.userID, target: target, db: db)!
        try db.execute(sql: "DELETE FROM \(directProfiles) WHERE target_user_id = ? AND revision <= ?",
                       arguments: [invalidation.userID.rawValue, floor.revision])
        try db.execute(sql: "DELETE FROM \(profileViews) WHERE user_id = ? AND state = 'active' AND revision <= ?",
                       arguments: [invalidation.userID.rawValue, floor.revision])
        if case .live = target, newestRevision <= floor.revision {
            try db.execute(sql: """
                DELETE FROM direct_room_identities WHERE target_user_id = ?
                AND NOT EXISTS (SELECT 1 FROM local_profile_display
                    WHERE user_id = ? AND profile_revision > ?)
                """, arguments: [invalidation.userID.rawValue, invalidation.userID.rawValue, floor.revision])
        }
    }

    private static func profileSecurityFloor(userID: UserID, target: ProjectionTableTarget = .live, db: Database) throws -> (revision: Int64, state: String)? {
        guard let row = try Row.fetchOne(db, sql: "SELECT minimum_revision,profile_state FROM \(target.table("profile_invalidations")) WHERE user_id = ?",
                                        arguments: [userID.rawValue]) else { return nil }
        let revision = try storageInteger(row, column: "minimum_revision")
        guard revision > 0 else { throw ClientSyncError.storageRangeExceeded }
        return (revision, row["profile_state"])
    }

    private static func profileSurvivesSecurityFloor(_ profile: ProfileView, target: ProjectionTableTarget = .live, db: Database) throws -> Bool {
        guard let floor = try profileSecurityFloor(userID: profile.userID, target: target, db: db) else { return true }
        return profile.revision.signedValue > floor.revision
            || (profile.revision.signedValue == floor.revision && profile.state.rawValue == floor.state)
    }

    private static func validateProfileInvalidation(userID: UserID, table: String, db: Database) throws {
        if let row = try Row.fetchOne(db, sql: "SELECT minimum_revision FROM \(table) WHERE user_id = ?", arguments: [userID.rawValue]) {
            let revision = try storageInteger(row, column: "minimum_revision")
            guard revision > 0 else { throw ClientSyncError.storageRangeExceeded }
        }
    }

    static func decodeDirectRoomIdentity(_ row: Row) throws -> ClientDirectRoomIdentity {
        guard let accountKind = AccountKind(rawValue: row["account_kind"] as String) else {
            throw ClientProjectionError.invalidMessagePayload
        }
        let identity = try PublicIdentity(
            userID: .init(row["target_user_id"] as String),
            handle: .init(row["public_handle"] as String),
            displayName: row["display_name"] as String,
            accountKind: accountKind
        )
        return try .init(
            roomID: .init(row["room_id"] as String),
            publicIdentity: identity,
            updatedAt: Date(timeIntervalSince1970: row["updated_at"] as Double),
            roomCreatedAt: Date(timeIntervalSince1970: row["room_created_at"] as Double)
        )
    }
}
