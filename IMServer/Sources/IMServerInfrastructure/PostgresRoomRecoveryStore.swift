import IMServerContracts
import FluentKit
import Foundation
import IMCore
import SQLKit

/// 按身份索引的恢复读取；两个入口都不读取全局活动排名。
public struct PostgresRoomRecoveryStore: RoomStateReading {
    private let database: any Database
    private let schema: String

    private func unreadCountSQL(viewer: SQLQueryString) -> SQLQueryString {
        let unread = unreadMessageRowsSQL(schema: schema, room: "room.room_id", viewer: viewer,
                                          readThrough: "COALESCE(receipt.read_through_room_sequence, 0)")
        return """
            CASE WHEN member.joined_revision IS NOT NULL AND room.dissolved_at IS NULL
                      AND room.room_sequence > COALESCE(receipt.read_through_room_sequence, 0)
                 THEN (SELECT COUNT(*) FROM (\(unread)) AS unread)
                 ELSE 0 END
            """
    }

    public init(database: any Database, schema: String = "im") throws {
        guard schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
            throw RoomRecoveryReadError.invalidRequest
        }
        self.database = database
        self.schema = schema
    }

    public func states(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomStateReadResult] {
        guard roomIDs.count <= 100 else { throw RoomRecoveryReadError.invalidRequest }
        return try await readStates(roomIDs: roomIDs, actorUserID: actorUserID)
    }

    private func readStates(roomIDs: [RoomID], actorUserID: UserID) async throws -> [RoomID: RoomStateReadResult] {
        guard !roomIDs.isEmpty, let actor = actorUserID.uuidValue,
              roomIDs.allSatisfy({ $0.uuidValue != nil }) else { throw RoomRecoveryReadError.invalidRequest }
        guard let sql = database as? any SQLDatabase else { throw RoomRecoveryReadError.corruptPersistence }
        let ids = Array(Set(roomIDs.compactMap(\.uuidValue)))
        // 单条语句快照绑定授权、所有者、日志头和计数器。
        // 横向查询中的 OFFSET 0 使成员关系查询仍按每个请求房间参数化。
        // 它保留全部匹配，使重复项在解码校验时报错，
        // 而非被 LIMIT 1 悄然隐藏。
        let rows = try await sql.raw("""
            SELECT room.room_id, room.owner_epoch, member.joined_revision,
                   room.room_sequence AS head, room.log_trimmed_through_room_sequence AS trimmed,
                   COALESCE(receipt.read_through_room_sequence, 0) AS read_through,
                   COALESCE(\(unsafeRaw: schema).latest_sender_room_sequence(room.room_id, \(bind: actor)), 0) AS own_sequence,
                   \(unreadCountSQL(viewer: "\(bind: actor)")) AS unread_count
            FROM \(unsafeRaw: schema).rooms AS room
            JOIN LATERAL (
                SELECT member.joined_revision
                FROM \(unsafeRaw: schema).room_memberships AS member
                WHERE member.room_id = room.room_id AND member.user_id = \(bind: actor)
                  AND member.left_revision IS NULL AND member.joined_revision <= room.membership_revision
                OFFSET 0
            ) AS member ON TRUE
            LEFT JOIN \(unsafeRaw: schema).room_read_receipts AS receipt
              ON receipt.room_id = room.room_id AND receipt.user_id = \(bind: actor)
            WHERE room.room_id = ANY(\(bind: ids)::uuid[])
            """).all(decoding: RecoveryStateRow.self)
        var result = Dictionary(uniqueKeysWithValues: Set(roomIDs).map { ($0, RoomStateReadResult.unavailable) })
        var seen: Set<RoomID> = []
        for row in rows {
            let id = RoomID(uuid: row.roomID)
            guard seen.insert(id).inserted,
                  [row.ownerEpoch, row.joinedRevision, row.head, row.trimmed, row.readThrough, row.ownSequence, row.unreadCount].allSatisfy({ $0 >= 0 })
            else { throw RoomRecoveryReadError.corruptPersistence }
            let state = try RoomSynchronizationState(roomID: id, ownerEpoch: UInt64(row.ownerEpoch),
                viewerMembershipRevision: UInt64(row.joinedRevision), head: UInt64(row.head),
                trimmedThrough: UInt64(row.trimmed), readThrough: UInt64(row.readThrough),
                latestOwnMessageSequence: UInt64(row.ownSequence), unreadCount: UInt64(row.unreadCount))
            result[id] = .state(state)
        }
        return result
    }

    /// Exactly one authoritative statement for different room/viewer pairs.
    /// Activation fencing is performed by the admitted owner executor first.
    func states(keys: [RoomStateReadKey]) async throws -> [RoomStateReadKey: RoomStateReadResult] {
        guard !keys.isEmpty, keys.count <= 100, Set(keys).count == keys.count,
              let sql = database as? any SQLDatabase else { throw RoomRecoveryReadError.invalidRequest }
        let inputs = try keys.map { key -> RecoveryPairInput in
            guard let room = key.roomID.uuidValue, let viewer = key.viewerUserID.uuidValue else {
                throw RoomRecoveryReadError.invalidRequest
            }
            return .init(roomID: room, viewerID: viewer)
        }
        let encoded = String(decoding: try ServerJSON.encode(inputs), as: UTF8.self)
        let rows = try await sql.raw("""
            WITH requested AS MATERIALIZED (
                SELECT ordinality::bigint AS ordinal, (value->>'room_id')::uuid AS room_id,
                       (value->>'viewer_user_id')::uuid AS viewer_user_id
                FROM jsonb_array_elements(\(bind: encoded)::jsonb) WITH ORDINALITY
            )
            SELECT request.ordinal, request.room_id, room.owner_epoch, member.joined_revision,
                   room.room_sequence AS head, room.log_trimmed_through_room_sequence AS trimmed,
                   COALESCE(receipt.read_through_room_sequence, 0) AS read_through,
                   COALESCE(\(unsafeRaw: schema).latest_sender_room_sequence(request.room_id, request.viewer_user_id), 0) AS own_sequence,
                   \(unreadCountSQL(viewer: "request.viewer_user_id")) AS unread_count
            FROM requested AS request
            LEFT JOIN \(unsafeRaw: schema).rooms AS room ON room.room_id = request.room_id
            LEFT JOIN LATERAL (
                SELECT member.joined_revision FROM \(unsafeRaw: schema).room_memberships AS member
                WHERE member.room_id = request.room_id AND member.user_id = request.viewer_user_id
                  AND member.left_revision IS NULL AND member.joined_revision <= room.membership_revision
                OFFSET 0
            ) AS member ON TRUE
            LEFT JOIN \(unsafeRaw: schema).room_read_receipts AS receipt
              ON receipt.room_id = request.room_id AND receipt.user_id = request.viewer_user_id
            ORDER BY request.ordinal
            """).all(decoding: RecoveryPairStateRow.self)
        guard rows.count == keys.count else { throw RoomRecoveryReadError.corruptPersistence }
        var result: [RoomStateReadKey: RoomStateReadResult] = [:]
        for row in rows {
            guard row.ordinal > 0, row.ordinal <= Int64(keys.count) else { throw RoomRecoveryReadError.corruptPersistence }
            let key = keys[Int(row.ordinal)-1]
            guard key.roomID.uuidValue == row.roomID, result[key] == nil else { throw RoomRecoveryReadError.corruptPersistence }
            guard let epoch = row.ownerEpoch, let membership = row.joinedRevision,
                  let head = row.head, let trimmed = row.trimmed else {
                result[key] = .unavailable; continue
            }
            guard [epoch, membership, head, trimmed, row.readThrough, row.ownSequence, row.unreadCount].allSatisfy({ $0 >= 0 }) else {
                throw RoomRecoveryReadError.corruptPersistence
            }
            result[key] = .state(try .init(roomID: key.roomID, ownerEpoch: UInt64(epoch),
                viewerMembershipRevision: UInt64(membership), head: UInt64(head), trimmedThrough: UInt64(trimmed),
                readThrough: UInt64(row.readThrough), latestOwnMessageSequence: UInt64(row.ownSequence), unreadCount: UInt64(row.unreadCount)))
        }
        return result
    }

}

