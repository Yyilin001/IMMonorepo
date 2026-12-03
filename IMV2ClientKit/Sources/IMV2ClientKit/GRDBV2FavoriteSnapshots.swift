import Foundation
import GRDB
import IMV2Core

public enum V2FavoriteSyncState: String, Sendable { case pending, saved, failed }
public struct V2LocalFavorite: Sendable {
  public let snapshot: V2FavoriteSnapshot
  public let state: V2FavoriteSyncState
}
public struct V2LocalFavoritePage: Sendable {
  public let items: [V2LocalFavorite]
  public let next: V2FavoriteCursor?
}

struct FavoriteWork: Sendable {
  let id: UUID
  let source: V2FavoriteSource?
  let attempt: Int
}

extension GRDBV2LocalSyncStore {
  static let favoriteSchemaSQL = """
    CREATE TABLE v2_favorite_snapshots (
        id TEXT PRIMARY KEY, saved_ms INTEGER NOT NULL, payload BLOB
    );
    CREATE INDEX v2_favorite_snapshots_page ON v2_favorite_snapshots(saved_ms DESC,id DESC) WHERE payload IS NOT NULL;
    CREATE TABLE v2_favorite_pending (
        id TEXT PRIMARY KEY, action TEXT NOT NULL CHECK(action IN ('create','delete','failed')),
        saved_ms INTEGER NOT NULL, preview BLOB, attempted INTEGER NOT NULL DEFAULT 0,
        attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL DEFAULT 0
    );
    CREATE INDEX v2_favorite_pending_due ON v2_favorite_pending(next_attempt) WHERE action != 'failed';
    """
  private static let favoriteViewSQL = """
    SELECT id,saved_ms,payload,'saved' AS state FROM v2_favorite_snapshots AS f
     WHERE payload IS NOT NULL AND NOT EXISTS(SELECT 1 FROM v2_favorite_pending p WHERE p.id=f.id)
    UNION ALL SELECT id,saved_ms,preview AS payload, CASE action WHEN 'failed' THEN 'failed' ELSE 'pending' END AS state
     FROM v2_favorite_pending WHERE action IN ('create','failed')
    """

  public func favoritePage(before: V2FavoriteCursor? = nil, limit: Int = 50) throws
    -> V2LocalFavoritePage
  {
    guard (1...100).contains(limit) else { throw V2ClientProjectionError.invalidMessagePayload }
    return try databasePool.read { db in
      var args: StatementArguments = []
      var condition = ""
      if let before {
        condition = " WHERE (saved_ms,id)<(?,?)"
        args += [before.savedAtMS, before.id.uuidString]
      }
      args += [limit + 1]
      let rows = try Row.fetchAll(
        db,
        sql: "SELECT * FROM (" + Self.favoriteViewSQL + ")" + condition
          + " ORDER BY saved_ms DESC,id DESC LIMIT ?", arguments: args)
      let items = try rows.prefix(limit).map(Self.decodeFavorite)
      let next =
        rows.count > limit
        ? items.last.map { V2FavoriteCursor(savedAtMS: $0.snapshot.savedAtMS, id: $0.snapshot.id) }
        : nil
      return .init(items: items, next: next)
    }
  }

  public func favorite(id: UUID) throws -> V2LocalFavorite? {
    try databasePool.read { db in
      try Row.fetchOne(
        db, sql: "SELECT * FROM (" + Self.favoriteViewSQL + ") WHERE id=?",
        arguments: [id.uuidString]
      ).map(Self.decodeFavorite)
    }
  }

  private static func decodeFavorite(_ row: Row) throws -> V2LocalFavorite {
    guard let state = V2FavoriteSyncState(rawValue: row["state"]) else {
      throw V2ClientProjectionError.invalidMessagePayload
    }
    return try .init(
      snapshot: JSONDecoder().decode(V2FavoriteSnapshot.self, from: row["payload"]), state: state)
  }

