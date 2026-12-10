import FluentKit
import Foundation
import IMCore
import IMRealtimeProtocol
import IMServerContracts
import SQLKit

/// The account and room are in the configured fixed database. Importing a favorite asset
/// acquires an account-owned retention and download reference, without copying the blob.
public struct PostgresAccountFavoriteStore: AccountFavoriteStore {
    private let database: any Database
    private let wakePublisher: any UserSyncWakePublishing

    public init(
        database: any Database,
        wakePublisher: any UserSyncWakePublishing = UserSyncWakeBroadcaster.shared
    ) {
        self.database = database
        self.wakePublisher = wakePublisher
    }

    private func sql(_ db: any Database) throws -> any SQLDatabase {
        guard let sql = db as? any SQLDatabase else { throw FavoriteStoreError.corrupt }
        return sql
    }
    private func lock(_ owner: UUID, _ id: UUID, _ sql: any SQLDatabase) async throws {
        guard try await sql.raw("SELECT user_id FROM im.public_user_profiles WHERE user_id=\(bind: owner) AND state='active' FOR SHARE").first() != nil
        else { throw FavoriteStoreError.unavailable }
        try await sql.raw("SELECT pg_advisory_xact_lock(hashtextextended(\(bind: "favorite/\(owner)/\(id)"),0))").run()
    }
    private func fetch(_ owner: UUID, _ id: UUID, _ sql: any SQLDatabase) async throws -> FavoriteSnapshot? {
        guard let row = try await sql.raw("""
            SELECT payload AS value FROM im.account_favorite_snapshots
            WHERE account_id=\(bind: owner) AND favorite_id=\(bind: id)
            """).first(decoding: BinaryPayload.self) else { return nil }
        guard let data = row.value else { throw FavoriteStoreError.deleted }
        let wire = try IMFavoriteSnapshotPayload(serializedBytes: data)
        return try RealtimeWirePrimitivesCodec.decode(favoriteSnapshot: wire)
    }
    public func read(account: UserID, id: UUID) async throws -> FavoriteSnapshot {
        guard let owner = account.uuidValue else { throw FavoriteStoreError.invalid }
        guard let row = try await fetch(owner, id, sql(database)) else { throw FavoriteStoreError.unavailable }
        return row
    }

