import Foundation
import IMServerContracts

/// Decode the deployment manifest before opening any sockets. All running roles
/// share one canonical PostgreSQL database and one logical owner of each kind.
public struct FixedShardSources: Sendable {
    public let room: RoomShardStorageConfiguration
    public let user: UserShardStorageConfiguration

    public init(primaryURL: String, roomJSON: String?, userJSON: String?,
                defaultRoomID: String? = nil, defaultBucket: String? = nil) throws {
        room = try Self.room(primaryURL: primaryURL, json: roomJSON, defaultID: defaultRoomID)
        let key = "IM_USER_SHARD_STORES_JSON"
        if let userJSON {
            user = try Self.entry(userJSON, key: key)
        } else if let defaultBucket {
            user = try .init(bucket: defaultBucket, databaseURL: primaryURL)
        } else {
            throw GatewayRuntimeConfigurationError.missing(key)
        }
        guard user.databaseURL == primaryURL, user.schema == "im",
              !user.bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              defaultBucket.map({ $0 == user.bucket }) != false else {
            throw GatewayRuntimeConfigurationError.invalid(key)
        }
    }

    public static func room(primaryURL: String, json: String?, defaultID: String? = nil) throws -> RoomShardStorageConfiguration {
        let key = "IM_ROOM_SHARD_STORES_JSON"
        if let json {
            let room: RoomShardStorageConfiguration = try entry(json, key: key)
            guard room.databaseURL == primaryURL, defaultID.map({ $0 == room.shardID }) != false else {
                throw GatewayRuntimeConfigurationError.invalid(key)
            }
            return room
        }
        guard let defaultID else { throw GatewayRuntimeConfigurationError.missing(key) }
        return try .init(shardID: defaultID, databaseURL: primaryURL)
    }

    private static func entry<T: Decodable>(_ json: String, key: String) throws -> T {
        guard let entries = try? JSONDecoder().decode([T].self, from: Data(json.utf8)),
              entries.count == 1, let entry = entries.first else { throw GatewayRuntimeConfigurationError.invalid(key) }
        return entry
    }
}
