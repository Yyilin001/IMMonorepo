import IMV2ServerContracts
import Foundation

public struct V2UserShardStorageConfiguration: Codable, Equatable, Sendable {
    public let bucket: String
    public let databaseURL: String
    public let schema: String

    public init(bucket: String, databaseURL: String, schema: String = "im_v2") throws {
        let normalizedBucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedURL = databaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedBucket.isEmpty, !normalizedURL.isEmpty,
              schema.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil
        else { throw V2GatewayRuntimeConfigurationError.invalid("IM_V2_USER_SHARD_STORES_JSON") }
        self.bucket = normalizedBucket
        self.databaseURL = normalizedURL
        self.schema = schema
    }

    enum CodingKeys: String, CodingKey { case bucket; case databaseURL = "database_url"; case schema }

}

public struct V2RoomShardStorageConfiguration: Codable, Equatable, Sendable {
    public let shardID: String
    public let databaseURL: String
    public let schema: String

    public init(shardID: String, databaseURL: String, schema: String = "im_v2") throws {
        let normalizedShard = shardID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedURL = databaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedShard.isEmpty, !normalizedURL.isEmpty,
              // 房间表使用固定 schema。
              schema == "im_v2"
        else { throw V2GatewayRuntimeConfigurationError.invalid("IM_V2_ROOM_SHARD_STORES_JSON") }
        self.shardID = normalizedShard
        self.databaseURL = normalizedURL
        self.schema = schema
    }

    enum CodingKeys: String, CodingKey {
        case shardID = "shard_id"
        case databaseURL = "database_url"
        case schema
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            shardID: container.decode(String.self, forKey: .shardID),
            databaseURL: container.decode(String.self, forKey: .databaseURL),
            schema: container.decodeIfPresent(String.self, forKey: .schema) ?? "im_v2"
        )
    }

}
