import Foundation
import FluentKit
import IMV2Core
import IMV2ServerHTTP
import SQLKit
import Testing
@testable import IMV2ServerApplication
@testable import IMV2ServerContracts
@testable import IMV2ServerInfrastructure

extension PostgresV2RoomWriteStoreIntegrationTests {
    @Test("账号收藏可重复创建；丢失回执、删除先到和跨账号访问均不会破坏快照")
    func independentFavoriteSnapshots() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, _ in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let sender = try V2SendMessageService(store: V2PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
                store: PostgresV2RoomWriteStore(database: database), shardID: "room-a", epoch: 0),
                capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
            guard case .accepted(let message) = try await sender.send(.init(roomID: roomID, actorUserID: senderID,
                clientMessageID: .init(uuid: UUID()), text: "快照内容")) else { Issue.record("消息未提交"); return }
            let store = PostgresV2AccountFavoriteStore(database: database)
            let source = V2FavoriteSource(roomID: roomID, messageID: message.messageID, revision: 1)
            let viewer = UserID(uuid: memberTwoUUID), first = UUID(), second = UUID(), cancelled = UUID()
            try await sql.raw("INSERT INTO im_v2.room_member_nicknames(room_id,user_id,nickname,revision,updated_at) VALUES(\(bind: roomUUID),\(bind: senderUUID),'群内昵称',1,now())").run()
            async let one = store.create(account: viewer, id: first, source: source)
            async let retry = store.create(account: viewer, id: first, source: source)
            let (a,b) = try await (one, retry)
            #expect(a == b)
            #expect(a.text == "快照内容")
            #expect(a.sourceName == "集成测试群")
            #expect(a.senderName == "群内昵称")
            try await sql.raw("INSERT INTO im_v2.user_contact_aliases(owner_user_id,target_user_id,remark_name,revision,updated_at) VALUES(\(bind: memberTwoUUID),\(bind: senderUUID),'我的备注',1,now())").run()
            let edit = try V2MessageEditService(store: PostgresV2MessageEditStore(database: database),
                capacityProfile: forwardImportTestProfile(), maximumTextUTF8Bytes: 64, now: { now.addingTimeInterval(1) })
            guard case .edited = try await edit.edit(.init(roomID: roomID, actorUserID: senderID, operationID: .init(uuid: UUID()),
                messageID: message.messageID, expectedMessageRevision: 1, text: "修改后的内容")) else { Issue.record("编辑失败"); return }
            let revised = V2FavoriteSource(roomID: roomID, messageID: message.messageID, revision: 2)
            await #expect(throws: V2FavoriteStoreError.changed) { try await store.create(account: viewer, id: UUID(), source: source) }
            let c = try await store.create(account: viewer, id: second, source: revised)
            #expect(c.text == "修改后的内容")
            #expect(c.senderName == "我的备注")
            #expect(try await store.read(account: viewer, id: first).senderName == "群内昵称")
            #expect(try await store.read(account: viewer, id: first).text == "快照内容")
            let withdraw = try V2MessageWithdrawalService(store: PostgresV2MessageWithdrawalStore(database: database),
                capacityProfile: forwardImportTestProfile(), now: { now.addingTimeInterval(2) })
            guard case .withdrawn = try await withdraw.withdraw(.init(roomID: roomID, actorUserID: senderID, operationID: .init(uuid: UUID()),
                messageID: message.messageID, expectedMessageRevision: 2)) else { Issue.record("撤回失败"); return }
            #expect(c.id != a.id)
            let page = try await store.page(account: viewer, before: nil, limit: 1)
            let next = try #require(page.next)
            let last = try await store.page(account: viewer, before: next, limit: 1)
            #expect(Set((page.items + last.items).map(\.id)) == [first, second])
            #expect(last.next == nil)
            #expect(try await store.page(account: senderID, before: nil, limit: 50).items.isEmpty)
            await #expect(throws: V2FavoriteStoreError.unavailable) { try await store.read(account: senderID, id: first) }
            await #expect(throws: V2FavoriteStoreError.changed) { try await store.create(account: viewer, id: first,
                source: .init(roomID: roomID, messageID: message.messageID, revision: 2)) }
            try await store.remove(account: viewer, id: cancelled)
            await #expect(throws: V2FavoriteStoreError.deleted) { try await store.create(account: viewer, id: cancelled, source: source) }
            try await sql.raw("UPDATE im_v2.room_memberships SET left_revision=joined_revision WHERE room_id=\(bind: roomUUID) AND user_id=\(bind: memberTwoUUID)").run()
            await #expect(throws: V2FavoriteStoreError.unavailable) { try await store.create(account: viewer, id: UUID(), source: source) }
            #expect(try await store.create(account: viewer, id: first, source: source) == a)
            try await store.remove(account: viewer, id: first)
            try await store.remove(account: viewer, id: first)
            #expect(try await store.read(account: viewer, id: second) == c)
            await #expect(throws: V2FavoriteStoreError.deleted) { try await store.create(account: viewer, id: first, source: source) }
            #expect(try await sql.raw("SELECT count(*) AS value FROM im_v2.user_sync_log WHERE user_id=\(bind: memberTwoUUID) AND projection_kind='favorite_snapshot'").first(decoding: CountRow.self)?.value == 4)
        }
    }
    @Test("收藏原件在退出来源会话后可下载，删去最后一份后拒绝新的和待兑换的下载授权")
    func favoriteAssetOwnership() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, _ in
            let now = Date(timeIntervalSince1970: 1_750_000_000)
            let root = FileManager.default.temporaryDirectory.appending(path: "favorite-file-\(UUID())", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: root) }
            let resources = try ConcurrentMediaResourceFixture(root: root, now: { now })
            let media = MediaID(uuid: UUID()), owner = UserID(uuid: memberTwoUUID), other = UserID(uuid: memberThreeUUID)
            let device = DeviceID(uuid: UUID()), otherDevice = DeviceID(uuid: UUID())
            for (user, dev) in [(memberTwoUUID, device), (memberThreeUUID, otherDevice)] {
                try await sql.raw("INSERT INTO im_v2.auth_devices(user_id,device_id,created_at,last_active_at) VALUES(\(bind: user),\(bind: dev.uuidValue!),\(bind: now),\(bind: now))").run()
            }
            let bytes = Data([0, 31, 127, 128, 255]) + Data("收藏附件".utf8)
            let source = try await seedFavoriteFile(media: media, bytes: bytes, resources: resources, sql: sql, database: database, now: now)
            let store = PostgresV2AccountFavoriteStore(database: database)
            let a = try await store.create(account: owner, id: UUID(), source: source)
            let b = try await store.create(account: owner, id: UUID(), source: source)
            #expect(a.attachments.map(\.mediaID) == [media] && b.attachments == a.attachments)
            try await sql.raw("DELETE FROM im_v2.message_media_references WHERE media_id=\(bind: media.uuidValue!)").run()
            try await sql.raw("UPDATE im_v2.room_memberships SET left_revision=joined_revision WHERE room_id=\(bind: roomUUID) AND user_id=\(bind: memberTwoUUID)").run()
            try await store.remove(account: owner, id: a.id)
            let retention = PostgresV2MediaRetentionStore(database: database), gcTime = now.addingTimeInterval(1_000)
            #expect(try await retention.expireEligibleMedia(now: gcTime, withdrawnRetention: 1, limit: 10) == 0)
            let grants = V2MediaService(store: PostgresV2MediaStore(database: database), now: { now })
            let exchange = try V2MediaProviderSessionService(store: PostgresV2MediaDownloadSessionStore(database: database),
                provider: resources.provider(database: database), now: { now })
            let edge = V2MediaEdgeHTTPHandler(edge: V2MediaEdgeDownloadService(media: grants, providerSessions: exchange))
            let file = try await edge.downloadTarget(actorUserID: owner, deviceID: device, rawMediaID: media.rawValue)
            #expect(file.plan.expectedByteCount == Int64(bytes.count))
            #expect(try await resources.bytes(at: file.plan.url) == bytes)
            await #expect(throws: V2MediaStoreError.downloadNotAuthorized) {
                try await edge.downloadTarget(actorUserID: other, deviceID: otherDevice, rawMediaID: media.rawValue)
            }
            // Keep the clock fixed so that refusal below can only come from releasing the last reference.
            let outstanding = try await grants.requestDownload(actorUserID: owner, deviceID: device, mediaID: media)
            try await store.remove(account: owner, id: b.id)
            await #expect(throws: V2MediaDownloadSessionStoreError.sessionUnavailable) {
                try await exchange.exchangeDownload(actorUserID: owner, deviceID: device, downloadSessionID: outstanding.downloadSessionID)
            }
            await #expect(throws: V2MediaStoreError.downloadNotAuthorized) {
                try await edge.downloadTarget(actorUserID: owner, deviceID: device, rawMediaID: media.rawValue)
            }
            #expect(try await retention.expireEligibleMedia(now: gcTime, withdrawnRetention: 1, limit: 10) == 1)
        }
    }

    @Test("账号逻辑删除清除本账号快照、删除标记及附件引用，其他账号的同 ID 收藏保留")
    func deletedAccountReleasesFavorites() async throws {
        try await withForwardOwnerDatabases(mode: .standard) { database, _, sql, _, _ in
            let now = Date(timeIntervalSince1970: 1_750_000_000), root = FileManager.default.temporaryDirectory.appending(path: "favorite-cleanup-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let resource = try ConcurrentMediaResourceFixture(root: root, now: { now }), media = MediaID(uuid: UUID())
            let source = try await seedFavoriteFile(media: media, bytes: Data([7]), resources: resource, sql: sql, database: database, now: now)
            let store = PostgresV2AccountFavoriteStore(database: database), sharedID = UUID()
            let owner = UserID(uuid: memberTwoUUID), other = UserID(uuid: memberThreeUUID)
            _ = try await store.create(account: owner, id: sharedID, source: source)
            _ = try await store.create(account: owner, id: UUID(), source: source)
            try await store.remove(account: owner, id: UUID())
            let retained = try await store.create(account: other, id: sharedID, source: source)
            func counts(_ account: UUID) async throws -> [Int64] {
                struct Counts: Decodable { let snaps: Int64; let assets: Int64 }
                let row = try #require(try await sql.raw("""
                    SELECT (SELECT count(*) FROM im_v2.account_favorite_snapshots WHERE account_id=\(bind: account)) AS snaps,
                           (SELECT count(*) FROM im_v2.account_favorite_assets WHERE account_id=\(bind: account)) AS assets
                    """).first(decoding: Counts.self))
                return [row.snaps, row.assets]
            }
            #expect(try await counts(memberTwoUUID) == [3,2])
            try await sql.raw("UPDATE im_v2.public_user_profiles SET state='deleted' WHERE user_id=\(bind: memberTwoUUID)").run()
            #expect(try await counts(memberTwoUUID) == [0,0])
            #expect(try await counts(memberThreeUUID) == [1,1])
            #expect(try await store.read(account: other, id: sharedID) == retained)
        }
    }

    private func seedFavoriteFile(media: MediaID, bytes: Data, resources: ConcurrentMediaResourceFixture,
                                 sql: any SQLDatabase, database: any Database, now: Date) async throws -> V2FavoriteSource {
        let uuid = try #require(media.uuidValue)
        try await sql.raw("""
            INSERT INTO im_v2.media_objects(media_id,owner_user_id,content_type,byte_count,state,upload_session_id,expires_at,state_updated_at,created_at)
            VALUES(\(bind: uuid),\(bind: senderUUID),'application/octet-stream',\(bind: Int64(bytes.count)),'available',
                   \(bind: UUID()),\(bind: now.addingTimeInterval(600)),\(bind: now),\(bind: now))
            """).run()
        try await resources.seedPlacement(mediaID: uuid, roomID: roomID, bytes: bytes, sql: sql, now: now)
        let service = try V2SendMessageService(store: V2PolicyAuthorizedTestWriteStore(database: database, controlDatabase: database,
            store: PostgresV2RoomWriteStore(database: database), shardID: "room-a", epoch: 0),
            capacityProfile: forwardImportTestProfile(), limits: .init(maxUTF8Bytes: 64), now: { now })
        guard case .accepted(let message) = try await service.send(.init(roomID: roomID, actorUserID: senderID,
            clientMessageID: .init(uuid: UUID()), text: "收藏附件", media: [.init(mediaID: media)]))
        else { throw V2RoomWriteStoreError.corruptPersistenceState }
        return V2FavoriteSource(roomID: roomID, messageID: message.messageID, revision: 1)
    }
}