private struct RecoveryStateRow: Decodable {
    let roomID: UUID
    let ownerEpoch: Int64
    let joinedRevision: Int64
    let head: Int64
    let trimmed: Int64
    let readThrough: Int64
    let ownSequence: Int64, unreadCount: Int64
    enum CodingKeys: String, CodingKey {
        case roomID = "room_id", ownerEpoch = "owner_epoch", joinedRevision = "joined_revision"
        case head, trimmed, readThrough = "read_through", ownSequence = "own_sequence", unreadCount = "unread_count"
    }
}

private struct RecoveryPairInput: Encodable {
    let roomID: UUID, viewerID: UUID
    enum CodingKeys: String, CodingKey { case roomID = "room_id", viewerID = "viewer_user_id" }
}
private struct RecoveryPairStateRow: Decodable {
    let ordinal: Int64, roomID: UUID
    let ownerEpoch: Int64?, joinedRevision: Int64?, head: Int64?, trimmed: Int64?
    let readThrough: Int64, ownSequence: Int64, unreadCount: Int64
    enum CodingKeys: String, CodingKey {
        case ordinal, roomID = "room_id", ownerEpoch = "owner_epoch", joinedRevision = "joined_revision"
        case head, trimmed, readThrough = "read_through", ownSequence = "own_sequence", unreadCount = "unread_count"
    }
}

