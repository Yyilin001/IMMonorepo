import Foundation
import IMServerContracts
import IMServerInfrastructure

public struct AdminRuntimeConfiguration: Sendable {
    public let databaseURL: String
    public let databasePolicy: PostgresRuntimePolicy
    public let port: Int
    public let origin: String
    public let accountProbeOrigin: String
    public let gatewayProbeHost: String
    public let gatewayProbePort: Int
    public let accountsFile: String
    public let roomStores: [RoomShardStorageConfiguration]
    public var roomStore: RoomShardStorageConfiguration { roomStores[0] }
    public var roomShardIDs: Set<String> { Set(roomStores.map(\.shardID)) }

    public init(environment: any RuntimeEnvironment) throws {
        databaseURL = try requiredEnvironmentValue("IM_DATABASE_URL", environment: environment)
        databasePolicy = try .init(environment: environment)
        port = try requiredEnvironmentInteger("IM_ADMIN_PORT", environment: environment)
        guard (1...65_535).contains(port) else { throw GatewayRuntimeConfigurationError.invalid("IM_ADMIN_PORT") }
        origin = try requiredEnvironmentValue("IM_ADMIN_ORIGIN", environment: environment)
        let account = try requiredEnvironmentValue("IM_ADMIN_ACCOUNT_ORIGIN", environment: environment)
        guard let url = URLComponents(string: account), url.scheme == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, url.path.isEmpty,
              (1...65_535).contains(url.port ?? 443) else {
            throw GatewayRuntimeConfigurationError.invalid("IM_ADMIN_ACCOUNT_ORIGIN")
        }
        accountProbeOrigin = account
        gatewayProbeHost = try requiredEnvironmentValue("IM_ADMIN_GATEWAY_HOST", environment: environment)
        gatewayProbePort = try requiredEnvironmentInteger("IM_ADMIN_GATEWAY_PORT", environment: environment)
        guard (1...65_535).contains(gatewayProbePort) else {
            throw GatewayRuntimeConfigurationError.invalid("IM_ADMIN_GATEWAY_PORT")
        }
        accountsFile = try requiredEnvironmentValue("IM_ADMIN_ACCOUNTS_FILE", environment: environment)
        roomStores = try FixedShardSources.rooms(
            primaryURL: databaseURL,
            json: environment.value(for: "IM_ROOM_SHARD_STORES_JSON")
        )
        try databasePolicy.validateConnectionBudget()
    }
}