    public func create(account: UserID, id: UUID, source: FavoriteSource) async throws -> FavoriteSnapshot {
        guard let owner = account.uuidValue, let room = source.roomID.uuidValue, let message = source.messageID.uuidValue,
              source.revision > 0, source.revision <= UInt64(Int64.max) else { throw FavoriteStoreError.invalid }
        let (snapshot, committedSequence): (FavoriteSnapshot, UInt64?) = try await database.transaction { db in
            let sql = try self.sql(db)
            try await lock(owner, id, sql)
            if let existing = try await fetch(owner, id, sql) {
                guard existing.source == source else { throw FavoriteStoreError.changed }
                return (existing, nil)
            }
            // Room mutations acquire the room row first. Read visibility after acquiring
            // the shared lock so edits, ordinary withdrawal and membership cannot interleave.
            try await sql.raw("SELECT room_id FROM im.rooms WHERE room_id=\(bind: room) FOR SHARE").run()
            guard let body = try await sql.raw("""
                SELECT message.content_revision AS revision, message.text_body AS text, message.rich_entities::text AS entities,
                       message.reply_to_message_id AS reply, message.created_at AS sent,
                       COALESCE(group_info.title,CASE WHEN
                            ((pair.lower_user_id=\(bind: owner) AND pair.higher_profile_visible_to_lower) OR
                             (pair.higher_user_id=\(bind: owner) AND pair.lower_profile_visible_to_higher))
                            AND NOT EXISTS(SELECT 1 FROM im.user_blocks b WHERE
                                (b.blocker_user_id=\(bind: owner) AND b.blocked_user_id=peer.user_id) OR
                                (b.blocked_user_id=\(bind: owner) AND b.blocker_user_id=peer.user_id))
                            THEN COALESCE(peer_alias.remark_name,peer.display_name) END,'私聊') AS title,
                       CASE WHEN message.sender_user_id=\(bind: owner) THEN COALESCE(nickname.nickname,profile.display_name,'我')
                            WHEN EXISTS (SELECT 1 FROM im.user_blocks b WHERE
                                   (b.blocker_user_id=\(bind: owner) AND b.blocked_user_id=message.sender_user_id)
                                OR (b.blocked_user_id=\(bind: owner) AND b.blocker_user_id=message.sender_user_id)) THEN '聊天成员'
                            WHEN room.room_kind='direct' AND NOT (
                                (pair.lower_user_id=\(bind: owner) AND pair.higher_profile_visible_to_lower) OR
                                (pair.higher_user_id=\(bind: owner) AND pair.lower_profile_visible_to_higher)) THEN '聊天成员'
                            WHEN NOT EXISTS (SELECT 1 FROM im.room_memberships author WHERE author.room_id=room.room_id
                                   AND author.user_id=message.sender_user_id AND author.joined_revision<=room.membership_revision
                                   AND (author.left_revision IS NULL OR author.left_revision>room.membership_revision)) THEN '聊天成员'
                            ELSE COALESCE(author_alias.remark_name,nickname.nickname,profile.display_name,'聊天成员') END AS sender
                FROM im.messages message JOIN im.rooms room USING(room_id)
                LEFT JOIN im.group_rooms group_info USING(room_id)
                LEFT JOIN im.direct_room_pairs pair USING(room_id)
                LEFT JOIN im.public_user_profiles peer ON peer.state='active' AND peer.user_id=
                    (CASE WHEN pair.lower_user_id=\(bind: owner) THEN pair.higher_user_id ELSE pair.lower_user_id END)
                LEFT JOIN im.public_user_profiles profile ON profile.user_id=message.sender_user_id AND profile.state='active'
                LEFT JOIN im.user_contact_aliases peer_alias ON peer_alias.owner_user_id=\(bind: owner) AND peer_alias.target_user_id=peer.user_id
                LEFT JOIN im.user_contact_aliases author_alias ON author_alias.owner_user_id=\(bind: owner) AND author_alias.target_user_id=profile.user_id
                LEFT JOIN im.room_member_nicknames nickname ON room.room_kind='group' AND nickname.room_id=room.room_id AND nickname.user_id=profile.user_id
                WHERE message.room_id=\(bind: room) AND message.message_id=\(bind: message)
                  AND room.dissolved_at IS NULL AND message.withdrawn_at IS NULL AND (\(forwardSourceVisibility(actorID: owner)))
                """).first(decoding: Body.self) else { throw FavoriteStoreError.unavailable }
            guard body.revision == Int64(source.revision) else { throw FavoriteStoreError.changed }
            let entities = try ServerJSON.decode([MessageEntity].self, from: Data(body.entities.utf8))
            try RichMessageContent.validate(text: body.text, entities: entities)
            let mentions = try await sql.raw("""
                SELECT mentioned_user_id AS target FROM im.message_mentions
                WHERE message_id=\(bind: message) ORDER BY ordinal
                """).all(decoding: Mention.self).map { $0.target.map { MentionTarget.user(UserID(uuid: $0)) } ?? .everyone }
            var replyPreview: String?
            if let reply = body.reply {
                replyPreview = try await sql.raw("""
                    SELECT CASE WHEN message.text_body='' THEN '[附件]' ELSE left(message.text_body,160) END AS value FROM im.messages message JOIN im.rooms room USING(room_id)
                    WHERE message.room_id=\(bind: room) AND message.message_id=\(bind: reply)
                      AND message.withdrawn_at IS NULL AND (\(forwardSourceVisibility(actorID: owner)))
                    """).first(decoding: Payload.self)?.value
            }
            let attachments = try await retainedAssets(room: room, message: message, sql: sql)
            let savedMS = try await sql.raw("SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint AS value").first(decoding: Counter.self)
            guard let savedMS else { throw FavoriteStoreError.corrupt }
            let snapshot = FavoriteSnapshot(id: id, source: source, senderName: body.sender, sourceName: body.title, text: body.text,
                entities: entities, attachments: attachments, messageTimeMS: Int64((body.sent.timeIntervalSince1970*1000).rounded()),
                savedAtMS: savedMS.value, mentions: mentions, replyPreview: replyPreview)
            let snapshotPayload = try RealtimeWirePrimitivesCodec.encode(favoriteSnapshot: snapshot).serializedDeterministicData()
            try await sql.raw("""
                INSERT INTO im.account_favorite_snapshots(account_id,favorite_id,saved_at_ms,payload)
                VALUES(\(bind: owner),\(bind: id),\(bind: snapshot.savedAtMS),\(bind: snapshotPayload))
                """).run()
            for (ordinal, asset) in attachments.enumerated() {
                guard let media = asset.mediaID.uuidValue else { throw FavoriteStoreError.corrupt }
                try await sql.raw("INSERT INTO im.account_favorite_assets(account_id,favorite_id,ordinal,media_id) VALUES(\(bind: owner),\(bind: id),\(bind: ordinal),\(bind: media))").run()
            }
            let sequence = try await append(owner, .init(id: id, snapshot: snapshot), sql)
            return (snapshot, sequence)
        }
        if let committedSequence {
            await wakePublisher.notifyCommitted(userID: account, highWatermark: committedSequence)
        }
        return snapshot
    }

