import Foundation
import IMV2ServerContracts

/// Decode the deployment manifest before opening any sockets. All running roles
/// share one canonical PostgreSQL database and one logical owner of each kind.
public struct V2FixedShardSources: Sendable {
    public let room: V2RoomShardStorageConfiguration
    public let user: V2UserShardStorageConfiguration

    public init(primaryURL: String, roomJSON: String?, userJSON: String?,
                defaultRoomID: String? = nil, defaultBucket: String? = nil) throws {
        room = try Self.room(primaryURL: primaryURL, json: roomJSON, defaultID: defaultRoomID)
        let key = "IM_V2_USER_SHARD_STORES_JSON"
        if let userJSON {
            user = try Self.entry(userJSON, key: key)
        } else if let defaultBucket {
            user = try .init(bucket: defaultBucket, databaseURL: primaryURL)
        } else {
            throw V2GatewayRuntimeConfigurationError.missing(key)
        }
        guard user.databaseURL == primaryURL, user.schema == "im_v2",
              !user.bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              defaultBucket.map({ $0 == user.bucket }) != false else {
            throw V2GatewayRuntimeConfigurationError.invalid(key)
        }
    }

    public static func room(primaryURL: String, json: String?, defaultID: String? = nil) throws -> V2RoomShardStorageConfiguration {
        let key = "IM_V2_ROOM_SHARD_STORES_JSON"
        if let json {
            let room: V2RoomShardStorageConfiguration = try entry(json, key: key)
            guard room.databaseURL == primaryURL, defaultID.map({ $0 == room.shardID }) != false else {
                throw V2GatewayRuntimeConfigurationError.invalid(key)
            }
            return room
        }
        guard let defaultID else { throw V2GatewayRuntimeConfigurationError.missing(key) }
        return try .init(shardID: defaultID, databaseURL: primaryURL)
    }

    private static func entry<T: Decodable>(_ json: String, key: String) throws -> T {
        guard let entries = try? JSONDecoder().decode([T].self, from: Data(json.utf8)),
              entries.count == 1, let entry = entries.first else { throw V2GatewayRuntimeConfigurationError.invalid(key) }
        return entry
    }
}
