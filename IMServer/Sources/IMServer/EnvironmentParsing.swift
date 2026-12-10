import Foundation
import IMServerContracts
import IMServerInfrastructure

/// 所有服务共享必需变量的空白处理与错误语义；各服务自行声明配置和范围限制。
func requiredEnvironmentValue(_ key: String, environment: any RuntimeEnvironment) throws -> String {
    guard let value = environment.value(for: key)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
        throw GatewayRuntimeConfigurationError.missing(key)
    }
    return value
}

func requiredEnvironmentInteger(_ key: String, environment: any RuntimeEnvironment) throws -> Int {
    let value = try requiredEnvironmentValue(key, environment: environment)
    guard let result = Int(value) else { throw GatewayRuntimeConfigurationError.invalid(key) }
    return result
}

/// Parses comma-separated non-empty direct and group room shard ID lists (`1...64` unique IDs each).
public func configuredRoomShardIDs(
    environment: any RuntimeEnvironment,
    directKey: String = "IM_DIRECT_ROOM_SHARD_ID",
    groupKey: String = "IM_GROUP_ROOM_SHARD_ID"
) throws -> (direct: [String], group: [String]) {
    func parseList(_ key: String) throws -> [String] {
        let raw = try requiredEnvironmentValue(key, environment: environment)
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard (1...64).contains(parts.count) else {
            throw GatewayRuntimeConfigurationError.invalid(key)
        }
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(parts.count)
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard FixedShardSources.isValidRoomShardIdentifier(trimmed),
                  seen.insert(trimmed).inserted
            else {
                throw GatewayRuntimeConfigurationError.invalid(key)
            }
            result.append(trimmed)
        }
        return result
    }
    return (direct: try parseList(directKey), group: try parseList(groupKey))
}

/// Parses optional comma-separated user shard bucket IDs (`1...64` unique buckets).
/// Returns `nil` when the variable is omitted or blank so callers may fall back to `IM_USER_SHARD_STORES_JSON`.
public func configuredUserShardBuckets(
    environment: any RuntimeEnvironment,
    key: String = "IM_USER_SHARD_BUCKET"
) throws -> [String]? {
    guard let raw = environment.value(for: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty
    else {
        return nil
    }
    let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
    guard (1...64).contains(parts.count) else {
        throw GatewayRuntimeConfigurationError.invalid(key)
    }
    var seen = Set<String>()
    var result: [String] = []
    result.reserveCapacity(parts.count)
    for part in parts {
        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FixedShardSources.isValidUserBucketIdentifier(trimmed),
              seen.insert(trimmed).inserted
        else {
            throw GatewayRuntimeConfigurationError.invalid(key)
        }
        result.append(trimmed)
    }
    return result
}
