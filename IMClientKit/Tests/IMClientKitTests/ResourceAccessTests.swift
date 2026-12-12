import Foundation
import GRDB
import IMCore
import IMRealtimeProtocol
@testable import IMClientKit
@testable import IMClientRuntime
@testable import IMClientNetwork
@testable import IMClientApple
import Testing

struct ResourceAccessTests {
    private func fixture() throws -> (GRDBLocalSyncStore, URL, RoomID, RoomResourcePage) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("resource-access-\(UUID())")
        let store = try GRDBLocalSyncStore(databaseURL: directory.appendingPathComponent("IM.sqlite"), installationBinding: .init(value: UUID()), userID: .init(uuid: UUID()))
        let room = RoomID(uuid: UUID()), media = MediaID(uuid: UUID())
        let item = try RoomResourceItem(messageID: .init(uuid: UUID()), messageRevision: 1,
            position: .init(roomSequence: 9, ordinal: 0, mediaID: media), createdAt: 1000,
            descriptor: .init(key: .init(home: .room(room), mediaID: media), revision: 1,
                displayName: .init("private.jpg"), contentType: "image/jpeg", byteCount: 32,
                checksum: .init(value: String(repeating: "a", count: 64)), state: .ready))
        return (store,directory,room,try .init(items: [item], snapshotUpperRoomSequence: 10, nextCursor: nil))
    }

    @Test func publishedFilesNeedVisibleSourceAndExactRendition() async throws {
        let (store,directory,room,page) = try fixture()
        let item = try #require(page.items.first), resource = item.descriptor, media = resource.key.mediaID
        let location = MediaMessageLocation(roomID: room, messageID: item.messageID)
        let other = MediaMessageLocation(roomID: room, messageID: .init(uuid: UUID()))
        let journal = await store.resourceFileJournal()
        let original = LocalResourceFileID(), preview = LocalResourceFileID()
        let checksum = try #require(resource.checksum)
        let variant = try ResourceVariantDescriptor(key: .init(resource: resource.key,
            rendition: .derived(id: .init(uuid: UUID()), version: .init(1))),
            checksum: .init(value: String(repeating: "b", count: 64)), byteCount: 8)
        let family = ResourceFileJournal.previewFamily(mediaID: media, roomID: room, size: .large)
        try await store.indexResource(resource, reference: .message(location, ordinal: 0), businessRevision: 1)
        try journal.beginPublication(id: original, checksum: checksum, bytes: resource.byteCount,
            retention: .cache, publicationClass: .cache, policy: .testBounded(1_048_576), now: Date())
        #expect(try journal.localMessageFile(mediaID: media, message: location) == nil)
        try journal.finishPublication(original, allocatedBytes: resource.byteCount)
        try journal.beginPublication(id: preview, checksum: variant.checksum, bytes: variant.byteCount,
            retention: .cache, publicationClass: .cache, policy: .testBounded(1_048_576), now: Date())
        try journal.finishPublication(preview, allocatedBytes: variant.byteCount)
        _ = try journal.bindCache(identity: "\(family):\(variant.checksum.value):8", family: family,
            mediaID: media, fileID: preview, variant: variant)
        #expect(try journal.localMessageFile(mediaID: media, message: location)?.id == original)
        #expect(try journal.localMessageFile(mediaID: media, message: location, size: .large)?.id == preview)
        #expect(try journal.localMessageFile(mediaID: media, message: location, size: .thumbnail) == nil)
        try journal.requireMessageAccess(other, mediaID: media)
        #expect(throws: ResourceStorageError.unavailable) { try journal.requireMessageAccess(other, mediaID: media, requireVisible: true) }
        #expect(try journal.localMessageFile(mediaID: media, message: other) == nil)
        #expect(try journal.localMessageFile(mediaID: media, message: other, size: .large) == nil)
        try await store.indexResource(resource, reference: .message(other, ordinal: 0), businessRevision: 1)
        try await store.revokeResourceReference(.message(location, ordinal: 0), businessRevision: 2)
        #expect(throws: ResourceStorageError.unavailable) { try journal.requireMessageAccess(location, mediaID: media) }
        #expect(throws: ResourceStorageError.unavailable) { try journal.localMessageFile(mediaID: media, message: location, size: .large) }
        #expect(try journal.localMessageFile(mediaID: media, message: other, size: .large)?.id == preview)
        let rejected = try ResourceDescriptor(key: resource.key, revision: 2, displayName: resource.displayName,
            contentType: resource.contentType, byteCount: resource.byteCount, checksum: checksum, state: .rejected)
        try await store.indexResource(rejected, reference: .message(other, ordinal: 0), businessRevision: 2)
        #expect(throws: ResourceStorageError.unavailable) { try journal.requireMessageAccess(other, mediaID: media) }
        #expect(throws: ResourceStorageError.unavailable) { try journal.localMessageFile(mediaID: media, message: other) }
        try await store.close(); try FileManager.default.removeItem(at: directory)
    }

    @Test func liveProjectionAllowsLocalReadBeforeIndexingUnlessItsOrdinalWasRevoked() async throws {
        let (store,directory,room,page) = try fixture()
        let item = try #require(page.items.first), media = item.descriptor.key.mediaID
        let location = MediaMessageLocation(roomID: room, messageID: .init(uuid: UUID()))
        let journal = await store.resourceFileJournal(), file = LocalResourceFileID()
        let checksum = try #require(item.descriptor.checksum)
        try await store.indexResource(item.descriptor, reference: .message(.init(roomID: room, messageID: item.messageID), ordinal: 0), businessRevision: 1)
        try journal.beginPublication(id: file, checksum: checksum, bytes: 32, retention: .cache,
            publicationClass: .cache, policy: .testBounded(1_048_576), now: Date())
        try journal.finishPublication(file, allocatedBytes: 32)
        try await store.databasePool.write { db in
            try db.execute(sql: """
                INSERT INTO message_projections(message_id,source_event_id,room_id,room_sequence,message_revision,sender_user_id,text_body,media_ids,server_created_at)
                VALUES(?,?,?,1,1,?,'',?,1)
                """, arguments: [location.messageID.rawValue,UUID().uuidString,room.rawValue,UUID().uuidString,
                    try GRDBLocalSyncStore.encodeMedia([.init(mediaID: media)])])
        }
        try await store.revokeResourceReference(.message(location, ordinal: 1), businessRevision: 2)
        #expect(try journal.localMessageFile(mediaID: media, message: location)?.id == file)
        try await store.revokeResourceReference(.message(location, ordinal: 0), businessRevision: 2)
        #expect(throws: ResourceStorageError.unavailable) { try journal.localMessageFile(mediaID: media, message: location) }
        try await store.close(); try FileManager.default.removeItem(at: directory)
    }

    @Test func savedSnapshotSurvivesSourceWithdrawalButNotExplicitMediaRejection() async throws {
        let (store,directory,room,page) = try fixture()
        let item = try #require(page.items.first), resource = item.descriptor, media = resource.key.mediaID
        let journal = await store.resourceFileJournal(), id = UUID(), file = LocalResourceFileID()
        let location = MediaMessageLocation(roomID: room, messageID: item.messageID)
        let snapshot = FavoriteSnapshot(id: id, source: .init(roomID: room, messageID: item.messageID, revision: 1),
            senderName: "Sender", sourceName: "Room", text: "", entities: [],
            attachments: [.init(mediaID: media, name: resource.displayName.value, contentType: resource.contentType,
                byteCount: resource.byteCount)], messageTimeMS: 1, savedAtMS: 2)
        let payload = try RealtimeWirePrimitivesCodec.encode(favoriteSnapshot: snapshot).serializedDeterministicData()
        try await store.databasePool.write { db in
            try db.execute(sql: "INSERT INTO favorite_snapshots(id,saved_ms,payload) VALUES(?,2,?)", arguments: [id.uuidString,payload])
        }
        let checksum = try #require(resource.checksum)
        let family = ResourceFileJournal.favoriteFamily(mediaID: media, favoriteID: id)
        try journal.beginPublication(id: file, checksum: checksum, bytes: resource.byteCount, retention: .cache,
            publicationClass: .cache, policy: .testBounded(1_048_576), now: Date())
        try journal.finishPublication(file, allocatedBytes: resource.byteCount)
        _ = try journal.bindCache(identity: "\(family):\(checksum.value):32", family: family, mediaID: media, fileID: file)
        try await store.indexResource(resource, reference: .message(location, ordinal: 0), businessRevision: 1)
        try await store.revokeResourceReference(.message(location, ordinal: 0), businessRevision: 2)
        #expect(try journal.localFavoriteFile(mediaID: media, favoriteID: id)?.id == file)
        let rejected = try ResourceDescriptor(key: resource.key, revision: 2, displayName: resource.displayName,
            contentType: resource.contentType, byteCount: resource.byteCount, checksum: checksum, state: .rejected)
        let other = MediaMessageLocation(roomID: room, messageID: .init(uuid: UUID()))
        try await store.indexResource(rejected, reference: .message(other, ordinal: 0), businessRevision: 1)
        #expect(throws: ResourceStorageError.unavailable) { try journal.requireFavoriteAccess(id, mediaID: media) }
        #expect(throws: ResourceStorageError.unavailable) { try journal.localFavoriteFile(mediaID: media, favoriteID: id) }
        try await store.close(); try FileManager.default.removeItem(at: directory)
    }

    @Test func membershipChangeRejectsInflightPageAndHidesExistingMetadata() async throws {
        let (store,directory,room,page) = try fixture()
        let first = try await store.beginResourceDirectoryScan(roomID: room, query: .init())
        try await store.applyResourceDirectoryPage(page, to: first)
        #expect(try await store.resourceDirectory().entries.count == 1)
        let pending = try await store.beginResourceDirectoryScan(roomID: room, query: .init())
        try await store.databasePool.write { db in
            try db.execute(sql: "INSERT INTO room_membership_states(room_id,membership_revision,source_event_id,is_member) VALUES(?,1,?,0)", arguments: [room.rawValue,UUID().uuidString])
        }
        #expect(try await store.resourceDirectory().entries.isEmpty)
        #expect(try await store.resourceDirectoryScan(roomID: room) == nil)
        await #expect(throws: ResourceStorageError.conflict) { try await store.applyResourceDirectoryPage(page, to: pending) }
        let item = try #require(page.items.first)
        try await store.indexResource(item.descriptor, reference: .message(.init(roomID: room, messageID: item.messageID), ordinal: 0), businessRevision: 2)
        #expect(try await store.resourceDirectory().entries.isEmpty)
        try await store.close(); try FileManager.default.removeItem(at: directory)
    }

    @Test func denialInvalidatesOtherFiltersAndFreshAuthorityCanRestoreDirectory() async throws {
        let (store,directory,room,page) = try fixture()
        let first = try await store.beginResourceDirectoryScan(roomID: room, query: .init())
        try await store.applyResourceDirectoryPage(page, to: first)
        let old = try await store.beginResourceDirectoryScan(roomID: room, query: .init(category: .image))
        let denied = try await store.beginResourceDirectoryScan(roomID: room, query: .init())
        try await store.denyResourceDirectory(scan: denied)
        #expect(try await store.resourceDirectory().entries.isEmpty)
        await #expect(throws: ResourceStorageError.conflict) { try await store.applyResourceDirectoryPage(page, to: old) }
        let fresh = try await store.beginResourceDirectoryScan(roomID: room, query: .init())
        try await store.applyResourceDirectoryPage(page, to: fresh)
        #expect(try await store.resourceDirectory().entries.count == 1)
        try await store.close(); try FileManager.default.removeItem(at: directory)
    }

    @Test func snapshotActivationRotatesAccessAndRestoresTriggersOnTheNewLiveBank() async throws {
        let (store,directory,room,page) = try fixture()
        let prior = try await store.beginResourceDirectoryScan(roomID: room, query: .init())
        let reset = try ClientResetRequired(snapshotID: .init(uuid: UUID()), generation: 2, baseSequence: 10, expiresAt: .distantFuture)
        let fixture = try makeSnapshotFixture(reset: reset, pages: [])
        try await store.beginReset(reset)
        try await store.beginSnapshotImport(fixture.manifest, initialDigest: SnapshotV3Digest.initial(baseSequence: 10, capabilityProfile: "base"))
        try await store.prepareSnapshotActivation(fixture.manifest)
        try await store.activateAcknowledgedSnapshot(fixture.manifest)
        await #expect(throws: ResourceStorageError.conflict) { try await store.applyResourceDirectoryPage(page, to: prior) }
        let after = try await store.beginResourceDirectoryScan(roomID: room, query: .init())
        try await store.databasePool.write { db in
            try db.execute(sql: "INSERT INTO room_membership_states(room_id,membership_revision,source_event_id,is_member) VALUES(?,1,?,0)", arguments: [room.rawValue,UUID().uuidString])
        }
        await #expect(throws: ResourceStorageError.conflict) { try await store.applyResourceDirectoryPage(page, to: after) }
        #expect(try await store.resourceDirectory().entries.isEmpty)
        try await store.close(); try FileManager.default.removeItem(at: directory)
    }
}
