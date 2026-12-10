@testable import IMServerApplication
@testable import IMServerContracts
import Foundation
@testable import IMServer
@testable import IMServerInfrastructure
import Testing

struct OperatorReplayRuntimeConfigurationTests {
    @Test("operator replay configuration requires loopback listener, explicit credential and audited principal")
    func parsesStrictConfiguration() throws {
        let configuration = try OperatorReplayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(values))
        let expectedListener = try OperatorReplayListenerConfiguration(host: "127.0.0.1", port: 9445)
        #expect(configuration.listener == expectedListener)
        #expect(configuration.authenticator.isAuthorized(bearerToken: values["IM_OPERATOR_REPLAY_BEARER_TOKEN_BASE64"]))
        #expect(!configuration.authenticator.isAuthorized(bearerToken: "wrong"))
        #expect(configuration.operatorPrincipal == "oncall-primary")
        #expect(configuration.accountDisableAuthenticator.isAuthorized(bearerToken: values["IM_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64"]))
        #expect(!configuration.accountDisableAuthenticator.isAuthorized(bearerToken: values["IM_OPERATOR_REPLAY_BEARER_TOKEN_BASE64"]))
        #expect(configuration.accountDisableOperatorPrincipal == "account-safety-primary")
        #expect(configuration.capabilityProfile == "base")
        #expect(configuration.fixedStorage.room.shardID == "room-a")
        #expect(configuration.fixedStorage.user.bucket == "users-primary")
    }

    @Test("operator replay configuration rejects public listener and weak credential")
    func rejectsUnsafeConfiguration() {
        var publicValues = values
        publicValues["IM_OPERATOR_REPLAY_LISTEN_HOST"] = "0.0.0.0"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_OPERATOR_REPLAY_LISTEN_HOST/IM_OPERATOR_REPLAY_LISTEN_PORT")) {
            _ = try OperatorReplayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(publicValues))
        }
        var weakValues = values
        weakValues["IM_OPERATOR_REPLAY_BEARER_TOKEN_BASE64"] = Data(repeating: 1, count: 31).base64EncodedString()
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_OPERATOR_REPLAY_BEARER_TOKEN_BASE64")) {
            _ = try OperatorReplayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(weakValues))
        }
        var weakAccountDisableValues = values
        weakAccountDisableValues["IM_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64"] = Data(repeating: 1, count: 31).base64EncodedString()
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64")) {
            _ = try OperatorReplayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(weakAccountDisableValues))
        }
    }

    @Test("operator rejects empty, duplicate, or invalid-schema room manifests", arguments: [
        "[]",
        #"[{"shard_id":"room-a","database_url":"postgres://other/db","schema":"other"}]"#,
        #"[{"shard_id":"room-a","database_url":"postgres://im:password@db/im"},{"shard_id":"room-a","database_url":"postgres://im:password@db/im"}]"#
    ])
    func rejectsInvalidOwners(raw: String) {
        var configured = values
        configured["IM_ROOM_SHARD_STORES_JSON"] = raw
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_ROOM_SHARD_STORES_JSON")) {
            try OperatorReplayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(configured))
        }
    }

    @Test("operator accepts multi-shard room and user manifests across separate PostgreSQL URLs")
    func acceptsMultiShardOwners() throws {
        var configured = values
        configured["IM_ROOM_SHARD_STORES_JSON"] = #"[{"shard_id":"room-a","database_url":"postgres://im:password@db0/im"},{"shard_id":"room-b","database_url":"postgres://im:password@db1/im"}]"#
        configured["IM_USER_SHARD_STORES_JSON"] = #"[{"bucket":"users-00","database_url":"postgres://im:password@db2/im","schema":"im"},{"bucket":"users-01","database_url":"postgres://im:password@db3/im","schema":"im"}]"#
        let parsed = try OperatorReplayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(configured))
        #expect(parsed.fixedStorage.rooms.map(\.shardID) == ["room-a", "room-b"])
        #expect(parsed.fixedStorage.users.map(\.bucket) == ["users-00", "users-01"])
    }

    @Test("one operator pool fits exactly two loops of four connections")
    func workloadBudget() throws {
        var configured = values
        configured["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = "7"
        #expect(throws: GatewayRuntimeConfigurationError.invalid("IM_DATABASE_MAX_TOTAL_CONNECTIONS")) {
            try OperatorReplayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(configured))
        }
        configured["IM_DATABASE_MAX_TOTAL_CONNECTIONS"] = "8"
        _ = try OperatorReplayRuntimeConfiguration(environment: DictionaryRuntimeEnvironment(configured))
    }

    private var values: [String: String] {
        [
            "IM_DATABASE_URL": "postgres://im:password@db/im",
            "IM_DATABASE_EVENT_LOOP_THREADS": "2",
            "IM_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP": "4",
            "IM_DATABASE_MAX_TOTAL_CONNECTIONS": "32",
            "IM_DATABASE_CONNECT_TIMEOUT_MS": "5000",
            "IM_DATABASE_POOL_TIMEOUT_MS": "3000",
            "IM_DATABASE_STATEMENT_TIMEOUT_MS": "30000",
            "IM_DATABASE_LOCK_TIMEOUT_MS": "5000",
            "IM_DATABASE_IDLE_TRANSACTION_TIMEOUT_MS": "60000",
            "IM_OPERATOR_REPLAY_LISTEN_HOST": "127.0.0.1",
            "IM_OPERATOR_REPLAY_LISTEN_PORT": "9445",
            "IM_OPERATOR_REPLAY_BEARER_TOKEN_BASE64": Data(repeating: 12, count: 32).base64EncodedString(),
            "IM_OPERATOR_REPLAY_PRINCIPAL": "oncall-primary",
            "IM_OPERATOR_ACCOUNT_DISABLE_BEARER_TOKEN_BASE64": Data(repeating: 13, count: 32).base64EncodedString(),
            "IM_OPERATOR_ACCOUNT_DISABLE_PRINCIPAL": "account-safety-primary",
            "IM_CAPABILITY_PROFILE": "base",
            "IM_ROOM_SHARD_STORES_JSON": #"[{"shard_id":"room-a","database_url":"postgres://im:password@db/im"}]"#,
            "IM_USER_SHARD_STORES_JSON": #"[{"bucket":"users-primary","database_url":"postgres://im:password@db/im","schema":"im"}]"#
        ]
    }
}
