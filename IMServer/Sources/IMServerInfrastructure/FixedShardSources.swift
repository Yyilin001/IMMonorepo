import Crypto
import Foundation
import IMServerContracts

/// Decode the deployment manifest before opening any sockets. Supports `1...64`
/// logical room shards and `1...64` user buckets across one or more PostgreSQL URLs.
public struct FixedShardSources: Sendable {
    public let rooms: [RoomShardStorageConfiguration]
    public let roomsByID: [String: RoomShardStorageConfiguration]
    public let users: [UserShardStorageConfiguration]
    public let usersByBucket: [String: UserShardStorageConfiguration]
    public let directRoomShardIDs: [String]
    public let groupRoomShardIDs: [String]

    public var room: RoomShardStorageConfiguration { rooms[0] }
    public var user: UserShardStorageConfiguration { users[0] }
    public var roomShardIDs: Set<String> { Set(roomsByID.keys) }
    public var userBuckets: [String] { users.map(\.bucket) }

    public init(
        primaryURL: String,
        roomJSON: String?,
        userJSON: String?,
        defaultRoomID: String?,
        defaultBucket: String? = nil
    ) throws {
        try self.init(
            primaryURL: primaryURL,
            roomJSON: roomJSON,
            userJSON: userJSON,
            directRoomShardIDs: defaultRoomID.map { [$0] },
            groupRoomShardIDs: defaultRoomID.map { [$0] },
            defaultBuckets: defaultBucket.map { [$0] }
        )
    }

    public init(
        primaryURL: String,
        roomJSON: String?,
        userJSON: String?,
        directRoomShardIDs: [String]? = nil,
        groupRoomShardIDs: [String]? = nil,
        defaultBuckets: [String]? = nil
    ) throws {
        let roomKey = "IM_ROOM_SHARD_STORES_JSON"
        let validatedDirect = try directRoomShardIDs.map { try Self.validateRoomSelectorList($0, key: "IM_DIRECT_ROOM_SHARD_ID") }
        let validatedGroup = try groupRoomShardIDs.map { try Self.validateRoomSelectorList($0, key: "IM_GROUP_ROOM_SHARD_ID") }

        let resolvedRooms = try Self.rooms(
            primaryURL: primaryURL,
            json: roomJSON,
            directRoomShardIDs: validatedDirect,
            groupRoomShardIDs: validatedGroup
        )
        var resolvedRoomsByID: [String: RoomShardStorageConfiguration] = [:]
        resolvedRoomsByID.reserveCapacity(resolvedRooms.count)
        for entry in resolvedRooms {
            guard resolvedRoomsByID.updateValue(entry, forKey: entry.shardID) == nil else {
                throw GatewayRuntimeConfigurationError.invalid(roomKey)
            }
        }
        self.rooms = resolvedRooms
        self.roomsByID = resolvedRoomsByID
        self.directRoomShardIDs = validatedDirect ?? resolvedRooms.map(\.shardID)
        self.groupRoomShardIDs = validatedGroup ?? resolvedRooms.map(\.shardID)

        let userKey = "IM_USER_SHARD_STORES_JSON"
        let validatedBuckets = try defaultBuckets.map { try Self.validateUserBucketList($0, key: "IM_USER_SHARD_BUCKET") }
        let resolvedUsers: [UserShardStorageConfiguration]
        if let userJSON {
            resolvedUsers = try Self.decodeEntries(userJSON, key: userKey)
        } else if let validatedBuckets {
            resolvedUsers = try validatedBuckets.map {
                try UserShardStorageConfiguration(bucket: $0, databaseURL: primaryURL, schema: "im")
            }
        } else {
            throw GatewayRuntimeConfigurationError.missing(userKey)
        }

        var resolvedUsersByBucket: [String: UserShardStorageConfiguration] = [:]
        resolvedUsersByBucket.reserveCapacity(resolvedUsers.count)
        for entry in resolvedUsers {
            guard entry.schema == "im",
                  Self.isValidUserBucketIdentifier(entry.bucket),
                  !entry.databaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  resolvedUsersByBucket.updateValue(entry, forKey: entry.bucket) == nil
            else {
                throw GatewayRuntimeConfigurationError.invalid(userKey)
            }
        }
        if let validatedBuckets, Set(validatedBuckets) != Set(resolvedUsersByBucket.keys) {
            throw GatewayRuntimeConfigurationError.invalid(userKey)
        }
        self.users = resolvedUsers
        self.usersByBucket = resolvedUsersByBucket
    }

