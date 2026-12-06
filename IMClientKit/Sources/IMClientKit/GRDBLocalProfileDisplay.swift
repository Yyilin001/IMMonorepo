import Foundation
import GRDB
import IMCore

extension GRDBLocalSyncStore {
    static let localProfileDisplaySchemaSQL = """
        CREATE TABLE local_profile_display (
            lookup_key TEXT PRIMARY KEY, user_id TEXT NOT NULL,
            value_json BLOB, updated_at REAL NOT NULL, profile_revision INTEGER,
            CHECK ((value_json IS NULL AND profile_revision IS NULL) OR
                   (value_json IS NOT NULL AND typeof(profile_revision) = 'integer' AND profile_revision > 0))
        );
        CREATE INDEX local_profile_display_user ON local_profile_display(user_id);
        CREATE TRIGGER local_profile_display_hidden_insert AFTER INSERT ON profile_invalidations
        BEGIN
            DELETE FROM local_profile_display
            WHERE user_id = NEW.user_id AND profile_revision <= NEW.minimum_revision;
        END;
        CREATE TRIGGER local_profile_display_hidden_update AFTER UPDATE ON profile_invalidations
        BEGIN
            DELETE FROM local_profile_display
            WHERE user_id = NEW.user_id AND profile_revision <= NEW.minimum_revision;
        END;
        """
    public func localProfileDisplayJournal(accountID: UserID) throws -> LocalProfileDisplayJournal {
        guard try boundAccountID() == accountID else { throw ProfilePresentationError.inactive }
        return .init(pool: databasePool)
    }
    public func cachedLocalProfileDisplay(accountID: UserID) throws -> LocalProfileDisplaySnapshot {
        try localProfileDisplayJournal(accountID: accountID).load()
    }
    public func clearLocalProfileDisplays() throws {
        try displayJournal.clear()
    }
}