    private func retainedAssets(room: UUID, message: UUID, sql: any SQLDatabase) async throws -> [FavoriteAttachment] {
        let refs = try await sql.raw("""
            SELECT media_id AS media FROM im.message_media_references WHERE message_id=\(bind: message) AND room_id=\(bind: room) ORDER BY ordinal
            """).all(decoding: MediaRef.self)
        let assets = try await sql.raw("""
            SELECT m.media_id AS media, c.display_name AS name, m.content_type AS mime, m.byte_count AS bytes
            FROM im.message_media_references ref JOIN im.media_objects m USING(media_id)
            JOIN im.resource_catalog c USING(media_id)
            JOIN im.resource_blob_placements p ON p.media_id=c.media_id AND p.generation=c.generation
            WHERE ref.message_id=\(bind: message) AND ref.room_id=\(bind: room) AND ref.revoked_at IS NULL
              AND c.home_kind='room' AND c.home_id=ref.room_id AND c.usage_kind='message_attachment'
              AND m.state='available' AND p.state='active'
            ORDER BY ref.ordinal FOR SHARE OF m, c, p
            """).all(decoding: Asset.self)
        guard refs.map(\.media) == assets.map(\.media) else { throw FavoriteStoreError.unavailable }
        return assets.map { .init(mediaID: MediaID(uuid: $0.media), name: $0.name, contentType: $0.mime, byteCount: $0.bytes) }
    }

    public func remove(account: UserID, id: UUID) async throws {
        guard let owner = account.uuidValue else { throw FavoriteStoreError.invalid }
        let committedSequence: UInt64? = try await database.transaction { db in
            let sql = try self.sql(db)
            try await lock(owner, id, sql)
            let row = try await sql.raw("""
                INSERT INTO im.account_favorite_snapshots(account_id,favorite_id) VALUES(\(bind: owner),\(bind: id))
                ON CONFLICT(account_id,favorite_id) DO UPDATE SET payload=NULL,saved_at_ms=NULL
                WHERE account_favorite_snapshots.payload IS NOT NULL RETURNING 1::bigint AS value
                """).first(decoding: Counter.self)
            guard row != nil else { return nil }
            try await sql.raw("DELETE FROM im.account_favorite_assets WHERE account_id=\(bind: owner) AND favorite_id=\(bind: id)").run()
            return try await append(owner, .init(id: id, snapshot: nil), sql)
        }
        if let committedSequence {
            await wakePublisher.notifyCommitted(userID: account, highWatermark: committedSequence)
        }
    }

