import IMV2ServerContracts
import IMV2Core
import Crypto
import FluentKit
import Foundation

/// The configured store identity and PostgreSQL generation bind every page to the same directory.
public struct PostgresV2RoomRecoveryTopology: V2RoomRecoveryDirectoryReading {
    private let store: PostgresV2RoomRecoveryStore
    private let shardID: String
    private let configurationDigest: String

    package init(database: any Database, schema: String = "im_v2", shardID: String, storeIdentity: String) throws {
        guard !shardID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !storeIdentity.isEmpty else { throw V2RoomRecoveryReadError.invalidRequest }
        self.store = try .init(database: database, schema: schema)
        self.shardID = shardID
        let encoded = try JSONEncoder().encode([storeIdentity])
        configurationDigest = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }

    public func snapshot(actorUserID: UserID, after: RoomID?, limit: Int) async throws -> V2RoomRecoveryDirectorySnapshot {
        try Task.checkCancellation()
        let page = try await store.roomsWithTopology(actorUserID: actorUserID, after: after, limit: limit, shardID: shardID)
        return try .init(generation: configurationDigest + ":" + page.generation.uuidString.lowercased(), slice: page.slice)
    }
}