/// Thread-safe GRDB pool, owned by the account store. Only the presentation
/// repository uses these synchronous methods, on its actor (never a View).
public struct LocalProfileDisplayJournal: Sendable {
    let pool: DatabasePool
    private func encodedKey(_ key: ProfileViewLookupKey) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(key), as: UTF8.self)
    }
    func load() throws -> LocalProfileDisplaySnapshot {
        try pool.read { db in
            var records: [ProfileViewLookupKey: LocalProfileDisplay] = [:]
            var basics: [UserID: LocalProfileDisplayBasics] = [:]
            var deniedKeys = Set<ProfileViewLookupKey>(), deniedUsers = Set<UserID>()
            // Snapshot activation swaps the invalidation bank without firing
            // insert triggers. Read the active floor in this same transaction.
            for row in try Row.fetchAll(db, sql: """
                SELECT display.*, invalidation.minimum_revision
                FROM local_profile_display AS display
                LEFT JOIN profile_invalidations AS invalidation ON invalidation.user_id = display.user_id
                ORDER BY display.updated_at DESC
                """) {
                let user = try UserID(row["user_id"] as String), raw = row["lookup_key"] as String
                if let minimum: DatabaseValue = row["minimum_revision"], !minimum.isNull {
                    guard case .int64(let floor) = minimum.storage, floor > 0 else {
                        throw ProfilePresentationError.invalidResponse
                    }
                    if let revision: Int64 = row["profile_revision"], revision <= floor { continue }
                }
                if raw == "global:" + user.rawValue { deniedUsers.insert(user); continue }
                if raw == "basic:" + user.rawValue, let data: Data = row["value_json"] {
                    let basic = try JSONDecoder().decode(LocalProfileDisplayBasics.self, from: data)
                    guard basic.identity.userID == user, (row["profile_revision"] as Int64?) == basic.profileRevision.signedValue
                    else { throw ProfilePresentationError.invalidResponse }
                    basics[user] = basic; continue
                }
                let key = try JSONDecoder().decode(ProfileViewLookupKey.self, from: Data(raw.utf8))
                guard key.userID == user else { throw ProfilePresentationError.invalidResponse }
                if let data: Data = row["value_json"] {
                    let record = try JSONDecoder().decode(LocalProfileDisplay.self, from: data)
                    guard record.key == key, record.identity.userID == user,
                          (row["profile_revision"] as Int64?) == record.profileRevision.signedValue
                    else { throw ProfilePresentationError.invalidResponse }
                    records[key] = record
                } else { deniedKeys.insert(key) }
            }
            return .init(records: records, deniedKeys: deniedKeys, deniedUsers: deniedUsers,
                         basics: basics, directory: try Self.directory(db))
        }
    }
    /// 同一读事务合并联系人与私聊已有的身份。没有对应关系的全局资料不能单独用于展示。
    private static func directory(_ db: Database) throws -> [UserID: LocalDirectoryProfile] {
        let rows = try Row.fetchCursor(db, sql: """
            WITH direct AS (
                SELECT room_id, target_user_id, public_handle, display_name, account_kind, revision
                FROM direct_room_profile_projections
                UNION ALL
                SELECT room_id, target_user_id, public_handle, display_name, account_kind, 0
                FROM direct_room_identities
            ), readable AS (
                SELECT d.* FROM direct d
                LEFT JOIN room_membership_states m USING(room_id)
                LEFT JOIN room_event_authorizations a USING(room_id)
                LEFT JOIN profile_invalidations i ON i.user_id=d.target_user_id
                WHERE coalesce(m.is_member,1)=1 AND coalesce(a.is_authorized,1)=1
                  AND (i.minimum_revision IS NULL OR d.revision>i.minimum_revision)
            ), contacts AS (
                SELECT target_user_id FROM relationship_projections WHERE state IN (?,?)
            ), users AS (
                SELECT target_user_id FROM readable UNION SELECT target_user_id FROM contacts
            )
            SELECT u.target_user_id, d.room_id, r.target_user_id AS contact,
                   d.public_handle, d.display_name, d.account_kind, d.revision,
                   p.public_handle AS handle, p.display_name AS name, p.account_kind AS kind,
                   p.revision AS profile_revision, p.avatar_media_id
            FROM users u
            LEFT JOIN readable d USING(target_user_id)
            LEFT JOIN contacts r USING(target_user_id)
            LEFT JOIN profile_invalidations i ON i.user_id=u.target_user_id
            LEFT JOIN profile_views p ON p.user_id=u.target_user_id AND p.state='active'
                AND p.revision>coalesce(i.minimum_revision,0)
            """, arguments: [RelationshipState.accepted.rawValue, RelationshipState.pending.rawValue])
        var result: [UserID: LocalDirectoryProfile] = [:]
        while let row = try rows.next() {
            let user = try UserID(row["target_user_id"] as String)
            let directRevision: UInt64 = row["revision"] ?? 0
            let profileRevision: UInt64 = row["profile_revision"] ?? 0
            let revision = max(directRevision, profileRevision)
            if let old = result[user], old.revision >= revision { continue }
            let useProfile = profileRevision > 0 && profileRevision >= directRevision
            let identity: PublicIdentity?
            if let handle: String = row[useProfile ? "handle" : "public_handle"],
               let name: String = row[useProfile ? "name" : "display_name"],
               let raw: String = row[useProfile ? "kind" : "account_kind"], let kind = AccountKind(rawValue: raw) {
                identity = try PublicIdentity(userID: user, handle: .init(handle), displayName: name, accountKind: kind)
            } else { identity = nil }
            let avatar = try (row["avatar_media_id"] as String?).map(MediaID.init)
            result[user] = .init(identity: identity, revision: revision, avatar: useProfile ? avatar : nil,
                isContact: (row["contact"] as String?) != nil, hasDirectRoom: (row["room_id"] as String?) != nil)
        }
        return result
    }

    @discardableResult
    func save(_ value: LocalProfileDisplay) throws -> LocalProfileDisplayBasics {
        let key = try encodedKey(value.key), data = try JSONEncoder().encode(value)
        return try pool.write { db in
            if let invalidation = try Row.fetchOne(db, sql: "SELECT minimum_revision FROM profile_invalidations WHERE user_id=?", arguments: [value.key.userID.rawValue]) {
                let minimum: DatabaseValue = invalidation["minimum_revision"]
                guard case .int64(let revision) = minimum.storage, revision > 0,
                      revision < value.profileRevision.signedValue
                else { throw ProfilePresentationError.staleResponse }
            }
            if let previousData = try Data.fetchOne(db, sql: "SELECT value_json FROM local_profile_display WHERE lookup_key=?", arguments: [key]) {
                let previous = try JSONDecoder().decode(LocalProfileDisplay.self, from: previousData)
                guard value.supersedes(previous) else { throw ProfilePresentationError.staleResponse }
            }
            let basicKey = "basic:" + value.key.userID.rawValue
            let previousBasic = try Data.fetchOne(db, sql: "SELECT value_json FROM local_profile_display WHERE lookup_key=?", arguments: [basicKey]).map { try JSONDecoder().decode(LocalProfileDisplayBasics.self, from: $0) }
            let basic = LocalProfileDisplayBasics(value, previous: previousBasic)
            try db.execute(sql: "INSERT INTO local_profile_display VALUES(?,?,?,?,?) ON CONFLICT(lookup_key) DO UPDATE SET value_json=excluded.value_json,updated_at=excluded.updated_at,profile_revision=excluded.profile_revision", arguments: [basicKey, value.key.userID.rawValue, try JSONEncoder().encode(basic), Date().timeIntervalSince1970, basic.profileRevision.signedValue])
            try db.execute(sql: "DELETE FROM local_profile_display WHERE lookup_key=?", arguments: ["global:" + value.key.userID.rawValue])
            try db.execute(sql: "INSERT INTO local_profile_display VALUES(?,?,?,?,?) ON CONFLICT(lookup_key) DO UPDATE SET value_json=excluded.value_json,updated_at=excluded.updated_at,profile_revision=excluded.profile_revision",
                arguments: [key, value.key.userID.rawValue, data, Date().timeIntervalSince1970, value.profileRevision.signedValue])
            try prune(db)
            return basic
        }
    }
    func deny(_ key: ProfileViewLookupKey, globally: Bool = false) throws {
        let raw = globally ? "global:" + key.userID.rawValue : try encodedKey(key)
        try pool.write { db in
            if globally { try db.execute(sql: "DELETE FROM local_profile_display WHERE user_id=?", arguments: [key.userID.rawValue]) }
            try db.execute(sql: "INSERT INTO local_profile_display VALUES(?,?,NULL,?,NULL) ON CONFLICT(lookup_key) DO UPDATE SET value_json=NULL,updated_at=excluded.updated_at,profile_revision=NULL",
                arguments: [raw, key.userID.rawValue, Date().timeIntervalSince1970])
            try prune(db)
        }
    }
    private func prune(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM local_profile_display WHERE lookup_key IN (SELECT lookup_key FROM local_profile_display WHERE value_json IS NOT NULL ORDER BY updated_at DESC LIMIT -1 OFFSET 4000)")
    }
    func clear() throws {
        try pool.write { db in
            try db.execute(sql: "DELETE FROM local_profile_display")
            try db.execute(sql: "DELETE FROM local_group_avatar_display")
            try db.execute(sql: "DELETE FROM local_avatar_thumbnails")
        }
    }
}
