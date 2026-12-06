import Foundation
import GRDB
import IMCore

extension GRDBLocalSyncStore {
    package nonisolated var displayJournal: LocalProfileDisplayJournal { .init(pool: databasePool) }

    /// 缩略图表按账号限制为 32 MiB。启动时一次读取压缩数据，列表首帧无需逐行查库。
    public func localAvatarData() throws -> [(MediaID, Data)] {
        try databasePool.read { db in
            try Row.fetchAll(db, sql: "SELECT media_id,image FROM local_avatar_thumbnails ORDER BY saved_at,rowid").map {
                (try MediaID($0["media_id"] as String), $0["image"] as Data)
            }
        }
    }

    public func localGroupAvatarIDs() throws -> [RoomID: MediaID] {
        try databasePool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT a.room_id,a.media_id FROM local_group_avatar_display a
                JOIN room_profile_projections r USING(room_id)
                LEFT JOIN group_avatar_invalidations i USING(room_id)
                LEFT JOIN room_membership_states m USING(room_id)
                LEFT JOIN room_event_authorizations e USING(room_id)
                WHERE r.is_group_event_authorized=1 AND coalesce(m.is_member,1)=1
                  AND coalesce(e.is_authorized,1)=1 AND a.revision>=coalesce(i.revision,0)
                """)
            return try Dictionary(uniqueKeysWithValues: rows.map {
                (try RoomID($0["room_id"] as String), try MediaID($0["media_id"] as String))
            })
        }
    }

    public func localAvatarThumbnail(_ mediaID: MediaID) throws -> Data? {
        try databasePool.read { db in
            try Data.fetchOne(db, sql: "SELECT image FROM local_avatar_thumbnails WHERE media_id=?", arguments: [mediaID.rawValue])
        }
    }

    public func saveLocalAvatarThumbnail(_ image: Data, mediaID: MediaID) throws {
        guard !image.isEmpty, image.count <= 256 * 1024 else { return }
        try databasePool.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO local_avatar_thumbnails VALUES(?,?,?)",
                           arguments: [mediaID.rawValue, image, Date().timeIntervalSince1970])
            guard db.changesCount > 0 else { return }
            // 只保留最近写入的缩略图，总量不超过 32 MiB。
            try db.execute(sql: """
                DELETE FROM local_avatar_thumbnails WHERE rowid IN (
                    SELECT id FROM (
                        SELECT rowid AS id, SUM(length(image)) OVER (ORDER BY saved_at DESC, rowid DESC) AS bytes
                        FROM local_avatar_thumbnails
                    ) WHERE bytes > 33554432
                )
                """)
        }
    }

    public func localGroupAvatarID(_ room: RoomID) throws -> MediaID? {
        try displayJournal.groupAvatarID(room)
    }
}

extension LocalProfileDisplayJournal {
    func groupAvatarID(_ room: RoomID) throws -> MediaID? {
        try pool.read { db in
            guard try GRDBLocalSyncStore.roomAllowsLocalRead(roomID: room, db: db) else { return nil }
            return try String.fetchOne(db, sql: """
                SELECT a.media_id FROM local_group_avatar_display a
                LEFT JOIN group_avatar_invalidations i USING(room_id)
                WHERE a.room_id=? AND a.revision >= coalesce(i.revision,0)
                """, arguments: [room.rawValue]).map { try MediaID($0) }
        }
    }

    func saveGroupAvatar(_ room: RoomID, state: GroupAvatarState?) throws {
        try pool.write { db in
            guard let state, let media = state.mediaID else {
                try db.execute(sql: "DELETE FROM local_group_avatar_display WHERE room_id=?", arguments: [room.rawValue])
                return
            }
            try db.execute(sql: "INSERT OR REPLACE INTO local_group_avatar_display VALUES(?,?,?)",
                           arguments: [room.rawValue, Int64(state.revision), media.rawValue])
        }
    }
}