    public func page(account: UserID, before: FavoriteCursor?, limit: Int) async throws -> FavoritePage {
        guard let owner = account.uuidValue, (1...100).contains(limit) else { throw FavoriteStoreError.invalid }
        let predicate: SQLQueryString = before.map { "AND (saved_at_ms,favorite_id)<(\(bind: $0.savedAtMS),\(bind: $0.id))" } ?? ""
        let rawRows = try await sql(database).raw("""
            WITH wm AS MATERIALIZED (
                SELECT COALESCE((SELECT next_sequence FROM im.user_sync_sequences WHERE user_id=\(bind: owner)),0) AS watermark
            ), q AS MATERIALIZED (
                SELECT payload, saved_at_ms, favorite_id
                FROM im.account_favorite_snapshots
                WHERE account_id=\(bind: owner) AND payload IS NOT NULL \(predicate)
                ORDER BY saved_at_ms DESC, favorite_id DESC
                LIMIT \(bind: limit + 1)
            )
            SELECT wm.watermark, q.payload
            FROM wm LEFT JOIN q ON TRUE
            ORDER BY q.saved_at_ms DESC NULLS LAST, q.favorite_id DESC NULLS LAST
            """).all(decoding: PageRow.self)
        guard let watermark = rawRows.first?.watermark else { throw FavoriteStoreError.corrupt }
        let rows = try rawRows.compactMap { row -> FavoriteSnapshot? in
            guard let payload = row.payload else { return nil }
            let wire = try IMFavoriteSnapshotPayload(serializedBytes: payload)
            return try RealtimeWirePrimitivesCodec.decode(favoriteSnapshot: wire)
        }
        let items = Array(rows.prefix(limit))
        let cursor = rows.count > limit ? items.last.map { FavoriteCursor(savedAtMS: $0.savedAtMS, id: $0.id) } : nil
        return .init(items: items, next: cursor, watermark: watermark)
    }

    private func append(_ owner: UUID, _ change: FavoriteSnapshotChange, _ sql: any SQLDatabase) async throws -> UInt64 {
        var wire = IMPersonalSyncPayload()
        wire.favoriteSnapshot = try RealtimeWirePrimitivesCodec.encode(favoriteChange: change)
        let syncPayloadData = try wire.serializedDeterministicData()
        guard syncPayloadData.count <= SnapshotProjectionV3Codec.maximumItemBytes else {
            throw FavoriteStoreError.tooLarge
        }
        let row = try await sql.raw("""
            WITH reserved AS (
                INSERT INTO im.user_sync_sequences(user_id,next_sequence) VALUES(\(bind: owner),1)
                ON CONFLICT(user_id) DO UPDATE SET next_sequence=user_sync_sequences.next_sequence+1
                WHERE user_sync_sequences.next_sequence < \(bind: Int64.max)
                RETURNING next_sequence
            ) INSERT INTO im.user_sync_log(user_id,user_sync_sequence,source_event_id,projection_kind,payload,created_at)
            SELECT \(bind: owner),next_sequence,\(bind: UUID()),'favorite_snapshot',\(bind: syncPayloadData),clock_timestamp() FROM reserved
            RETURNING user_sync_sequence AS value
            """).first(decoding: Counter.self)
        guard let row, row.value > 0 else { throw FavoriteStoreError.corrupt }
        return UInt64(row.value)
    }
    private struct Body: Decodable { let revision: Int64; let text, entities, title, sender: String; let sent: Date; let reply: UUID? }
    private struct Mention: Decodable { let target: UUID? }
    private struct Payload: Decodable { let value: String? }
    private struct BinaryPayload: Decodable { let value: Data? }
    private struct Counter: Decodable { let value: Int64 }
    private struct PageRow: Decodable { let watermark: Int64; let payload: Data? }
    private struct MediaRef: Decodable { let media: UUID }
    private struct Asset: Decodable { let media: UUID; let name, mime: String; let bytes: Int64 }
}
