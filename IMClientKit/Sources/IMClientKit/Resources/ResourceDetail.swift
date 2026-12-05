import Foundation
import GRDB
import IMCore

public struct ResourceMessageSource: Hashable, Sendable {
    public let location: MediaMessageLocation
    public let ordinal: Int
    public let createdAt: Date?
}

public enum ResourceReadPreparation: Equatable, Sendable {
    /// Local bytes are only a cache observation, never an access grant.
    case local
    case queued(ManagedResourceTransferID)
}

public struct ResourceSourceCursor: Equatable, Sendable {
    public let messageID: MessageID
    public let ordinal: Int
}

public struct ResourceDetailSnapshot: Equatable, Sendable {
    public let descriptor: ResourceDescriptor
    public let sources: [ResourceMessageSource]
    public let nextSourceCursor: ResourceSourceCursor?
    public let variants: [ResourceVariantSnapshot]
}

struct ResourceDetailMetadata: Sendable {
    let descriptor: ResourceDescriptor
    let sources: [ResourceMessageSource]
    let nextSourceCursor: ResourceSourceCursor?
}

extension GRDBLocalSyncStore {
    func resourceMessageSource(_ key: ResourceKey, location: MediaMessageLocation) throws -> ResourceMessageSource? {
        guard key.home == .room(location.roomID) else { throw ResourceStorageError.invalidRecord }
        return try databasePool.read { db in
            guard let ordinal = try Int.fetchOne(db, sql: "SELECT r.ordinal FROM resource_references r WHERE r.home_kind='room' AND r.home_id=? AND r.media_id=? AND r.context_id=? AND " + Self.visibleResourceMessageReferenceSQL + " ORDER BY r.ordinal LIMIT 1",
                arguments: [location.roomID.rawValue,key.mediaID.rawValue,location.messageID.rawValue]) else {
                let known = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM resource_references WHERE context_kind='message' AND home_kind='room' AND home_id=? AND media_id=? AND context_id=?)",
                    arguments: [location.roomID.rawValue,key.mediaID.rawValue,location.messageID.rawValue]) ?? false
                if known { throw ResourceStorageError.unavailable }
                return nil
            }
            return .init(location: location, ordinal: ordinal, createdAt: nil)
        }
    }
    func resourceContainsSource(_ key: ResourceKey, source: ResourceMessageSource) throws -> Bool {
        let home = Self.resourceHomeColumns(key.home)
        guard key.home == .room(source.location.roomID) else { return false }
        return try databasePool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM resource_references r WHERE r.home_kind=? AND r.home_id=? AND r.media_id=? AND r.context_id=? AND r.ordinal=? AND " + Self.visibleResourceMessageReferenceSQL + ")",
                arguments: [home.kind,home.id,key.mediaID.rawValue,source.location.messageID.rawValue,source.ordinal]) ?? false
        }
    }

    /// Names and source identities follow exactly the directory's authority
    /// predicate, including snapshot fences. No object URLs leave this read.
    func resourceDetailMetadata(_ key: ResourceKey, before: ResourceSourceCursor?, limit: Int = 50) throws -> ResourceDetailMetadata? {
        guard (1...100).contains(limit), before.map({ (0..<MessageCommandLimits.maxMediaAttachments).contains($0.ordinal) }) ?? true else { throw ResourceStorageError.invalidRecord }
        let home = Self.resourceHomeColumns(key.home)
        return try databasePool.read { db in
            let predicate = "r.home_kind=? AND r.home_id=? AND r.media_id=? AND " + Self.visibleResourceMessageReferenceSQL
            let base: StatementArguments = [home.kind,home.id,key.mediaID.rawValue]
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM resource_references r WHERE " + predicate + ")", arguments: base) == true,
                  let row = try Row.fetchOne(db, sql: "SELECT * FROM resource_entries WHERE home_kind=? AND home_id=? AND media_id=?", arguments: base) else { return nil }
            var arguments = base
            let cursor: String
            if let before {
                cursor = " AND (r.context_id,r.ordinal)<(?,?)"
                arguments += [before.messageID.rawValue,before.ordinal]
            } else { cursor = "" }
            arguments += [limit + 1]
            let rows = try Row.fetchAll(db, sql: "SELECT r.context_id,r.ordinal,(SELECT server_created_at FROM message_projections m WHERE m.message_id=r.context_id AND m.room_id=r.home_id) AS created_at FROM resource_references r WHERE " + predicate + cursor + " ORDER BY r.context_id DESC,r.ordinal DESC LIMIT ?", arguments: arguments)
            let sources = try rows.prefix(limit).map { row -> ResourceMessageSource in
                guard case .room(let roomID) = key.home else { throw ResourceStorageError.invalidRecord }
                return .init(location: .init(roomID: roomID, messageID: try .init(row["context_id"])), ordinal: row["ordinal"], createdAt: (row["created_at"] as Double?).map(Date.init(timeIntervalSince1970:)))
            }
            return .init(descriptor: try Self.decodeResourceDescriptor(row), sources: sources,
                nextSourceCursor: rows.count > limit ? sources.last.map { .init(messageID: $0.location.messageID, ordinal: $0.ordinal) } : nil)
        }
    }
}