    public static func room(
        primaryURL: String,
        json: String?,
        defaultID: String? = nil
    ) throws -> RoomShardStorageConfiguration {
        let list = try rooms(
            primaryURL: primaryURL,
            json: json,
            directRoomShardIDs: defaultID.map { [$0] },
            groupRoomShardIDs: nil
        )
        return list[0]
    }

    public static func rooms(
        primaryURL: String,
        json: String?,
        directRoomShardIDs: [String]? = nil,
        groupRoomShardIDs: [String]? = nil
    ) throws -> [RoomShardStorageConfiguration] {
        let key = "IM_ROOM_SHARD_STORES_JSON"
        if let json {
            let entries: [RoomShardStorageConfiguration] = try decodeEntries(json, key: key)
            var seen = Set<String>()
            for entry in entries {
                guard entry.schema == "im",
                      isValidRoomShardIdentifier(entry.shardID),
                      !entry.databaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      seen.insert(entry.shardID).inserted
                else {
                    throw GatewayRuntimeConfigurationError.invalid(key)
                }
            }
            if let directRoomShardIDs, !Set(directRoomShardIDs).isSubset(of: seen) {
                throw GatewayRuntimeConfigurationError.invalid(key)
            }
            if let groupRoomShardIDs, !Set(groupRoomShardIDs).isSubset(of: seen) {
                throw GatewayRuntimeConfigurationError.invalid(key)
            }
            return entries
        }

        var ordered: [String] = []
        var seen = Set<String>()
        for candidate in (directRoomShardIDs ?? []) + (groupRoomShardIDs ?? []) {
            if seen.insert(candidate).inserted {
                ordered.append(candidate)
            }
        }
        guard !ordered.isEmpty else {
            throw GatewayRuntimeConfigurationError.missing(key)
        }
        guard (1...64).contains(ordered.count),
              ordered.allSatisfy({ isValidRoomShardIdentifier($0) })
        else {
            throw GatewayRuntimeConfigurationError.invalid(key)
        }
        return try ordered.map {
            try RoomShardStorageConfiguration(shardID: $0, databaseURL: primaryURL, schema: "im")
        }
    }

    // MARK: - Cryptographic SHA-256 Placement Primitives

    public static func roomCoreWriterAdvisoryLockObjectID(for roomShardID: String) -> Int32 {
        let digest = SHA256.hash(data: Data(("im-room-core-writer-v1\0" + roomShardID).utf8))
        let word = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return Int32(bitPattern: word)
    }

    public static func sha256BigEndianUInt64(_ domainSeparatedInput: String) -> UInt64 {
        let digest = SHA256.hash(data: Data(domainSeparatedInput.utf8))
        return digest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    // MARK: - Validation Helpers

    public static func isValidRoomShardIdentifier(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == raw,
              trimmed.utf8.count <= 128,
              !trimmed.contains(","),
              !trimmed.hasPrefix("user:"),
              !trimmed.utf8.contains(0),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else { return false }
        return true
    }

    public static func isValidUserBucketIdentifier(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == raw,
              trimmed.utf8.count <= 128,
              !trimmed.contains(","),
              !trimmed.contains(":"),
              !trimmed.utf8.contains(0),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else { return false }
        return true
    }

    private static func validateRoomSelectorList(_ items: [String], key: String) throws -> [String] {
        guard (1...64).contains(items.count) else {
            throw GatewayRuntimeConfigurationError.invalid(key)
        }
        var seen = Set<String>()
        var normalized: [String] = []
        normalized.reserveCapacity(items.count)
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidRoomShardIdentifier(trimmed), seen.insert(trimmed).inserted else {
                throw GatewayRuntimeConfigurationError.invalid(key)
            }
            normalized.append(trimmed)
        }
        return normalized
    }

    private static func validateUserBucketList(_ items: [String], key: String) throws -> [String] {
        guard (1...64).contains(items.count) else {
            throw GatewayRuntimeConfigurationError.invalid(key)
        }
        var seen = Set<String>()
        var normalized: [String] = []
        normalized.reserveCapacity(items.count)
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidUserBucketIdentifier(trimmed), seen.insert(trimmed).inserted else {
                throw GatewayRuntimeConfigurationError.invalid(key)
            }
            normalized.append(trimmed)
        }
        return normalized
    }

    private static func decodeEntries<T: Decodable>(_ json: String, key: String) throws -> [T] {
        guard let entries = try? ServerJSON.decode([T].self, from: Data(json.utf8)),
              (1...64).contains(entries.count)
        else {
            throw GatewayRuntimeConfigurationError.invalid(key)
        }
        return entries
    }
}
