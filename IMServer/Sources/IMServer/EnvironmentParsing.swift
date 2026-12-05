import Foundation
import IMServerContracts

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

/// Existing deployment manifests name the room owner for both creation paths.
func configuredRoomShardID(environment: any RuntimeEnvironment) throws -> String {
    func id(_ key: String) throws -> String {
        let value = try requiredEnvironmentValue(key, environment: environment)
        guard !value.contains(","), !value.hasPrefix("user:") else { throw GatewayRuntimeConfigurationError.invalid(key) }
        return value
    }
    let roomID = try id("IM_DIRECT_ROOM_SHARD_ID")
    guard try id("IM_GROUP_ROOM_SHARD_ID") == roomID else {
        throw GatewayRuntimeConfigurationError.invalid("IM_ROOM_SHARD_STORES_JSON")
    }
    return roomID
}
