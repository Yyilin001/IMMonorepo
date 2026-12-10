import Foundation
import FluentKit
import SQLKit
import IMServerContracts
import IMCore

/// Primary-owner sequence reader used as the post-subscription barrier for
/// personal sync interest registration.
public struct PostgresUserSyncWakeStore: UserSyncWakeStore {
    private let database: any Database
    private let schema: String

    public init(database: any Database, schema: String = "im") throws {
        guard schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
            throw RealtimeDirectoryError.invalidInput
        }
        self.database = database
        self.schema = schema
    }

    /// Called only after the subscription registration has committed. This is
    /// a fresh primary-owner read, never the pre-registration transaction view.
    public func highWatermark(userID: UserID) async throws -> UInt64 {
        try await highWatermarks(userIDs: [userID])[userID] ?? 0
    }

    /// A post-subscription barrier for one physical owner, including users with
    /// no sequence row. Never N scalar SQL queries or a pre-registration view.
    public func highWatermarks(userIDs: [UserID]) async throws -> [UserID: UInt64] {
        let unique = Array(Set(userIDs))
        guard unique.count <= 128, unique.allSatisfy({ $0.uuidValue != nil }) else {
            throw RealtimeDirectoryError.invalidInput
        }
        if unique.isEmpty { return [:] }
        let uuids = try unique.map { try $0.requireUUID() }
        let rows = try await sql(database).raw("""
            WITH requested AS MATERIALIZED (
                SELECT UNNEST(\(bind: uuids)::uuid[]) AS user_id
            )
            SELECT requested.user_id, COALESCE(sequence.next_sequence, 0) AS value
            FROM requested LEFT JOIN \(unsafeRaw: schema).user_sync_sequences sequence USING (user_id)
            """).all(decoding: UserSyncBatchHead.self)
        var result: [UserID: UInt64] = [:]
        for row in rows {
            let user = UserID(uuid: row.userID)
            guard row.value >= 0, result[user] == nil else { throw RealtimeDirectoryError.corruptPersistenceState }
            result[user] = UInt64(row.value)
        }
        guard Set(result.keys) == Set(unique) else { throw RealtimeDirectoryError.corruptPersistenceState }
        return result
    }

    private func sql(_ database: any Database) throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else {
            throw RealtimeDirectoryError.corruptPersistenceState
        }
        return sql
    }
}

private struct UserSyncBatchHead: Decodable {
    let userID: UUID
    let value: Int64
    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case value
    }
}
