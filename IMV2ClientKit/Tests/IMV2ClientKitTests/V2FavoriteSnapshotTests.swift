import Foundation
import GRDB
import IMV2Core
import Testing

@testable import IMV2ClientRuntime

@Suite("Account favorite snapshots", .timeLimit(.minutes(1)))
struct V2FavoriteSnapshotTests {
  private let source = V2FavoriteSource(
    roomID: RoomID(uuid: UUID()), messageID: MessageID(uuid: UUID()), revision: 1)
  private struct DatabaseFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: "favorites-\(UUID())")
    let binding = V2LocalInstallationBinding(value: UUID())
    let user = UserID(uuid: UUID())
    func open() throws -> GRDBV2LocalSyncStore {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      return try .init(
        databaseURL: root.appendingPathComponent("account.sqlite"), installationBinding: binding,
        userID: user)
    }
  }
  private func seed(_ store: GRDBV2LocalSyncStore) async throws {
    let source = source
    try await store.databasePool.write { db in
      try db.execute(
        sql:
          "INSERT INTO v2_room_profile_projections(room_id,source_event_id,title,owner_user_id,capacity_class,created_at) VALUES(?,?,'Room','sender','standard',1)",
        arguments: [source.roomID.rawValue, UUID().uuidString])
      try db.execute(
        sql:
          "INSERT INTO v2_message_projections(message_id,source_event_id,room_id,room_sequence,timeline_sequence,message_revision,sender_user_id,text_body,server_created_at) VALUES(?,?,?,1,1,1,'sender','A',1)",
        arguments: [source.messageID.rawValue, UUID().uuidString, source.roomID.rawValue])
    }
  }
  private func apply(
    _ change: V2FavoriteSnapshotChange, seq: UInt64, to store: GRDBV2LocalSyncStore
  ) async throws {
    _ = try await store.apply(
      .init(
        generation: 1,
        records: [
          .init(
            sequence: seq, sourceEventID: .init(uuid: UUID()), projectionKind: "favorite_snapshot",
            payload: JSONEncoder().encode(change))
        ],
        nextSyncToken: .init("t-\(seq)"), receipt: .init("r-\(seq)"), hasMore: false,
        capabilityProfile: "base"))
  }
  @Test func duplicateClicksFreezeDifferentVersionsAndRemainAfterChatRemoval() async throws {
    let f = DatabaseFixture()
    let store = try f.open()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try await seed(store)
    let a = try await store.enqueueFavorite(source, now: .init(timeIntervalSince1970: 2))
    let b = try await store.enqueueFavorite(source, now: .init(timeIntervalSince1970: 2))
    #expect(a != b)
    try await store.databasePool.write {
      try $0.execute(sql: "UPDATE v2_message_projections SET message_revision=2,text_body='B'")
    }
    await #expect(throws: (any Error).self) { try await store.enqueueFavorite(source) }
    let c = try await store.enqueueFavorite(
      .init(roomID: source.roomID, messageID: source.messageID, revision: 2),
      now: .init(timeIntervalSince1970: 3))
    let first = try await store.favoritePage(limit: 2)
    #expect(first.items.map(\.snapshot.text) == ["B", "A"])
    let next = try await store.favoritePage(before: #require(first.next), limit: 2)
    #expect(next.items.map(\.snapshot.text) == ["A"])
    #expect(Set((first.items + next.items).map(\.snapshot.id)) == [a, b, c])
    while let work = try await store.claimFavorite() {
      let local = try #require(try await store.favorite(id: work.id))
      try await store.settleFavorite(work, value: local.snapshot)
    }
    try await store.databasePool.write {
      try $0.execute(
        sql: "DELETE FROM v2_message_projections; DELETE FROM v2_room_profile_projections")
    }
    #expect(try await store.favorite(id: a)?.snapshot.text == "A")
    try await store.enqueueFavoriteDelete(a)
    #expect(try await store.favorite(id: a) == nil)
    #expect(try await store.favorite(id: b)?.state == .saved)
    #expect(try await store.favorite(id: c)?.snapshot.text == "B")
    try await store.close()
  }
  @Test func interruptedCreateRetainsIdentityAndDeleteWinsOverLateResults() async throws {
    let f = DatabaseFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let first = try f.open()
    try await seed(first)
    let discarded = try await first.enqueueFavorite(source)
    try await first.enqueueFavoriteDelete(discarded)
    #expect(try await first.claimFavorite() == nil)
    let id = try await first.enqueueFavorite(source)
    let original = try #require(try await first.favorite(id: id)).snapshot
    #expect(try await first.claimFavorite()?.id == id)
    try await first.close()
    let store = try f.open()
    let retry = try #require(try await store.claimFavorite())
    #expect(retry.id == id && retry.source == source)
    try await store.enqueueFavoriteDelete(id)
    // A remote creation followed by a late PUT reply must not reveal the deleted item.
    try await apply(.init(id: id, snapshot: original), seq: 1, to: store)
    try await store.settleFavorite(retry, value: original)
    #expect(try await store.favorite(id: id) == nil)
    let deletion = try #require(try await store.claimFavorite())
    #expect(deletion.id == id && deletion.source == nil)
    try await apply(.init(id: id, snapshot: nil), seq: 2, to: store)
    try await store.settleFavorite(deletion, value: nil)
    try await store.settleFavorite(retry, value: original)
    try await apply(.init(id: id, snapshot: original), seq: 3, to: store)
    #expect(try await store.claimFavorite() == nil)
    #expect(try await store.favoritePage().items.isEmpty)
    try await store.close()
  }
  @Test func changedSourceTerminatesWithoutSavingAnotherRevision() async throws {
    let f = DatabaseFixture()
    let store = try f.open()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try await seed(store)
    let service = V2FavoriteSnapshotService(store: store, client: ChangedSource())
    let id = try await service.create(
      roomID: source.roomID, messageID: source.messageID, revision: 1)
    try await service.flushNext()
    let item = try #require(try await store.favorite(id: id))
    #expect(item.state == .failed && item.snapshot.text == "A")
    #expect(try await store.nextFavoriteAttempt() == nil)
    try await service.delete(id: id)
    #expect(try await store.favorite(id: id) == nil)
    try await store.close()
  }
  @Test func workerWakesForOfflineClicksAndIsCancelledWithTheSession() async throws {
    let f = DatabaseFixture(), store = try f.open()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try await seed(store)
    let service = V2FavoriteSnapshotService(store: store, client: ChangedSource())
    var updates = await store.favoriteChanges().makeAsyncIterator()
    let worker = Task { await service.run() }
    defer { worker.cancel() }
    let id = try await service.create(roomID: source.roomID, messageID: source.messageID, revision: source.revision)
    while try await updates.next() != nil {
      if try await store.favorite(id: id)?.state == .failed { break }
    }
    #expect(try await store.favorite(id: id)?.state == .failed)
    worker.cancel(); await worker.value
    try await store.close()
  }

  @Test func upgradingRetiresOnlyOldFavoritesAndRequestsAnAccountReset() async throws {
    let f = DatabaseFixture(), first = try f.open()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try await seed(first)
    try await first.databasePool.write { db in
      try db.execute(sql: """
        DROP TABLE v2_favorite_snapshots;
        DROP TABLE v2_favorite_pending;
        DELETE FROM grdb_migrations WHERE identifier='independentFavoriteSnapshots';
        CREATE TABLE v2_message_favorites(message_id TEXT PRIMARY KEY);
        INSERT INTO v2_message_favorites VALUES('discard');
        INSERT INTO v2_conversation_states VALUES('retained',1,0,0,1,1);
        """)
    }
    try await first.close()
    let upgraded = try f.open()
    #expect(try await upgraded.requiresSnapshotRebuild())
    #expect(try await upgraded.favoritePage().items.isEmpty)
    #expect(try await upgraded.conversationState(roomID: .init("retained"))?.isPinned == true)
    #expect(try await upgraded.messages(in: source.roomID).count == 1)
    try await upgraded.close()
  }
  private struct ChangedSource: V2FavoriteSnapshotClient {
    func create(id: UUID, source: V2FavoriteSource) async throws -> V2FavoriteSnapshot {
      throw V2FavoriteSnapshotError.unavailableSource
    }
    func delete(id: UUID) async throws {}
  }
}