  public func favoriteChanges() -> AsyncThrowingStream<Void, any Error> {
    let pool = databasePool
    return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
      let task = Task {
        do {
          let observation = ValueObservation.tracking { db in
            // Bank activation replaces tables with schema renames and updates the snapshot generation.
            _ = try Row.fetchOne(db, sql: "SELECT generation FROM v2_snapshots LIMIT 1")
            _ = try Row.fetchOne(
              db, sql: "SELECT payload,saved_ms FROM v2_favorite_snapshots LIMIT 1")
            _ = try Row.fetchOne(
              db, sql: "SELECT preview,action,next_attempt FROM v2_favorite_pending LIMIT 1")
          }
          for try await _ in observation.values(in: pool) { continuation.yield(()) }
          continuation.finish()
        } catch { continuation.finish(throwing: error) }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  func enqueueFavorite(_ source: V2FavoriteSource, now: Date = Date()) throws -> UUID {
    try databasePool.write { db in
      guard try Self.roomAllowsLocalRead(roomID: source.roomID, db: db),
        let row = try Row.fetchOne(
          db,
          sql:
            "SELECT * FROM v2_message_projections WHERE room_id=? AND message_id=? AND is_withdrawn=0",
          arguments: [source.roomID.rawValue, source.messageID.rawValue])
      else { throw V2ClientProjectionError.invalidMessagePayload }
      let message = try Self.decodeMessageProjection(row)
      guard message.messageRevision == source.revision else {
        throw V2ClientProjectionError.invalidMessagePayload
      }
      let id = UUID()
      let saved = Int64(now.timeIntervalSince1970 * 1000)
      let title = try String.fetchOne(
        db, sql: "SELECT title FROM v2_room_profile_projections WHERE room_id=?",
        arguments: [source.roomID.rawValue])
      let directName = try String.fetchOne(
        db,
        sql:
          "SELECT display_name FROM v2_direct_room_profile_projections WHERE room_id=? UNION ALL SELECT display_name FROM v2_direct_room_identities WHERE room_id=? LIMIT 1",
        arguments: [source.roomID.rawValue, source.roomID.rawValue])
      let senderName = try String.fetchOne(
        db, sql: "SELECT display_name FROM v2_profile_views WHERE user_id=? AND state='active'",
        arguments: [message.senderUserID.rawValue])
      let replyPreview = try message.replyTo.flatMap { ref in
        try String.fetchOne(
          db,
          sql:
            "SELECT CASE WHEN text_body='' THEN '[附件]' ELSE substr(text_body,1,160) END FROM v2_message_projections WHERE room_id=? AND message_id=? AND is_withdrawn=0",
          arguments: [source.roomID.rawValue, ref.messageID.rawValue])
      }
      let preview = V2FavoriteSnapshot(
        id: id, source: source, senderName: senderName ?? message.senderUserID.rawValue,
        sourceName: title ?? directName ?? "会话", text: message.text, entities: message.entities,
        attachments: message.mediaPresentations.map {
          .init(
            mediaID: $0.mediaID, name: $0.resourceDescriptor?.displayName.value ?? "附件",
            contentType: $0.contentType, byteCount: $0.byteCount)
        },
        messageTimeMS: Int64(message.createdAt.timeIntervalSince1970 * 1000), savedAtMS: saved,
        mentions: message.mentions, replyPreview: replyPreview)
      try db.execute(
        sql: "INSERT INTO v2_favorite_pending(id,action,saved_ms,preview) VALUES(?,'create',?,?)",
        arguments: [id.uuidString, saved, try JSONEncoder().encode(preview)])
      return id
    }
  }

  func enqueueFavoriteDelete(_ id: UUID) throws {
    try databasePool.write { db in
      if let p = try Row.fetchOne(
        db, sql: "SELECT action,attempted FROM v2_favorite_pending WHERE id=?",
        arguments: [id.uuidString]),
        (p["action"] as String) == "failed"
          || (p["action"] as String == "create" && !(p["attempted"] as Bool))
      {
        try db.execute(
          sql: "DELETE FROM v2_favorite_pending WHERE id=?", arguments: [id.uuidString])
        return
      }
      try db.execute(
        sql:
          "INSERT INTO v2_favorite_pending(id,action,saved_ms) VALUES(?,'delete',0) ON CONFLICT(id) DO UPDATE SET action='delete',preview=NULL,attempts=0,next_attempt=0",
        arguments: [id.uuidString])
    }
  }

  func nextFavoriteAttempt() throws -> Date? {
    try databasePool.read { db in
      try Double.fetchOne(
        db, sql: "SELECT min(next_attempt) FROM v2_favorite_pending WHERE action!='failed'"
      ).map(Date.init(timeIntervalSince1970:))
    }
  }

  func claimFavorite() throws -> FavoriteWork? {
    try databasePool.write { db in
      guard
        let row = try Row.fetchOne(
          db,
          sql:
            "SELECT * FROM v2_favorite_pending WHERE action!='failed' AND next_attempt<=? ORDER BY next_attempt,id LIMIT 1",
          arguments: [Date().timeIntervalSince1970])
      else { return nil }
      guard let id = UUID(uuidString: row["id"]) else {
        throw V2ClientProjectionError.invalidMessagePayload
      }
      let source = try (row["preview"] as Data?).map {
        try JSONDecoder().decode(V2FavoriteSnapshot.self, from: $0).source
      }
      try db.execute(
        sql: "UPDATE v2_favorite_pending SET attempted=1 WHERE id=?", arguments: [id.uuidString])
      return .init(id: id, source: source, attempt: row["attempts"])
    }
  }

  func retryFavorite(_ work: FavoriteWork, failed: Bool, retryAfter: Date? = nil) throws {
    try databasePool.write { db in
      let delay = min(180, pow(2, Double(min(8, work.attempt))))
      try db.execute(
        sql:
          "UPDATE v2_favorite_pending SET action=CASE WHEN ? THEN 'failed' ELSE action END, attempts=attempts+1,next_attempt=? WHERE id=? AND action=?",
        arguments: [
          failed, max(Date().addingTimeInterval(delay), retryAfter ?? .distantPast).timeIntervalSince1970, work.id.uuidString,
          work.source == nil ? "delete" : "create",
        ])
    }
  }

  func settleFavorite(_ work: FavoriteWork, value: V2FavoriteSnapshot?) throws {
    try databasePool.write { db in
      guard
        try Bool.fetchOne(
          db, sql: "SELECT EXISTS(SELECT 1 FROM v2_favorite_pending WHERE id=? AND action=?)",
          arguments: [work.id.uuidString, work.source == nil ? "delete" : "create"]) == true
      else { return }
      // A concurrent reset owns its incoming bank. Retain this idempotent intent until activation.
      guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM v2_reset_rollback)") != true
      else { throw V2ClientSyncError.resetPending }
      if let value, value.id != work.id || value.source != work.source {
        throw V2ClientProjectionError.invalidMessagePayload
      }
      try Self.writeFavorite(id: work.id, snapshot: value, target: .live, db: db)
      try db.execute(
        sql: "DELETE FROM v2_favorite_pending WHERE id=?", arguments: [work.id.uuidString])
    }
  }

  static func applyFavoriteSnapshot(
    _ record: V2ClientSyncRecord, target: ProjectionTableTarget, db: Database
  ) throws {
    let event = try JSONDecoder().decode(V2FavoriteSnapshotChange.self, from: record.payload)
    try writeFavorite(id: event.id, snapshot: event.snapshot, target: target, db: db)
    if case .live = target {
      if event.snapshot == nil {
        try db.execute(
          sql: "DELETE FROM v2_favorite_pending WHERE id=?", arguments: [event.id.uuidString])
      } else {
        try db.execute(
          sql: "DELETE FROM v2_favorite_pending WHERE id=? AND action!='delete'",
          arguments: [event.id.uuidString])
      }
    }
  }

  private static func writeFavorite(
    id: UUID, snapshot: V2FavoriteSnapshot?, target: ProjectionTableTarget, db: Database
  ) throws {
    let table = target.table("v2_favorite_snapshots")
    if let snapshot {
      guard snapshot.id == id, snapshot.source.revision > 0, snapshot.savedAtMS >= 0,
        snapshot.messageTimeMS >= 0
      else { throw V2ClientProjectionError.invalidMessagePayload }
      try V2RichMessageContent.validate(text: snapshot.text, entities: snapshot.entities)
      if let row = try Row.fetchOne(
        db, sql: "SELECT payload FROM \(table) WHERE id=?", arguments: [id.uuidString])
      {
        if let data: Data = row["payload"],
          try JSONDecoder().decode(V2FavoriteSnapshot.self, from: data) != snapshot
        {
          throw V2ClientProjectionError.invalidMessagePayload
        }
        return  // A deletion dominates any replay.
      }
      try db.execute(
        sql: "INSERT INTO \(table)(id,saved_ms,payload) VALUES(?,?,?)",
        arguments: [id.uuidString, snapshot.savedAtMS, try JSONEncoder().encode(snapshot)])
    } else {
      try db.execute(
        sql:
          "INSERT INTO \(table)(id,saved_ms,payload) VALUES(?,0,NULL) ON CONFLICT(id) DO UPDATE SET saved_ms=0,payload=NULL",
        arguments: [id.uuidString])
    }
  }
}