extension PostgresRoomRecoveryStore {
    /// Membership, physical ownership and topology use one statement snapshot.
    /// The left join emits the generation even for an empty directory page.
    package func roomsWithTopology(actorUserID: UserID, after: RoomID?, limit: Int,
                                   shardID: String) async throws
        -> (slice: UserRoomDirectorySlice, generation: UUID) {
        guard !shardID.isEmpty else { throw RoomRecoveryReadError.invalidRequest }
        return try await roomsWithTopology(actorUserID: actorUserID, after: after, limit: limit, shardIDs: [shardID])
    }

    package func roomsWithTopology(actorUserID: UserID, after: RoomID?, limit: Int,
                                   shardIDs: Set<String>) async throws
        -> (slice: UserRoomDirectorySlice, generation: UUID) {
        guard limit > 0, limit <= 100, let actor = actorUserID.uuidValue,
              after == nil || after?.uuidValue != nil,
              !shardIDs.isEmpty, shardIDs.allSatisfy({ !$0.isEmpty }),
              let sql = database as? any SQLDatabase else { throw RoomRecoveryReadError.invalidRequest }
        let predicate: SQLQueryString = if let after { "member.room_id > \(bind: try after.requireUUID())" } else { "TRUE" }
        let rows = try await sql.raw("""
            WITH topology AS MATERIALIZED (
                SELECT generation FROM \(unsafeRaw: schema).room_recovery_topology WHERE singleton = true
            ), candidates AS MATERIALIZED (
                SELECT member.room_id, member.joined_revision
                FROM \(unsafeRaw: schema).room_memberships AS member
                WHERE member.user_id = \(bind: actor) AND member.left_revision IS NULL AND \(predicate)
                ORDER BY member.room_id LIMIT \(bind: limit + 1)
            )
            SELECT topology.generation, candidate.room_id, candidate.joined_revision,
                   room.room_kind, room.owner_epoch, room.membership_revision,
                   room.room_shard_id
            FROM topology
            LEFT JOIN candidates AS candidate ON TRUE
            LEFT JOIN LATERAL (
                SELECT room_kind, owner_epoch, membership_revision, room_shard_id
                FROM \(unsafeRaw: schema).rooms WHERE room_id = candidate.room_id LIMIT 1
            ) AS room ON TRUE
            ORDER BY candidate.room_id
            """).all(decoding: DirectorySnapshotRow.self)
        guard let generation = rows.first?.generation else { throw RoomRecoveryReadError.corruptPersistence }
        let candidates = rows.filter { $0.roomID != nil }
        let scanned = Array(candidates.prefix(limit))
        var seen: Set<UUID> = [], entries: [UserRoomDirectoryEntry] = []
        for row in scanned {
            guard row.generation == generation, let roomID = row.roomID,
                  seen.insert(roomID).inserted, let joined = row.joinedRevision else {
                throw RoomRecoveryReadError.corruptPersistence
            }
            guard let kind = row.roomKind, let epoch = row.ownerEpoch, let revision = row.membershipRevision else { continue }
            guard let kind = RoomKind(rawValue: kind), epoch >= 0, joined >= 0 else {
                throw RoomRecoveryReadError.corruptPersistence
            }
            guard joined <= revision else { continue }
            guard let shard = row.roomShardID else { throw RoomShardRouteError.roomNotFound }
            let route = try RoomShardRoute(shardID: shard, epoch: epoch)
            guard shardIDs.contains(route.shardID) else { continue }
            entries.append(try .init(roomID: .init(uuid: roomID), roomKind: kind,
                viewerMembershipRevision: UInt64(joined), ownerEpoch: UInt64(epoch)))
        }
        return (.init(entries: entries, scannedThrough: scanned.last?.roomID.map { .init(uuid: $0) },
                      hasMore: candidates.count > limit), generation)
    }
}
private struct DirectorySnapshotRow: Decodable {
    let generation: UUID
    let roomID: UUID?
    let joinedRevision: Int64?
    let roomKind: String?
    let ownerEpoch: Int64?
    let membershipRevision: Int64?
    let roomShardID: String?
    enum CodingKeys: String, CodingKey {
        case generation, roomID = "room_id", joinedRevision = "joined_revision", roomKind = "room_kind"
        case ownerEpoch = "owner_epoch", membershipRevision = "membership_revision"
        case roomShardID = "room_shard_id"
    }
}
